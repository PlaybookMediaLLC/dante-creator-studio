import { type OriginValidationOptions, parseValidatedGoApiOrigin } from './apiProxy'

export const AUTH_EVENT_SIGNATURE_HEADER = 'X-Dante-Auth-Signature'
export const DEFAULT_AUTH_EVENT_MAX_SKEW_SECONDS = 300
export const DEFAULT_AUTH_EVENT_TIMEOUT_MS = 3_000
export const DEFAULT_AUTH_EVENT_RETRY_DELAYS_MS: readonly number[] = [150, 450]

const AUTH_EVENTS_INTERNAL_PATH = '/v1/internal/auth/events'
const UNIX_SECONDS_RE = /^\d+$/
const LOWER_SHA256_HEX_RE = /^[0-9a-f]{64}$/
const SAFE_REQUEST_ID_RE = /^[A-Za-z0-9._-]{1,128}$/
const utf8Encoder = new TextEncoder()

export type BetterAuthLifecycleEventType =
  | 'session.revoked'
  | 'token.revoked'
  | 'user.signed_out'
  | 'user.banned'
  | 'user.deleted'
  | 'user.password_changed'
  | 'organization.created'
  | 'member.added'
  | 'member.removed'
  | 'member.role_updated'
  | 'team.member_removed'
  | 'apikey.revoked'
  | 'scim.user_deprovisioned'

export interface BetterAuthLifecycleEvent {
  event_id: string
  type: BetterAuthLifecycleEventType
  occurred_at: number
  timestamp: string
  user_id?: string
  email?: string
  display_name?: string
  session_id?: string
  token_id?: string
  org_id?: string
  org_name?: string
  org_slug?: string
  team_id?: string
  role?: string
  api_key_id?: string
  api_key_hash?: string
}

export type BetterAuthLifecycleEventInput = Omit<
  BetterAuthLifecycleEvent,
  'event_id' | 'occurred_at' | 'timestamp'
> & {
  event_id?: string
  occurred_at?: number
  timestamp?: string
}

export interface SignedAuthEventPayload {
  header: string
  timestamp: number
  signature: string
}

export interface AuthEventEnv {
  DANTE_AUTH_WEBHOOK_SECRET?: string
  DANTE_GO_API_ORIGIN?: string
  NODE_ENV?: string
}

export interface EmitAuthEventOptions extends OriginValidationOptions {
  secret?: string
  origin?: string
  env?: AuthEventEnv
  fetchImpl?: typeof fetch
  timeoutMs?: number
  requestId?: string
  timestampSec?: number
  retryDelaysMs?: readonly number[]
}

export interface EmitAuthEventResult {
  delivered: boolean
  skipped?: boolean
  status?: number
  reason?: string
  eventId: string
  requestId: string
}

function bytesToLowerHex(bytes: Uint8Array): string {
  let hex = ''
  for (let i = 0; i < bytes.length; i += 1) {
    hex += (bytes[i] ?? 0).toString(16).padStart(2, '0')
  }
  return hex
}

function hexToBytes(hex: string): Uint8Array | null {
  if (hex.length % 2 !== 0) return null
  const out = new Uint8Array(hex.length / 2)
  for (let i = 0; i < out.length; i += 1) {
    const byte = Number.parseInt(hex.slice(i * 2, i * 2 + 2), 16)
    if (Number.isNaN(byte)) return null
    out[i] = byte
  }
  return out
}

function constantTimeBytesEqual(a: Uint8Array, b: Uint8Array): boolean {
  if (a.length !== b.length) {
    return false
  }
  let diff = 0
  for (let i = 0; i < a.length; i += 1) {
    diff |= (a[i] ?? 0) ^ (b[i] ?? 0)
  }
  return diff === 0
}

async function computeHmacSha256Hex(secret: string, message: string): Promise<string> {
  const keyBytes = utf8Encoder.encode(secret)
  const cryptoKey = await crypto.subtle.importKey(
    'raw',
    keyBytes,
    { name: 'HMAC', hash: 'SHA-256' },
    false,
    ['sign'],
  )
  const signatureBuffer = await crypto.subtle.sign('HMAC', cryptoKey, utf8Encoder.encode(message))
  return bytesToLowerHex(new Uint8Array(signatureBuffer))
}

function parseSignatureHeader(header: string): { timestamp: number; signature: string } | null {
  const trimmed = header.trim()
  if (!trimmed) return null

  const parts = trimmed.split(',')
  let rawTimestamp: string | null = null
  let rawSignature: string | null = null

  for (const part of parts) {
    const eqIndex = part.indexOf('=')
    if (eqIndex <= 0) return null
    const key = part.slice(0, eqIndex).trim()
    const value = part.slice(eqIndex + 1).trim()
    if (key === 't') {
      if (rawTimestamp !== null) return null
      rawTimestamp = value
    } else if (key === 'v1') {
      if (rawSignature !== null) return null
      rawSignature = value
    } else {
      return null
    }
  }

  if (!rawTimestamp || !rawSignature) return null
  if (!UNIX_SECONDS_RE.test(rawTimestamp) || !LOWER_SHA256_HEX_RE.test(rawSignature)) {
    return null
  }

  const timestamp = Number(rawTimestamp)
  if (!Number.isSafeInteger(timestamp) || timestamp < 0) {
    return null
  }

  return { timestamp, signature: rawSignature }
}

function readProcessEnvVar(name: keyof AuthEventEnv): string | undefined {
  if (typeof process === 'undefined' || !process.env) {
    return undefined
  }
  return process.env[name]
}

function resolveIsProd(options?: EmitAuthEventOptions): boolean {
  if (typeof options?.isProd === 'boolean') {
    return options.isProd
  }
  const envNodeEnv = options?.env?.NODE_ENV
  if (typeof envNodeEnv === 'string') {
    return envNodeEnv === 'production'
  }
  return readProcessEnvVar('NODE_ENV') === 'production'
}

function resolveRequestId(candidate: string | undefined): string {
  const trimmed = candidate?.trim()
  if (trimmed && SAFE_REQUEST_ID_RE.test(trimmed)) {
    return trimmed
  }
  return crypto.randomUUID()
}

export function createBetterAuthLifecycleEvent(
  input: BetterAuthLifecycleEventInput,
): BetterAuthLifecycleEvent {
  const nowMs = Date.now()
  const rawTimestamp = input.timestamp?.trim()
  const parsedTimestampMs = rawTimestamp ? Date.parse(rawTimestamp) : Number.NaN
  const hasValidOccurredAt =
    typeof input.occurred_at === 'number' &&
    Number.isFinite(input.occurred_at) &&
    input.occurred_at >= 0
  const occurredAt = hasValidOccurredAt
    ? Math.floor(input.occurred_at as number)
    : !Number.isNaN(parsedTimestampMs) && parsedTimestampMs >= 0
      ? Math.floor(parsedTimestampMs / 1000)
      : Math.floor(nowMs / 1000)
  const timestamp =
    rawTimestamp && rawTimestamp.length > 0
      ? rawTimestamp
      : new Date(hasValidOccurredAt ? occurredAt * 1000 : nowMs).toISOString()

  return {
    event_id: input.event_id?.trim() || crypto.randomUUID(),
    type: input.type,
    occurred_at: occurredAt,
    timestamp,
    ...(input.user_id !== undefined ? { user_id: input.user_id } : {}),
    ...(input.email !== undefined ? { email: input.email } : {}),
    ...(input.display_name !== undefined ? { display_name: input.display_name } : {}),
    ...(input.session_id !== undefined ? { session_id: input.session_id } : {}),
    ...(input.token_id !== undefined ? { token_id: input.token_id } : {}),
    ...(input.org_id !== undefined ? { org_id: input.org_id } : {}),
    ...(input.org_name !== undefined ? { org_name: input.org_name } : {}),
    ...(input.org_slug !== undefined ? { org_slug: input.org_slug } : {}),
    ...(input.team_id !== undefined ? { team_id: input.team_id } : {}),
    ...(input.role !== undefined ? { role: input.role } : {}),
    ...(input.api_key_id !== undefined ? { api_key_id: input.api_key_id } : {}),
    ...(input.api_key_hash !== undefined ? { api_key_hash: input.api_key_hash } : {}),
  }
}

/**
 * Signs a raw JSON lifecycle payload using pure Web Crypto HMAC-SHA256 matching
 * Go `dante-api`'s contract:
 * `X-Dante-Auth-Signature: t=<unixSeconds>,v1=<lowercaseHex>` over `"<t>.<rawJsonBody>"`.
 */
export async function signAuthEventPayload(
  secret: string,
  rawBody: string,
  timestampSec?: number,
): Promise<SignedAuthEventPayload> {
  if (!secret || secret.length === 0) {
    throw new Error('Auth event signing secret must be non-empty.')
  }
  const timestamp =
    timestampSec !== undefined ? Math.floor(timestampSec) : Math.floor(Date.now() / 1000)
  if (!Number.isSafeInteger(timestamp) || timestamp < 0) {
    throw new Error('Auth event timestamp must be a non-negative integer Unix timestamp.')
  }
  const signature = await computeHmacSha256Hex(secret, `${timestamp}.${rawBody}`)
  return {
    header: `t=${timestamp},v1=${signature}`,
    timestamp,
    signature,
  }
}

/**
 * Verifies an `X-Dante-Auth-Signature` header using constant-time byte comparison
 * and a replay guard (default ±300 seconds).
 */
export async function verifyAuthEventSignature(
  secret: string,
  rawBody: string,
  header: string,
  nowSec?: number,
  maxSkewSec: number = DEFAULT_AUTH_EVENT_MAX_SKEW_SECONDS,
): Promise<boolean> {
  if (!secret || !header) {
    return false
  }
  if (!Number.isFinite(maxSkewSec) || maxSkewSec < 0) {
    return false
  }

  const parsed = parseSignatureHeader(header)
  if (!parsed) {
    return false
  }

  const effectiveNow = nowSec !== undefined ? Math.floor(nowSec) : Math.floor(Date.now() / 1000)
  if (!Number.isSafeInteger(effectiveNow) || effectiveNow < 0) {
    return false
  }

  if (Math.abs(effectiveNow - parsed.timestamp) > maxSkewSec) {
    return false
  }

  const expectedHex = await computeHmacSha256Hex(secret, `${parsed.timestamp}.${rawBody}`)
  const actualBytes = hexToBytes(parsed.signature)
  const expectedBytes = hexToBytes(expectedHex)
  if (!actualBytes || !expectedBytes) {
    return false
  }

  return constantTimeBytesEqual(actualBytes, expectedBytes)
}

function isRetryableWebhookStatus(status: number): boolean {
  return status === 429 || status >= 500
}

function sleepMs(ms: number): Promise<void> {
  if (ms <= 0) return Promise.resolve()
  return new Promise((resolve) => setTimeout(resolve, ms))
}

function logAuthEventDeliveryFailure(details: {
  eventId: string
  eventType: BetterAuthLifecycleEventType
  requestId: string
  attempts: number
  status?: number
  reason: string
  targetHost?: string
}): void {
  // Structured, redacted operational log — never emit webhook secrets, signatures,
  // raw payloads, emails, or API key hashes.
  console.error(
    '[dante-auth] lifecycle webhook delivery failed',
    JSON.stringify({
      event_id: details.eventId,
      event_type: details.eventType,
      request_id: details.requestId,
      attempts: details.attempts,
      status: details.status ?? null,
      reason: details.reason,
      target_host: details.targetHost ?? null,
    }),
  )
}

/**
 * Emits an HMAC-SHA256 signed Better Auth lifecycle event to Go `dante-api`
 * (`POST <origin>/v1/internal/auth/events`).
 *
 * Validates the target Go API origin against SSRF via `parseValidatedGoApiOrigin`,
 * retries transient failures (network errors, HTTP 429, 5xx) with bounded backoff,
 * logs redacted structured errors if delivery still fails, and fails safe (never
 * throwing uncaught exceptions that disrupt Better Auth flows).
 */
export async function emitBetterAuthLifecycleEvent(
  event: BetterAuthLifecycleEventInput,
  options?: EmitAuthEventOptions,
): Promise<EmitAuthEventResult> {
  const normalized = createBetterAuthLifecycleEvent(event)
  const requestId = resolveRequestId(options?.requestId)

  const secret = (
    options?.secret ??
    options?.env?.DANTE_AUTH_WEBHOOK_SECRET ??
    readProcessEnvVar('DANTE_AUTH_WEBHOOK_SECRET') ??
    ''
  ).trim()

  const rawOrigin = (
    options?.origin ??
    options?.env?.DANTE_GO_API_ORIGIN ??
    readProcessEnvVar('DANTE_GO_API_ORIGIN') ??
    ''
  ).trim()

  if (!secret || !rawOrigin) {
    return {
      delivered: false,
      skipped: true,
      reason: !secret ? 'missing_webhook_secret' : 'missing_go_api_origin',
      eventId: normalized.event_id,
      requestId,
    }
  }

  const validatedOrigin = parseValidatedGoApiOrigin(rawOrigin, {
    isProd: resolveIsProd(options),
    allowLoopbackInProd: options?.allowLoopbackInProd,
    allowedHosts: options?.allowedHosts,
  })
  if (!validatedOrigin) {
    logAuthEventDeliveryFailure({
      eventId: normalized.event_id,
      eventType: normalized.type,
      requestId,
      attempts: 0,
      reason: 'invalid_go_api_origin',
    })
    return {
      delivered: false,
      skipped: false,
      reason: 'invalid_go_api_origin',
      eventId: normalized.event_id,
      requestId,
    }
  }

  const fetchImpl = options?.fetchImpl ?? fetch
  const timeoutMs = options?.timeoutMs ?? DEFAULT_AUTH_EVENT_TIMEOUT_MS
  const retryDelaysMs = options?.retryDelaysMs ?? DEFAULT_AUTH_EVENT_RETRY_DELAYS_MS
  const maxAttempts = retryDelaysMs.length + 1
  const targetUrl = `${validatedOrigin.origin}${AUTH_EVENTS_INTERNAL_PATH}`
  const rawBody = JSON.stringify(normalized)

  let lastStatus: number | undefined
  let lastReason = 'delivery_failed'
  let attemptsMade = 0

  for (let attempt = 0; attempt < maxAttempts; attempt += 1) {
    attemptsMade = attempt + 1
    let retryable = false
    try {
      const { header } = await signAuthEventPayload(secret, rawBody, options?.timestampSec)
      const response = await fetchImpl(targetUrl, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          [AUTH_EVENT_SIGNATURE_HEADER]: header,
          'X-Request-ID': requestId,
        },
        body: rawBody,
        redirect: 'manual',
        signal: AbortSignal.timeout(timeoutMs),
      })

      if (response.ok) {
        return {
          delivered: true,
          status: response.status,
          eventId: normalized.event_id,
          requestId,
        }
      }

      lastStatus = response.status
      lastReason = 'upstream_rejected'
      retryable = isRetryableWebhookStatus(response.status)
      await response.body?.cancel().catch(() => {})
    } catch {
      lastStatus = undefined
      lastReason = 'delivery_failed'
      retryable = true
    }

    if (!retryable || attempt >= retryDelaysMs.length) {
      break
    }
    await sleepMs(retryDelaysMs[attempt] ?? 0)
  }

  logAuthEventDeliveryFailure({
    eventId: normalized.event_id,
    eventType: normalized.type,
    requestId,
    attempts: attemptsMade,
    status: lastStatus,
    reason: lastReason,
    targetHost: validatedOrigin.host,
  })

  return {
    delivered: false,
    ...(lastStatus !== undefined ? { status: lastStatus } : {}),
    reason: lastReason,
    eventId: normalized.event_id,
    requestId,
  }
}
