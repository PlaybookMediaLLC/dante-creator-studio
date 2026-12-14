/**
 * Hardened server-side Gemini API proxy for Dante for Creators Hosted Proxy mode.
 *
 * Security invariants:
 * - Fails closed if `DANTE_PROXY_AUTH_TOKEN` or `GEMINI_API_KEY` is missing.
 * - Uses constant-time token comparison for Bearer authentication.
 * - Enforces a strict allowlist of verified Gemini model IDs (no arbitrary path injection).
 * - Enforces request body ceilings and `redirect: 'error'` pinned to `generativelanguage.googleapis.com`.
 * - Never logs or echoes upstream API keys or Bearer tokens; sets `Cache-Control: no-store`.
 */

import {
  type AIQuotaStore,
  currentBillingPeriod,
  D1AIQuotaStore,
  type D1DatabaseLike,
  hashAIRequestPayload,
  hasUsableGeminiCandidate,
  isModelAllowedForTier,
  sanitizeIdempotencyKey,
  TIER_MONTHLY_QUOTAS,
} from './aiQuotaLedger'
import { type DanteJwtClaims, type DantePlanTier, verifyES256Jwt } from './jwtAuth'

export const ALLOWED_TEXT_MODELS = new Set<string>([
  'gemini-4-hydrogen',
  'gemini-3.5-flash-lite',
  'gemini-4-neon',
  'gemini-4-carbon',
])

export const ALLOWED_IMAGE_MODELS = new Set<string>([
  'gemini-nano-banana-2.1',
  'gemini-3.1-flash-lite-image',
  'gemini-3-pro-image',
])

export const ALLOWED_GEMINI_REQUEST_KEYS = new Set<string>([
  'systemInstruction',
  'contents',
  'generationConfig',
  'tools',
  'safetySettings',
])

export const MAX_GENERATE_BODY_BYTES = 2 * 1024 * 1024 // 2 MB
export const MAX_IMAGE_BODY_BYTES = 16 * 1024 * 1024 // 16 MB
export const MAX_GENERATE_RESPONSE_BYTES = 4 * 1024 * 1024 // 4 MB
export const MAX_IMAGE_RESPONSE_BYTES = 32 * 1024 * 1024 // 32 MB
export const GENERATE_TIMEOUT_MS = 45_000
export const IMAGE_TIMEOUT_MS = 90_000

export interface GeminiProxyEnv {
  GEMINI_API_KEY?: string
  DANTE_PROXY_AUTH_TOKEN?: string
  DANTE_PROXY_PLAN_NAME?: string
  DANTE_JWT_PUBLIC_JWK?: string
  DANTE_JWT_ISSUER?: string
  DANTE_JWT_AUDIENCE?: string
  DB?: D1DatabaseLike
}

interface AuthenticatedPrincipal {
  mode: 'static' | 'jwt'
  userId: string
  workspaceId: string
  tier: DantePlanTier
  planName: string
  bearerToken: string
  claims?: DanteJwtClaims
}

export interface GeminiProxyPayload {
  model?: unknown
  task?: unknown
  request?: unknown
}

const NO_STORE_HEADERS: Record<string, string> = {
  'Content-Type': 'application/json; charset=utf-8',
  'Cache-Control': 'no-store',
  'X-Content-Type-Options': 'nosniff',
}

function jsonResponse(
  body: Record<string, unknown>,
  status: number,
  extraHeaders?: Record<string, string>,
): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: extraHeaders ? { ...NO_STORE_HEADERS, ...extraHeaders } : NO_STORE_HEADERS,
  })
}

class PayloadLimitError extends Error {
  constructor() {
    super('Payload exceeds byte limit')
    this.name = 'PayloadLimitError'
  }
}

async function readStreamWithLimit(
  stream: ReadableStream<Uint8Array> | null,
  fallbackBuffer: () => Promise<ArrayBuffer>,
  maxBytes: number,
): Promise<Uint8Array<ArrayBuffer>> {
  if (!stream) {
    const buf = new Uint8Array(await fallbackBuffer())
    if (buf.byteLength > maxBytes) {
      throw new PayloadLimitError()
    }
    return buf
  }

  const reader = stream.getReader()
  const chunks: Uint8Array[] = []
  let total = 0
  try {
    while (true) {
      const { done, value } = await reader.read()
      if (done) break
      if (!value) continue
      total += value.byteLength
      if (total > maxBytes) {
        await reader.cancel().catch(() => {})
        throw new PayloadLimitError()
      }
      chunks.push(value)
    }
  } finally {
    reader.releaseLock()
  }

  const merged = new Uint8Array(total)
  let offset = 0
  for (const chunk of chunks) {
    merged.set(chunk, offset)
    offset += chunk.byteLength
  }
  return merged
}

/**
 * Constant-time string comparison using fixed-length SHA-256 digests so
 * neither character contents nor secret length leak via timing.
 */
export async function constantTimeEqual(a: string, b: string): Promise<boolean> {
  const enc = new TextEncoder()
  const [aDigest, bDigest] = await Promise.all([
    crypto.subtle.digest('SHA-256', enc.encode(a)),
    crypto.subtle.digest('SHA-256', enc.encode(b)),
  ])
  const aBytes = new Uint8Array(aDigest)
  const bBytes = new Uint8Array(bDigest)
  let diff = aBytes.length ^ bBytes.length
  for (let i = 0; i < aBytes.length; i++) {
    diff |= (aBytes[i] ?? 0) ^ (bBytes[i] ?? 0)
  }
  return diff === 0
}

export function redactSecrets(input: string, knownSecrets: string[] = []): string {
  let out = input
  for (const rawSecret of knownSecrets) {
    const secret = rawSecret.trim()
    if (secret.length >= 6) {
      out = out.split(secret).join('[REDACTED]')
    }
  }
  out = out.replace(/AIza[0-9A-Za-z_-]{16,}/g, '[REDACTED_API_KEY]')
  out = out.replace(/Bearer\s+[A-Za-z0-9._~+/=-]{8,}/gi, 'Bearer [REDACTED_TOKEN]')
  out = out.replace(/([?&]key=)[^&\s"']+/gi, '$1[REDACTED]')
  return out
}

export function resolveEnv(override?: GeminiProxyEnv): GeminiProxyEnv {
  if (override) return override
  const procEnv = typeof process !== 'undefined' ? process.env : undefined
  return {
    GEMINI_API_KEY: procEnv?.GEMINI_API_KEY,
    DANTE_PROXY_AUTH_TOKEN: procEnv?.DANTE_PROXY_AUTH_TOKEN,
    DANTE_PROXY_PLAN_NAME: procEnv?.DANTE_PROXY_PLAN_NAME,
    DANTE_JWT_PUBLIC_JWK: procEnv?.DANTE_JWT_PUBLIC_JWK,
    DANTE_JWT_ISSUER: procEnv?.DANTE_JWT_ISSUER,
    DANTE_JWT_AUDIENCE: procEnv?.DANTE_JWT_AUDIENCE,
  }
}

async function authenticateRequest(
  request: Request,
  env: GeminiProxyEnv,
  jwtPublicKeyOverride?: CryptoKey,
): Promise<{ principal?: AuthenticatedPrincipal; errorResponse?: Response }> {
  const expectedStaticToken = env.DANTE_PROXY_AUTH_TOKEN?.trim() ?? ''
  const jwtPublicJwk = env.DANTE_JWT_PUBLIC_JWK?.trim() ?? ''
  const hasJwtVerifier = Boolean(jwtPublicKeyOverride || jwtPublicJwk)

  if (!expectedStaticToken && !hasJwtVerifier) {
    return {
      errorResponse: jsonResponse(
        { error: { code: 503, message: 'Hosted Gemini proxy is not configured on this deployment.' } },
        503,
      ),
    }
  }

  const authHeader = request.headers.get('authorization')?.trim() ?? ''
  const match = /^Bearer\s+(.+)$/i.exec(authHeader)
  const candidateToken = match?.[1]?.trim() ?? ''
  if (!candidateToken) {
    return {
      errorResponse: jsonResponse(
        { error: { code: 401, message: 'Invalid or missing Hosted Proxy Bearer token.' } },
        401,
      ),
    }
  }

  // 1. Multi-tenant ES256 JWT authentication (3 dot-separated segments)
  if (hasJwtVerifier && candidateToken.split('.').length === 3) {
    const claims = await verifyES256Jwt(
      candidateToken,
      jwtPublicKeyOverride ?? jwtPublicJwk,
      {
        expectedIssuer: env.DANTE_JWT_ISSUER?.trim() || undefined,
        expectedAudience: env.DANTE_JWT_AUDIENCE?.trim() || undefined,
      },
    )
    if (claims) {
      return {
        principal: {
          mode: 'jwt',
          userId: claims.sub,
          workspaceId: claims.wid,
          tier: claims.tier,
          planName: `Dante Cloud (${claims.tier})`,
          bearerToken: candidateToken,
          claims,
        },
      }
    }
  }

  // 2. Legacy single-tenant static Bearer token fallback (constant-time SHA-256 compare)
  if (expectedStaticToken && (await constantTimeEqual(candidateToken, expectedStaticToken))) {
    return {
      principal: {
        mode: 'static',
        userId: 'static-host',
        workspaceId: 'static-workspace',
        tier: 'studio',
        planName: env.DANTE_PROXY_PLAN_NAME?.trim() || 'Dante Hosted Proxy',
        bearerToken: candidateToken,
      },
    }
  }

  return {
    errorResponse: jsonResponse(
      { error: { code: 401, message: 'Invalid or missing Hosted Proxy Bearer token.' } },
      401,
    ),
  }
}

function resolveQuotaStore(env: GeminiProxyEnv, override?: AIQuotaStore): AIQuotaStore | null {
  if (override) return override
  if (env.DB) return new D1AIQuotaStore(env.DB)
  return null
}

function sanitizeRetryAfterHeader(raw: string | null): string | null {
  if (!raw) return null
  const trimmed = raw.trim()
  if (!trimmed || trimmed.length > 64) return null
  if (/^\d+(\.\d+)?$/.test(trimmed)) return trimmed
  if (/^[A-Za-z0-9,:\- ]+$/.test(trimmed)) return trimmed
  return null
}

export async function handleGeminiProxyStatus(
  request: Request,
  envOverride?: GeminiProxyEnv,
  options?: {
    quotaStore?: AIQuotaStore
    jwtPublicKey?: CryptoKey
  },
): Promise<Response> {
  const env = resolveEnv(envOverride)
  const auth = await authenticateRequest(request, env, options?.jwtPublicKey)
  if (auth.errorResponse || !auth.principal) {
    return auth.errorResponse ?? jsonResponse({ error: { code: 401, message: 'Unauthorized.' } }, 401)
  }

  const hasUpstreamKey = Boolean(env.GEMINI_API_KEY?.trim())
  if (!hasUpstreamKey) {
    return jsonResponse(
      { error: { code: 503, message: 'Upstream Gemini API key is not configured.' } },
      503,
    )
  }

  const principal = auth.principal
  const quotaStore = resolveQuotaStore(env, options?.quotaStore)
  let quotaSummary: Record<string, unknown> | undefined
  if (principal.mode === 'jwt' && quotaStore) {
    const period = currentBillingPeriod()
    const [genUsed, imgUsed] = await Promise.all([
      quotaStore.sumActiveUnits(principal.workspaceId, period, 'generate'),
      quotaStore.sumActiveUnits(principal.workspaceId, period, 'image'),
    ])
    const limits = TIER_MONTHLY_QUOTAS[principal.tier]
    quotaSummary = {
      billingPeriod: period,
      tier: principal.tier,
      generate: { used: genUsed, limit: limits.generate, remaining: Math.max(0, limits.generate - genUsed) },
      image: { used: imgUsed, limit: limits.image, remaining: Math.max(0, limits.image - imgUsed) },
    }
  }

  return jsonResponse(
    {
      ok: true,
      status: 'ready',
      planName: principal.planName,
      authMode: principal.mode,
      ...(quotaSummary ? { quota: quotaSummary } : {}),
    },
    200,
  )
}

export async function handleGeminiProxyForward(
  request: Request,
  kind: 'generate' | 'image',
  options?: {
    env?: GeminiProxyEnv
    fetchImpl?: typeof fetch
    quotaStore?: AIQuotaStore
    jwtPublicKey?: CryptoKey
    maxRequestBytesOverride?: number
    maxResponseBytesOverride?: number
    timeoutMsOverride?: number
  },
): Promise<Response> {
  const env = resolveEnv(options?.env)
  const auth = await authenticateRequest(request, env, options?.jwtPublicKey)
  if (auth.errorResponse || !auth.principal) {
    return auth.errorResponse ?? jsonResponse({ error: { code: 401, message: 'Unauthorized.' } }, 401)
  }
  const principal = auth.principal

  const upstreamKey = env.GEMINI_API_KEY?.trim() ?? ''
  const proxyToken = env.DANTE_PROXY_AUTH_TOKEN?.trim() ?? ''
  if (!upstreamKey) {
    return jsonResponse(
      { error: { code: 503, message: 'Upstream Gemini API key is not configured.' } },
      503,
    )
  }

  const maxRequestBytes =
    options?.maxRequestBytesOverride ??
    (kind === 'image' ? MAX_IMAGE_BODY_BYTES : MAX_GENERATE_BODY_BYTES)
  const maxResponseBytes =
    options?.maxResponseBytesOverride ??
    (kind === 'image' ? MAX_IMAGE_RESPONSE_BYTES : MAX_GENERATE_RESPONSE_BYTES)
  const timeoutMs =
    options?.timeoutMsOverride ?? (kind === 'image' ? IMAGE_TIMEOUT_MS : GENERATE_TIMEOUT_MS)

  const contentLengthHeader = request.headers.get('content-length')
  if (contentLengthHeader) {
    const declared = Number(contentLengthHeader)
    if (Number.isFinite(declared) && declared > maxRequestBytes) {
      return jsonResponse(
        { error: { code: 413, message: 'Request payload exceeds proxy size limit.' } },
        413,
      )
    }
  }

  let rawBytes: Uint8Array
  try {
    rawBytes = await readStreamWithLimit(
      request.body,
      () => request.arrayBuffer(),
      maxRequestBytes,
    )
  } catch (err) {
    if (err instanceof PayloadLimitError) {
      return jsonResponse(
        { error: { code: 413, message: 'Request payload exceeds proxy size limit.' } },
        413,
      )
    }
    return jsonResponse(
      { error: { code: 400, message: 'Could not read request body.' } },
      400,
    )
  }

  const rawText = new TextDecoder().decode(rawBytes)
  let parsed: GeminiProxyPayload
  try {
    parsed = JSON.parse(rawText) as GeminiProxyPayload
  } catch {
    return jsonResponse(
      { error: { code: 400, message: 'Request body must be valid JSON.' } },
      400,
    )
  }

  const model = typeof parsed.model === 'string' ? parsed.model.trim() : ''
  const allowlist = kind === 'image' ? ALLOWED_IMAGE_MODELS : ALLOWED_TEXT_MODELS
  if (!allowlist.has(model)) {
    return jsonResponse(
      { error: { code: 400, message: `Requested model is not permitted for /${kind}.` } },
      400,
    )
  }

  if (principal.mode === 'jwt' && !isModelAllowedForTier(model, principal.tier)) {
    return jsonResponse(
      {
        error: {
          code: 403,
          message: 'Requested Studio Pro model requires a Studio or Enterprise workspace plan (or BYOK mode).',
        },
      },
      403,
      { 'X-Dante-Quota-Charged': '0' },
    )
  }

  if (!parsed.request || typeof parsed.request !== 'object' || Array.isArray(parsed.request)) {
    return jsonResponse(
      { error: { code: 400, message: 'Missing Gemini request payload object.' } },
      400,
    )
  }

  const requestRecord = parsed.request as Record<string, unknown>
  const sanitizedRequest: Record<string, unknown> = {}
  for (const key of Object.keys(requestRecord)) {
    if (!ALLOWED_GEMINI_REQUEST_KEYS.has(key)) {
      return jsonResponse(
        { error: { code: 400, message: 'Gemini request payload contains an unsupported top-level field.' } },
        400,
      )
    }
    sanitizedRequest[key] = requestRecord[key]
  }

  const quotaStore = resolveQuotaStore(env, options?.quotaStore)
  const billingPeriod = currentBillingPeriod()
  const clientIdempotencyKey = sanitizeIdempotencyKey(request.headers.get('x-idempotency-key'))
  const effectiveIdempotencyKey =
    clientIdempotencyKey ?? `${principal.workspaceId}:${crypto.randomUUID()}`

  // Fail closed in multi-tenant JWT mode if no D1/quota store is bound (never silently allow unmetered calls).
  if (principal.mode === 'jwt' && !quotaStore) {
    return jsonResponse(
      { error: { code: 503, message: 'Multi-tenant AI quota ledger is not configured on this deployment.' } },
      503,
      { 'X-Dante-Quota-Charged': '0' },
    )
  }

  let reservedQuota: { limitUnits: number; remainingUnits: number } | null = null
  if (principal.mode === 'jwt' && quotaStore) {
    const requestHash = await hashAIRequestPayload(model, JSON.stringify(sanitizedRequest))
    const limitUnits = TIER_MONTHLY_QUOTAS[principal.tier][kind]
    const reservation = await quotaStore.reserveUnit(
      {
        workspaceId: principal.workspaceId,
        kind,
        idempotencyKey: effectiveIdempotencyKey,
        userId: principal.userId,
        modelId: model,
        requestHash,
        billingPeriod,
        createdAt: Math.floor(Date.now() / 1000),
      },
      limitUnits,
    )

    if (reservation.status === 'duplicate_conflict') {
      return jsonResponse(
        {
          error: {
            code: 409,
            message: 'A request with this X-Idempotency-Key is already in progress or settled. Generate a fresh X-Idempotency-Key for a new prompt.',
          },
        },
        409,
        { 'X-Dante-Quota-Charged': '0' },
      )
    }
    if (reservation.status === 'quota_exceeded') {
      return jsonResponse(
        {
          error: {
            code: 429,
            message: `Monthly ${kind} quota reached (${reservation.usedUnits}/${reservation.limitUnits}). Switch to BYOK mode or upgrade your workspace plan.`,
          },
        },
        429,
        {
          'X-Dante-Quota-Charged': '0',
          'X-Dante-Quota-Remaining': '0',
          'X-Dante-Quota-Limit': String(reservation.limitUnits),
        },
      )
    }
    reservedQuota = {
      limitUnits: reservation.limitUnits,
      remainingUnits: reservation.remainingUnits,
    }
  }

  const upstreamURL = `https://generativelanguage.googleapis.com/v1beta/models/${encodeURIComponent(model)}:generateContent`
  const fetchImpl = options?.fetchImpl ?? fetch

  try {
    const upstreamResponse = await fetchImpl(upstreamURL, {
      method: 'POST',
      redirect: 'error',
      signal: AbortSignal.timeout(timeoutMs),
      headers: {
        'Content-Type': 'application/json',
        Accept: 'application/json',
        'x-goog-api-key': upstreamKey,
      },
      body: JSON.stringify(sanitizedRequest),
    })

    const upstreamBytes = await readStreamWithLimit(
      upstreamResponse.body,
      () => upstreamResponse.arrayBuffer(),
      maxResponseBytes,
    )

    const responseHeaders: Record<string, string> = { ...NO_STORE_HEADERS }
    if (upstreamResponse.status === 429 || upstreamResponse.status === 503) {
      const retryAfter = sanitizeRetryAfterHeader(upstreamResponse.headers.get('retry-after'))
      if (retryAfter) {
        responseHeaders['Retry-After'] = retryAfter
      }
    }

    // Do NOT apply heuristic regex redaction to successful 2xx responses — base64-encoded
    // 2K/4K image bytes frequently contain random 20-char `AIza...` substrings and would corrupt.
    if (upstreamResponse.ok) {
      // Anti-"AI Casino" atomic settlement: commit reserved unit ONLY if Gemini produced usable
      // candidate output; otherwise release reservation so 0 units are charged.
      const usableOutput = hasUsableGeminiCandidate(upstreamBytes)
      if (principal.mode === 'jwt' && quotaStore && reservedQuota) {
        await quotaStore.settleReservation(principal.workspaceId, kind, effectiveIdempotencyKey, {
          state: usableOutput ? 'committed' : 'released',
          unitsCharged: usableOutput ? 1 : 0,
          httpStatus: upstreamResponse.status,
        })
        const remainingAfter = usableOutput
          ? reservedQuota.remainingUnits
          : Math.min(reservedQuota.limitUnits, reservedQuota.remainingUnits + 1)
        responseHeaders['X-Dante-Quota-Charged'] = usableOutput ? '1' : '0'
        responseHeaders['X-Dante-Quota-Remaining'] = String(remainingAfter)
        responseHeaders['X-Dante-Quota-Limit'] = String(reservedQuota.limitUnits)
      }

      return new Response(upstreamBytes, {
        status: upstreamResponse.status,
        headers: responseHeaders,
      })
    }

    // Upstream 4xx/5xx: release reservation so 0 units are charged ("AI Casino" protection).
    if (principal.mode === 'jwt' && quotaStore && reservedQuota) {
      await quotaStore.settleReservation(principal.workspaceId, kind, effectiveIdempotencyKey, {
        state: 'released',
        unitsCharged: 0,
        httpStatus: upstreamResponse.status,
      })
      responseHeaders['X-Dante-Quota-Charged'] = '0'
      responseHeaders['X-Dante-Quota-Remaining'] = String(
        Math.min(reservedQuota.limitUnits, reservedQuota.remainingUnits + 1),
      )
      responseHeaders['X-Dante-Quota-Limit'] = String(reservedQuota.limitUnits)
    }

    const upstreamErrorText = new TextDecoder().decode(upstreamBytes)
    const safeErrorBody = redactSecrets(upstreamErrorText, [
      upstreamKey,
      proxyToken,
      principal.bearerToken,
    ])
    return new Response(safeErrorBody, {
      status: upstreamResponse.status,
      headers: responseHeaders,
    })
  } catch (err) {
    if (principal.mode === 'jwt' && quotaStore && reservedQuota) {
      await quotaStore.settleReservation(principal.workspaceId, kind, effectiveIdempotencyKey, {
        state: 'released',
        unitsCharged: 0,
        httpStatus: 502,
      })
    }
    if (err instanceof PayloadLimitError) {
      return jsonResponse(
        { error: { code: 502, message: 'Upstream Gemini response exceeded proxy size limit.' } },
        502,
        principal.mode === 'jwt' ? { 'X-Dante-Quota-Charged': '0' } : undefined,
      )
    }
    const rawMsg = err instanceof Error ? err.message : 'Upstream request failed.'
    return jsonResponse(
      {
        error: {
          code: 502,
          message: redactSecrets(rawMsg, [upstreamKey, proxyToken, principal.bearerToken]),
        },
      },
      502,
      principal.mode === 'jwt' ? { 'X-Dante-Quota-Charged': '0' } : undefined,
    )
  }
}
