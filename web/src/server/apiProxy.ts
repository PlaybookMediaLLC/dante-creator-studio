import { hasUnsafePathTraversal } from './urlPolicy'

export const DEFAULT_GO_API_ORIGIN = 'https://api.usedante.app'
export const DEFAULT_AUTH_ORIGIN = 'https://auth.usedante.app'
const DEFAULT_FIRST_PARTY_ORIGIN = 'https://creators.usedante.app'
export const DEFAULT_PROXY_TIMEOUT_MS = 30_000
export const MAX_GO_API_BODY_BYTES = 12 * 1024 * 1024
export const MAX_AUTH_BODY_BYTES = 1 * 1024 * 1024

const STATE_CHANGING_METHODS: ReadonlySet<string> = new Set(['POST', 'PUT', 'PATCH', 'DELETE'])

const DEFAULT_PROD_ALLOWED_HOSTS: readonly string[] = [
  'api.usedante.app',
  'auth.usedante.app',
  'creators.usedante.app',
]

export interface SessionTokenAuthLike {
  api: {
    getToken: (args: { headers: Headers }) => Promise<{ token?: string | null } | null | undefined>
  }
}

export interface OriginValidationOptions {
  isProd?: boolean
  allowLoopbackInProd?: boolean
  allowedHosts?: readonly string[]
}

const ASCII_CTRL_OR_SPACE_RE = /[\u0000-\u0020\u007f]/
const SAFE_REQUEST_ID_RE = /^[A-Za-z0-9._-]{1,128}$/
const BETTER_AUTH_SESSION_COOKIE_RE = /(?:^|;\s*)(?:__Secure-)?better-auth\.session_token=[^;\s]+/
const DIRECTOR_WS_SHORT_PATH_RE = /^\/api\/v1\/director\/([A-Za-z0-9._-]{1,128})\/ws$/
const DIRECTOR_WS_CANONICAL_PATH_RE = /^\/api\/v1\/director\/rooms\/([A-Za-z0-9._-]{1,128})\/ws$/
const WEBSOCKET_HANDSHAKE_HEADERS: readonly [string, string][] = [
  ['sec-websocket-key', 'Sec-WebSocket-Key'],
  ['sec-websocket-version', 'Sec-WebSocket-Version'],
  ['sec-websocket-protocol', 'Sec-WebSocket-Protocol'],
]

function matchDirectorWsRoomId(pathname: string): string | null {
  const canonicalMatch = DIRECTOR_WS_CANONICAL_PATH_RE.exec(pathname)
  if (canonicalMatch?.[1]) {
    return canonicalMatch[1]
  }
  const shortMatch = DIRECTOR_WS_SHORT_PATH_RE.exec(pathname)
  if (shortMatch?.[1] && shortMatch[1] !== 'rooms') {
    return shortMatch[1]
  }
  return null
}

const STRIPPED_UNTRUSTED_IP_HEADERS: ReadonlySet<string> = new Set([
  'x-forwarded-for',
  'x-real-ip',
  'forwarded',
])

const HOP_BY_HOP_HEADERS: ReadonlySet<string> = new Set([
  'connection',
  'keep-alive',
  'proxy-authenticate',
  'proxy-authorization',
  'proxy-connection',
  'te',
  'trailer',
  'transfer-encoding',
  'upgrade',
])

const STRIPPED_OUTBOUND_HEADERS: ReadonlySet<string> = new Set([
  ...HOP_BY_HOP_HEADERS,
  'host',
  'content-length',
  'x-forwarded-host',
  'x-internal-service-secret',
  'x-dante-auth-signature',
  'cf-connecting-ip',
  'cf-ipcountry',
  'cf-ray',
  'cf-visitor',
])

const METADATA_HOSTNAMES: ReadonlySet<string> = new Set([
  'metadata.google.internal',
  'metadata.goog',
  'metadata',
  'instance-data',
])

export interface ApiProxyEnv {
  DANTE_GO_API_ORIGIN?: string
  DANTE_AUTH_ORIGIN?: string
  NODE_ENV?: string
}

export interface ApiProxyOptions extends OriginValidationOptions {
  env?: ApiProxyEnv
  context?: unknown
  origin?: string
  auth?: SessionTokenAuthLike
  resolveSessionJwt?: (request: Request) => Promise<string | null> | string | null
  fetchImpl?: typeof fetch
  timeoutMs?: number
  maxBodyBytes?: number
  allowedOrigins?: readonly string[]
}

function readProcessApiOrigin(): string | undefined {
  if (typeof process === 'undefined' || !process.env) {
    return undefined
  }
  return process.env.DANTE_GO_API_ORIGIN
}

function readContextEnv(context: unknown): ApiProxyEnv | undefined {
  if (typeof context !== 'object' || context === null) {
    return undefined
  }
  const rec = context as Record<string, unknown>
  const cf = rec.cloudflare
  if (typeof cf === 'object' && cf !== null) {
    const cfEnv = (cf as Record<string, unknown>).env
    if (typeof cfEnv === 'object' && cfEnv !== null) {
      return cfEnv as ApiProxyEnv
    }
  }
  const directEnv = rec.env
  if (typeof directEnv === 'object' && directEnv !== null) {
    return directEnv as ApiProxyEnv
  }
  return undefined
}

/**
 * Resolves the configured Go API origin (`DANTE_GO_API_ORIGIN`) from explicit
 * options, Cloudflare Worker runtime env/context, or `process.env`. Returns
 * `null` when unset so standalone Worker fallbacks remain active in unit tests.
 */
export function resolveGoApiOrigin(options?: {
  env?: ApiProxyEnv
  context?: unknown
  origin?: string
}): string | null {
  const cfEnv = readContextEnv(options?.context)
  const raw =
    options?.origin ??
    options?.env?.DANTE_GO_API_ORIGIN ??
    cfEnv?.DANTE_GO_API_ORIGIN ??
    readProcessApiOrigin()
  const trimmed = raw?.trim()
  return trimmed ? trimmed : null
}

function isProductionRuntime(options?: { isProd?: boolean; env?: ApiProxyEnv }): boolean {
  if (typeof options?.isProd === 'boolean') {
    return options.isProd
  }
  const envNodeEnv = options?.env?.NODE_ENV
  if (typeof envNodeEnv === 'string') {
    return envNodeEnv === 'production'
  }
  return typeof process !== 'undefined' && process.env?.NODE_ENV === 'production'
}

function normalizeHostname(hostname: string): string {
  return hostname.toLowerCase().replace(/^\[|\]$/g, '').replace(/\.+$/, '')
}

function isLoopbackHost(hostname: string): boolean {
  const normalized = normalizeHostname(hostname)
  return normalized === 'localhost' || normalized === '127.0.0.1' || normalized === '::1'
}

function parseIpv4Octets(hostname: string): [number, number, number, number] | null {
  const parts = hostname.split('.')
  if (parts.length !== 4) return null
  const nums: number[] = []
  for (const part of parts) {
    if (!/^\d{1,3}$/.test(part)) return null
    const value = Number(part)
    if (!Number.isInteger(value) || value < 0 || value > 255) return null
    nums.push(value)
  }
  const [a, b, c, d] = nums
  if (a === undefined || b === undefined || c === undefined || d === undefined) {
    return null
  }
  return [a, b, c, d]
}

function isForbiddenNonLoopbackHost(hostname: string): boolean {
  const normalized = normalizeHostname(hostname)
  if (!normalized || METADATA_HOSTNAMES.has(normalized)) {
    return true
  }
  if (normalized.endsWith('.internal') || normalized.endsWith('.local')) {
    return true
  }
  // Reject integer/octal/hex shorthand IPv4 forms (e.g. 2130706433 or 0x7f000001).
  if (/^(?:0x[0-9a-f]+|\d+)$/i.test(normalized)) {
    return true
  }

  // Block ALL non-loopback IPv6 literals (catches [::169.254.169.254], NAT64
  // [64:ff9b::169.254.169.254], multicast [ff02::1], link-local, ULA, mapped, etc.).
  if (normalized.includes(':')) {
    return true
  }

  const ipv4 = parseIpv4Octets(normalized)
  if (ipv4) {
    const [a, b] = ipv4
    if (a === 0) return true // 0.0.0.0/8
    if (a === 10) return true // RFC 1918
    if (a === 100 && b >= 64 && b <= 127) return true // CGNAT 100.64.0.0/10
    if (a === 127) return true // non-127.0.0.1 loopback variants
    if (a === 169 && b === 254) return true // Cloud metadata / link-local
    if (a === 172 && b >= 16 && b <= 31) return true // RFC 1918
    if (a === 192 && b === 168) return true // RFC 1918
    if (a === 198 && (b === 18 || b === 19)) return true // Benchmark range
    if (a >= 224) return true // Multicast / reserved
    return false
  }

  return false
}

/**
 * Validates that the configured upstream origin is strictly HTTPS on an allowed
 * host (or explicit local loopback in non-production) with zero credentials,
 * zero path/query smuggling, and zero SSRF metadata/private/IPv6 targets.
 */
export function parseValidatedGoApiOrigin(
  rawOrigin: string | undefined,
  options?: OriginValidationOptions,
): URL | null {
  const candidate = (rawOrigin ?? DEFAULT_GO_API_ORIGIN).trim()
  if (!candidate || ASCII_CTRL_OR_SPACE_RE.test(candidate)) {
    return null
  }

  let parsed: URL
  try {
    parsed = new URL(candidate)
  } catch {
    return null
  }

  if (parsed.username || parsed.password) {
    return null
  }
  if (parsed.pathname !== '/' || parsed.search !== '' || parsed.hash !== '') {
    return null
  }

  const isProd = isProductionRuntime(options)
  const normalizedHost = normalizeHostname(parsed.hostname)
  if (!normalizedHost) {
    return null
  }

  const loopback = isLoopbackHost(normalizedHost)

  if (parsed.protocol === 'http:') {
    if (!loopback || (isProd && options?.allowLoopbackInProd !== true)) {
      return null
    }
    return parsed
  }

  if (parsed.protocol !== 'https:') {
    return null
  }

  if (loopback) {
    if (isProd && options?.allowLoopbackInProd !== true) {
      return null
    }
    return parsed
  }

  if (isForbiddenNonLoopbackHost(normalizedHost)) {
    return null
  }

  if (isProd || options?.allowedHosts) {
    const allowedList = (options?.allowedHosts ?? DEFAULT_PROD_ALLOWED_HOSTS).map((host) =>
      normalizeHostname(host),
    )
    if (!allowedList.includes(normalizedHost)) {
      return null
    }
  }

  return parsed
}

function collectConnectionHeaderTokens(headers: Headers): Set<string> {
  const extra = new Set<string>()
  const raw = headers.get('connection')
  if (!raw) return extra
  for (const part of raw.split(',')) {
    const token = part.trim().toLowerCase()
    if (token) {
      extra.add(token)
    }
  }
  return extra
}

function resolveRequestId(incoming: string | null): string {
  if (incoming && SAFE_REQUEST_ID_RE.test(incoming.trim())) {
    return incoming.trim()
  }
  return crypto.randomUUID()
}

function exceedsContentLengthCap(request: Request, maxBytes: number): boolean {
  const raw = request.headers.get('content-length')?.trim()
  if (!raw) return false
  const declared = Number(raw)
  return Number.isFinite(declared) && declared > maxBytes
}

function parseNormalizedOrigin(raw: string | null): string | null {
  const trimmed = raw?.trim() ?? ''
  if (!trimmed || trimmed.toLowerCase() === 'null' || ASCII_CTRL_OR_SPACE_RE.test(trimmed)) {
    return null
  }
  try {
    const parsed = new URL(trimmed)
    if (parsed.protocol !== 'https:' && parsed.protocol !== 'http:') {
      return null
    }
    if (!parsed.origin || parsed.origin === 'null') {
      return null
    }
    return parsed.origin
  } catch {
    return null
  }
}

function buildAllowedFirstPartyOrigins(
  incomingOrigin: string,
  explicitAllowedOrigins?: readonly string[],
): Set<string> {
  const allowed = new Set<string>()
  const sources = explicitAllowedOrigins ?? [incomingOrigin, DEFAULT_FIRST_PARTY_ORIGIN]
  for (const candidate of sources) {
    const normalized = parseNormalizedOrigin(candidate)
    if (normalized) {
      allowed.add(normalized)
    }
  }
  return allowed
}

function isForbiddenInternalPath(pathname: string): boolean {
  let decoded = pathname
  try {
    decoded = decodeURIComponent(pathname)
  } catch {
    return true
  }
  const normalized = decoded.replace(/\/+/g, '/').toLowerCase()
  return (
    normalized === '/api/v1/internal' ||
    normalized.startsWith('/api/v1/internal/') ||
    normalized.startsWith('/v1/internal')
  )
}

function isBillingWebhookPath(pathname: string): boolean {
  const normalized = pathname.replace(/\/+/g, '/').toLowerCase()
  return (
    normalized === '/api/v1/billing/webhooks' ||
    normalized.startsWith('/api/v1/billing/webhooks/')
  )
}

async function readBoundedRequestBody(
  request: Request,
  maxBytes: number,
): Promise<{ exceeded: true } | { exceeded: false; body: Uint8Array<ArrayBuffer> | undefined }> {
  if (exceedsContentLengthCap(request, maxBytes)) {
    await request.body?.cancel().catch(() => {})
    return { exceeded: true }
  }
  if (!request.body) {
    return { exceeded: false, body: undefined }
  }
  const reader = request.body.getReader()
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
        return { exceeded: true }
      }
      chunks.push(value)
    }
  } finally {
    reader.releaseLock()
  }
  if (total === 0) {
    return { exceeded: false, body: undefined }
  }
  const combined = new Uint8Array(total)
  let offset = 0
  for (const chunk of chunks) {
    combined.set(chunk, offset)
    offset += chunk.byteLength
  }
  return { exceeded: false, body: combined }
}

function isAbortOrTimeoutError(error: unknown): boolean {
  if (error instanceof DOMException) {
    return error.name === 'AbortError' || error.name === 'TimeoutError'
  }
  if (error instanceof Error) {
    return error.name === 'AbortError' || error.name === 'TimeoutError'
  }
  return false
}

function copyResponseHeadersPreservingSetCookie(
  upstreamHeaders: Headers,
  extraHopByHop: ReadonlySet<string>,
): Headers {
  const responseHeaders = new Headers()
  for (const [rawKey, value] of upstreamHeaders.entries()) {
    const key = rawKey.toLowerCase()
    if (key === 'set-cookie' || HOP_BY_HOP_HEADERS.has(key) || extraHopByHop.has(key)) {
      continue
    }
    responseHeaders.append(rawKey, value)
  }

  const headersWithGetSetCookie = upstreamHeaders as Headers & {
    getSetCookie?: () => string[]
  }
  if (typeof headersWithGetSetCookie.getSetCookie === 'function') {
    for (const cookie of headersWithGetSetCookie.getSetCookie()) {
      responseHeaders.append('Set-Cookie', cookie)
    }
  } else {
    const fallbackCookie = upstreamHeaders.get('set-cookie')
    if (fallbackCookie) {
      responseHeaders.append('Set-Cookie', fallbackCookie)
    }
  }

  return responseHeaders
}

export function hasBetterAuthSessionCookie(cookieHeader: string | null): boolean {
  if (!cookieHeader) return false
  return BETTER_AUTH_SESSION_COOKIE_RE.test(cookieHeader)
}

function proxyErrorResponse(
  status: number,
  code: string,
  message: string,
  requestId: string,
): Response {
  return new Response(
    JSON.stringify({
      error: {
        code,
        message,
        requestId,
      },
    }),
    {
      status,
      headers: {
        'Content-Type': 'application/json; charset=utf-8',
        'X-Content-Type-Options': 'nosniff',
        'Cache-Control': 'no-store',
        'X-Request-ID': requestId,
      },
    },
  )
}

async function resolveSessionJwtFromAuth(
  request: Request,
  options?: ApiProxyOptions,
  requestId?: string,
): Promise<string | null> {
  if (options?.resolveSessionJwt) {
    return await options.resolveSessionJwt(request)
  }
  const cookieHeader = request.headers.get('cookie')
  if (!hasBetterAuthSessionCookie(cookieHeader)) {
    return null
  }
  if (options?.auth) {
    try {
      const tokenResult = await options.auth.api.getToken({
        headers: request.headers,
      })
      if (tokenResult && typeof tokenResult.token === 'string' && tokenResult.token.length > 0) {
        return tokenResult.token
      }
    } catch {
      return null
    }
    return null
  }
  // Edge Worker path: exchange Better Auth session cookie via the dedicated Better Auth runtime
  // (`DANTE_AUTH_ORIGIN/api/auth/token`) without bundling kysely/samlify/webauthn into the CF Worker.
  const cfEnv = readContextEnv(options?.context)
  const authOrigin =
    options?.env?.DANTE_AUTH_ORIGIN ??
    cfEnv?.DANTE_AUTH_ORIGIN ??
    (typeof process !== 'undefined' ? process.env?.DANTE_AUTH_ORIGIN : undefined) ??
    DEFAULT_AUTH_ORIGIN
  const validatedAuthOrigin = parseValidatedGoApiOrigin(authOrigin, {
    isProd: isProductionRuntime(options),
    allowLoopbackInProd: options?.allowLoopbackInProd,
    allowedHosts: options?.allowedHosts,
  })
  if (!validatedAuthOrigin) return null
  const fetchImpl = options?.fetchImpl ?? fetch
  const tokenHeaders = new Headers({
    cookie: cookieHeader ?? '',
    accept: 'application/json',
    'X-Request-ID': requestId ?? resolveRequestId(request.headers.get('x-request-id')),
  })
  const cfConnectingIp = request.headers.get('cf-connecting-ip')?.trim() ?? ''
  if (cfConnectingIp && !ASCII_CTRL_OR_SPACE_RE.test(cfConnectingIp)) {
    tokenHeaders.set('CF-Connecting-IP', cfConnectingIp)
  }
  try {
    const tokenRes = await fetchImpl(`${validatedAuthOrigin.origin}/api/auth/token`, {
      method: 'GET',
      redirect: 'manual',
      headers: tokenHeaders,
      signal: AbortSignal.timeout(5_000),
    })
    if (!tokenRes.ok) {
      await tokenRes.body?.cancel().catch(() => {})
      return null
    }
    const body = (await tokenRes.json().catch(() => null)) as { token?: unknown } | null
    return typeof body?.token === 'string' && body.token.length > 0 ? body.token : null
  } catch {
    return null
  }
}

/**
 * Thin, hardened Cloudflare edge proxy forwarding `/api/auth/*` to the dedicated
 * 18-plugin Better Auth Enterprise service (`DANTE_AUTH_ORIGIN`) while preserving
 * multi-value `Set-Cookie` headers and `X-Content-Type-Options: nosniff`.
 */
export interface AuthHandlerLike {
  handler: (request: Request) => Promise<Response>
}

export async function dispatchBetterAuthRequest(
  request: Request,
  authInstance?: AuthHandlerLike,
  options?: ApiProxyOptions,
): Promise<Response> {
  if (!authInstance) {
    return proxyBetterAuthRequest(request, options)
  }

  const upstream = await authInstance.handler(request)
  const headers = copyResponseHeadersPreservingSetCookie(upstream.headers, new Set())
  headers.set('X-Content-Type-Options', 'nosniff')
  if (!headers.has('Cache-Control')) {
    headers.set('Cache-Control', 'no-store')
  }

  return new Response(request.method.toUpperCase() === 'HEAD' ? null : upstream.body, {
    status: upstream.status,
    statusText: upstream.statusText,
    headers,
  })
}

export async function proxyBetterAuthRequest(
  request: Request,
  options?: {
    env?: ApiProxyEnv
    context?: unknown
    origin?: string
    fetchImpl?: typeof fetch
    timeoutMs?: number
    maxBodyBytes?: number
    isProd?: boolean
    allowLoopbackInProd?: boolean
    allowedHosts?: readonly string[]
  },
): Promise<Response> {
  const requestId = resolveRequestId(request.headers.get('x-request-id'))
  const cfEnv = readContextEnv(options?.context)
  const configuredOrigin =
    options?.origin ??
    options?.env?.DANTE_AUTH_ORIGIN ??
    cfEnv?.DANTE_AUTH_ORIGIN ??
    (typeof process !== 'undefined' ? process.env?.DANTE_AUTH_ORIGIN : undefined) ??
    DEFAULT_AUTH_ORIGIN
  const validatedOrigin = parseValidatedGoApiOrigin(configuredOrigin, {
    isProd: isProductionRuntime(options),
    allowLoopbackInProd: options?.allowLoopbackInProd,
    allowedHosts: options?.allowedHosts,
  })
  if (!validatedOrigin) {
    return proxyErrorResponse(502, 'INVALID_AUTH_ORIGIN', 'Configured auth origin is not permitted.', requestId)
  }

  const method = request.method.toUpperCase()
  const hasBody = method !== 'GET' && method !== 'HEAD'
  const maxBodyBytes = options?.maxBodyBytes ?? MAX_AUTH_BODY_BYTES
  if (exceedsContentLengthCap(request, maxBodyBytes)) {
    return proxyErrorResponse(413, 'PAYLOAD_TOO_LARGE', 'Request body exceeds auth proxy size limit.', requestId)
  }

  let incomingUrl: URL
  try {
    incomingUrl = new URL(request.url)
  } catch {
    return proxyErrorResponse(400, 'INVALID_URL', 'Malformed request URL.', requestId)
  }

  if (!incomingUrl.pathname.startsWith('/api/auth/') && incomingUrl.pathname !== '/api/auth') {
    return proxyErrorResponse(400, 'INVALID_AUTH_PATH', 'Auth proxy only permits /api/auth/* paths.', requestId)
  }
  if (hasUnsafePathTraversal(request.url, incomingUrl.pathname)) {
    return proxyErrorResponse(400, 'INVALID_PATH', 'Path traversal is not permitted.', requestId)
  }

  let bufferedBody: Uint8Array<ArrayBuffer> | undefined
  if (hasBody) {
    const bodyResult = await readBoundedRequestBody(request, maxBodyBytes)
    if (bodyResult.exceeded) {
      return proxyErrorResponse(
        413,
        'PAYLOAD_TOO_LARGE',
        'Request body exceeds auth proxy size limit.',
        requestId,
      )
    }
    bufferedBody = bodyResult.body
  }

  const outboundConnectionTokens = collectConnectionHeaderTokens(request.headers)
  const outboundHeaders = new Headers()
  request.headers.forEach((value, key) => {
    const lower = key.toLowerCase()
    if (
      !STRIPPED_OUTBOUND_HEADERS.has(lower) &&
      !STRIPPED_UNTRUSTED_IP_HEADERS.has(lower) &&
      !outboundConnectionTokens.has(lower)
    ) {
      outboundHeaders.append(key, value)
    }
  })
  // Preserve Cloudflare's authoritative client IP header for Better Auth per-IP rate limiting
  // while keeping untrusted client-supplied forwarding headers stripped.
  const cfConnectingIp = request.headers.get('cf-connecting-ip')?.trim() ?? ''
  if (cfConnectingIp && !ASCII_CTRL_OR_SPACE_RE.test(cfConnectingIp)) {
    outboundHeaders.set('CF-Connecting-IP', cfConnectingIp)
  }
  outboundHeaders.set('X-Request-ID', requestId)

  const targetUrl = `${validatedOrigin.origin}${incomingUrl.pathname}${incomingUrl.search}`
  const fetchImpl = options?.fetchImpl ?? fetch
  const timeoutMs = options?.timeoutMs ?? DEFAULT_PROXY_TIMEOUT_MS
  const controller = new AbortController()
  const timer = setTimeout(() => controller.abort(), timeoutMs)

  try {
    const upstream = await fetchImpl(targetUrl, {
      method,
      headers: outboundHeaders,
      body: hasBody ? bufferedBody : undefined,
      redirect: 'manual',
      signal: controller.signal,
    })

    const upstreamConnectionTokens = collectConnectionHeaderTokens(upstream.headers)
    const responseHeaders = copyResponseHeadersPreservingSetCookie(
      upstream.headers,
      upstreamConnectionTokens,
    )
    responseHeaders.set('X-Content-Type-Options', 'nosniff')
    responseHeaders.set('X-Request-ID', requestId)
    if (!responseHeaders.has('Cache-Control')) {
      responseHeaders.set('Cache-Control', 'no-store')
    }
    return new Response(method === 'HEAD' ? null : upstream.body, {
      status: upstream.status,
      statusText: upstream.statusText,
      headers: responseHeaders,
    })
  } catch (error) {
    const isTimeout = isAbortOrTimeoutError(error)
    return proxyErrorResponse(
      isTimeout ? 504 : 502,
      isTimeout ? 'AUTH_UPSTREAM_TIMEOUT' : 'AUTH_UPSTREAM_UNAVAILABLE',
      isTimeout ? 'Better Auth service timed out.' : 'Better Auth service unavailable.',
      requestId,
    )
  } finally {
    clearTimeout(timer)
  }
}

/**
 * Thin, hardened first-party Cloudflare edge proxy forwarding `/api/v1/*`
 * traffic (rewritten to `/v1/*`) to the Go `dante-api` backend with SSRF origin
 * validation, hop-by-hop and Cookie header stripping, `X-Request-ID` tracing,
 * Better Auth JWT injection, multi-value `Set-Cookie` preservation, and strict
 * `nosniff` + `no-store` response headers.
 */
export async function proxyGoApiRequest(
  request: Request,
  options?: ApiProxyOptions,
): Promise<Response> {
  const requestId = resolveRequestId(request.headers.get('x-request-id'))

  const configuredOrigin = resolveGoApiOrigin(options) ?? DEFAULT_GO_API_ORIGIN
  const validatedOrigin = parseValidatedGoApiOrigin(configuredOrigin, {
    isProd: isProductionRuntime(options),
    allowLoopbackInProd: options?.allowLoopbackInProd,
    allowedHosts: options?.allowedHosts,
  })
  if (!validatedOrigin) {
    return proxyErrorResponse(
      500,
      'invalid_upstream_origin',
      'Configured Go API origin failed security policy validation.',
      requestId,
    )
  }

  let incomingUrl: URL
  try {
    incomingUrl = new URL(request.url)
  } catch {
    return proxyErrorResponse(400, 'invalid_request_url', 'Request URL is malformed.', requestId)
  }

  if (hasUnsafePathTraversal(request.url, incomingUrl.pathname)) {
    return proxyErrorResponse(
      400,
      'invalid_proxy_path',
      'Edge API proxy only forwards canonical /api/v1/* paths.',
      requestId,
    )
  }

  if (isForbiddenInternalPath(incomingUrl.pathname)) {
    return proxyErrorResponse(
      403,
      'FORBIDDEN_INTERNAL_PATH',
      'Internal backend routes are not accessible through the public edge proxy.',
      requestId,
    )
  }

  if (!(incomingUrl.pathname === '/api/v1' || incomingUrl.pathname.startsWith('/api/v1/'))) {
    return proxyErrorResponse(
      400,
      'invalid_proxy_path',
      'Edge API proxy only forwards canonical /api/v1/* paths.',
      requestId,
    )
  }

  const method = request.method.toUpperCase()
  const hasBody = method !== 'GET' && method !== 'HEAD'
  const isWebSocketUpgrade =
    request.headers.get('upgrade')?.trim().toLowerCase() === 'websocket'
  const directorWsRoomId = isWebSocketUpgrade
    ? matchDirectorWsRoomId(incomingUrl.pathname)
    : null

  if (isWebSocketUpgrade) {
    if (method !== 'GET' || !directorWsRoomId) {
      return proxyErrorResponse(
        403,
        'WEBSOCKET_UPGRADE_FORBIDDEN',
        'WebSocket upgrades are only permitted on /api/v1/director/<roomId>/ws or /api/v1/director/rooms/<roomId>/ws.',
        requestId,
      )
    }
    const wsSecFetchSite = request.headers.get('sec-fetch-site')?.trim().toLowerCase()
    const wsAllowedOrigins = buildAllowedFirstPartyOrigins(
      incomingUrl.origin,
      options?.allowedOrigins,
    )
    const wsOrigin = parseNormalizedOrigin(request.headers.get('origin'))
    if (wsSecFetchSite === 'cross-site' || !wsOrigin || !wsAllowedOrigins.has(wsOrigin)) {
      return proxyErrorResponse(
        403,
        'WEBSOCKET_ORIGIN_REJECTED',
        'WebSocket upgrade requires a valid first-party Origin header.',
        requestId,
      )
    }
  }

  const incomingAuth = request.headers.get('authorization')?.trim() ?? ''
  const incomingApiKey = request.headers.get('x-api-key')?.trim() ?? ''
  const hasExplicitBearer =
    incomingAuth.toLowerCase().startsWith('bearer ') && incomingAuth.slice(7).trim().length > 0
  const hasExplicitApiKey = incomingApiKey.length > 0
  const hasSessionCookie = hasBetterAuthSessionCookie(request.headers.get('cookie'))
  const isBillingWebhook = isBillingWebhookPath(incomingUrl.pathname)

  // Strict CSRF enforcement on state-changing requests BEFORE cookie-to-JWT exchange or forwarding.
  // Explicitly exempt third-party signed billing webhooks (`/api/v1/billing/webhooks/*`), matching Go security.go.
  if (STATE_CHANGING_METHODS.has(method) && !isBillingWebhook) {
    const secFetchSite = request.headers.get('sec-fetch-site')?.trim().toLowerCase()
    if (secFetchSite === 'cross-site') {
      return proxyErrorResponse(
        403,
        'CSRF_REJECTED',
        'Cross-site state-changing requests are not permitted.',
        requestId,
      )
    }

    const allowedOrigins = buildAllowedFirstPartyOrigins(
      incomingUrl.origin,
      options?.allowedOrigins,
    )
    if (request.headers.has('origin')) {
      const origin = parseNormalizedOrigin(request.headers.get('origin'))
      if (!origin || !allowedOrigins.has(origin)) {
        return proxyErrorResponse(
          403,
          'CSRF_REJECTED',
          'Origin header does not match an allowed first-party origin.',
          requestId,
        )
      }
    } else if (hasSessionCookie && !hasExplicitBearer && !hasExplicitApiKey) {
      const refererOrigin = parseNormalizedOrigin(request.headers.get('referer'))
      if (!refererOrigin || !allowedOrigins.has(refererOrigin)) {
        return proxyErrorResponse(
          403,
          'CSRF_REJECTED',
          'Cookie-authenticated state-changing requests require a valid first-party Origin or Referer.',
          requestId,
        )
      }
    }
  }

  const maxBodyBytes = options?.maxBodyBytes ?? MAX_GO_API_BODY_BYTES
  if (exceedsContentLengthCap(request, maxBodyBytes)) {
    return proxyErrorResponse(
      413,
      'PAYLOAD_TOO_LARGE',
      'Request body exceeds Go API proxy size limit.',
      requestId,
    )
  }

  let bufferedBody: Uint8Array<ArrayBuffer> | undefined
  if (hasBody) {
    const bodyResult = await readBoundedRequestBody(request, maxBodyBytes)
    if (bodyResult.exceeded) {
      return proxyErrorResponse(
        413,
        'PAYLOAD_TOO_LARGE',
        'Request body exceeds Go API proxy size limit.',
        requestId,
      )
    }
    bufferedBody = bodyResult.body
  }

  const targetPath =
    isWebSocketUpgrade && directorWsRoomId
      ? `/v1/director/rooms/${directorWsRoomId}/ws`
      : incomingUrl.pathname.replace(/^\/api\/v1(?=\/|$)/, '/v1')
  const targetUrl = new URL(targetPath + incomingUrl.search, validatedOrigin)
  const extraHopByHop = collectConnectionHeaderTokens(request.headers)
  const outboundHeaders = new Headers()

  for (const [rawKey, value] of request.headers.entries()) {
    const key = rawKey.toLowerCase()
    if (
      key === 'cookie' ||
      STRIPPED_OUTBOUND_HEADERS.has(key) ||
      STRIPPED_UNTRUSTED_IP_HEADERS.has(key) ||
      extraHopByHop.has(key)
    ) {
      continue
    }
    outboundHeaders.append(rawKey, value)
  }

  // Preserve Cloudflare's authoritative client IP header for Go API rate limiting & audit hashing
  // while keeping untrusted client-supplied forwarding headers stripped.
  const cfConnectingIp = request.headers.get('cf-connecting-ip')?.trim() ?? ''
  if (cfConnectingIp && !ASCII_CTRL_OR_SPACE_RE.test(cfConnectingIp)) {
    outboundHeaders.set('CF-Connecting-IP', cfConnectingIp)
  }

  if (isWebSocketUpgrade) {
    outboundHeaders.set('Upgrade', 'websocket')
    outboundHeaders.set('Connection', 'Upgrade')
    for (const [lowerName, canonicalName] of WEBSOCKET_HANDSHAKE_HEADERS) {
      const value = request.headers.get(lowerName)?.trim()
      if (value) {
        outboundHeaders.set(canonicalName, value)
      }
    }
  }

  outboundHeaders.set('X-Request-ID', requestId)

  // Attach Better Auth JWT when the caller did not already present an explicit
  // Bearer token or X-API-Key (e.g. dante_... from OBS / Stream Deck / CLI).
  // Never inject a Better Auth user JWT over PIN-paired Director WS upgrades;
  // browser Director WS authenticates via first-frame `{ type: 'auth', token }`.
  // Cookie was intentionally omitted from outboundHeaders so Go API receives only
  // the explicit credential or minted Bearer JWT (zero cookie leakage).
  if (outboundHeaders.has('x-api-key') && !hasExplicitApiKey) {
    outboundHeaders.delete('x-api-key')
  }
  if (!isWebSocketUpgrade && !isBillingWebhook && !hasExplicitBearer && !hasExplicitApiKey) {
    const sessionJwt = await resolveSessionJwtFromAuth(request, options, requestId)
    if (sessionJwt) {
      outboundHeaders.set('Authorization', `Bearer ${sessionJwt}`)
    }
  }

  const fetchImpl = options?.fetchImpl ?? fetch
  const timeoutMs = options?.timeoutMs ?? DEFAULT_PROXY_TIMEOUT_MS
  const controller = new AbortController()
  const timer = setTimeout(() => controller.abort(), timeoutMs)

  try {
    const upstreamResponse = await fetchImpl(targetUrl.toString(), {
      method,
      headers: outboundHeaders,
      body: hasBody ? bufferedBody : undefined,
      redirect: 'manual',
      signal: controller.signal,
    })

    if (
      isWebSocketUpgrade &&
      (upstreamResponse.status === 101 ||
        Boolean((upstreamResponse as Response & { webSocket?: unknown }).webSocket))
    ) {
      return upstreamResponse
    }

    const upstreamExtraHop = collectConnectionHeaderTokens(upstreamResponse.headers)
    const responseHeaders = copyResponseHeadersPreservingSetCookie(
      upstreamResponse.headers,
      upstreamExtraHop,
    )

    responseHeaders.set('X-Content-Type-Options', 'nosniff')
    responseHeaders.set('Cache-Control', 'no-store')
    responseHeaders.set('X-Request-ID', requestId)

    return new Response(method === 'HEAD' ? null : upstreamResponse.body, {
      status: upstreamResponse.status,
      statusText: upstreamResponse.statusText,
      headers: responseHeaders,
    })
  } catch (error) {
    const isTimeout = isAbortOrTimeoutError(error)
    return proxyErrorResponse(
      isTimeout ? 504 : 502,
      isTimeout ? 'upstream_timeout' : 'upstream_unreachable',
      isTimeout ? 'Upstream Go API timed out.' : 'Failed to reach upstream Go API.',
      requestId,
    )
  } finally {
    clearTimeout(timer)
  }
}

const SAFE_DIRECTOR_ROOM_ID_RE = /^[A-Za-z0-9._-]{1,128}$/
const MAX_DIRECTOR_PROXY_BODY_BYTES = 64 * 1024
const DIRECTOR_COMMAND_ALLOWED_KEYS: ReadonlySet<string> = new Set([
  'type',
  'scriptId',
  'scriptTitle',
  'text',
  'readCharCount',
  'requestedReadCharCount',
  'isPlaying',
  'isListening',
  'speed',
  'delta',
  'label',
  'authorLabel',
  'isSafeBoundary',
  'force',
  'requestId',
])

/**
 * Proxies legacy `/api/v1/director/:roomId` routes to the canonical Go Director
 * Hub endpoints (`/v1/director/rooms`, `/state`, `/pair`, `/command`, `/session`)
 * while preserving explicit `Authorization: Bearer <roomToken>` credentials without
 * overwriting them with Better Auth user JWTs.
 */
export async function proxyDirectorRoomRequest(
  request: Request,
  roomId: string,
  options?: ApiProxyOptions,
): Promise<Response> {
  const requestId = resolveRequestId(request.headers.get('x-request-id'))

  // `POST /api/v1/director/rooms` is matched by `/api/v1/director/$roomId` with roomId === 'rooms'.
  // Forward directly to Go `POST /v1/director/rooms` (authenticated host creation).
  if (roomId === 'rooms') {
    return proxyGoApiRequest(request, options)
  }

  if (!SAFE_DIRECTOR_ROOM_ID_RE.test(roomId) || roomId.includes('..')) {
    return proxyErrorResponse(400, 'INVALID_ROOM_ID', 'Invalid director room ID.', requestId)
  }

  let incomingUrl: URL
  try {
    incomingUrl = new URL(request.url)
  } catch {
    return proxyErrorResponse(400, 'invalid_request_url', 'Request URL is malformed.', requestId)
  }

  const method = request.method.toUpperCase()
  const roomBasePath = `/api/v1/director/rooms/${encodeURIComponent(roomId)}`
  // Room-scoped Director endpoints authenticate via room Bearer token or PIN,
  // never via an automatically injected Better Auth user JWT.
  const roomScopedOptions: ApiProxyOptions = {
    ...options,
    resolveSessionJwt: () => null,
  }

  if (method === 'GET') {
    const rewritten = new Request(
      `${incomingUrl.origin}${roomBasePath}/state${incomingUrl.search}`,
      {
        method: 'GET',
        headers: new Headers(request.headers),
      },
    )
    return proxyGoApiRequest(rewritten, roomScopedOptions)
  }

  if (method === 'DELETE') {
    const rewritten = new Request(
      `${incomingUrl.origin}${roomBasePath}/session${incomingUrl.search}`,
      {
        method: 'DELETE',
        headers: new Headers(request.headers),
      },
    )
    return proxyGoApiRequest(rewritten, roomScopedOptions)
  }

  if (method === 'POST') {
    const bodyResult = await readBoundedRequestBody(request, MAX_DIRECTOR_PROXY_BODY_BYTES)
    if (bodyResult.exceeded) {
      return proxyErrorResponse(
        413,
        'PAYLOAD_TOO_LARGE',
        'Director command payload exceeds 64 KiB cap.',
        requestId,
      )
    }

    const headers = new Headers(request.headers)
    headers.delete('content-length')

    let targetSuffix = '/command'
    let outboundBody: string | Uint8Array<ArrayBuffer> | undefined = bodyResult.body

    if (bodyResult.body && bodyResult.body.byteLength > 0) {
      const rawText = new TextDecoder().decode(bodyResult.body)
      try {
        const parsed: unknown = JSON.parse(rawText)
        if (typeof parsed === 'object' && parsed !== null && !Array.isArray(parsed)) {
          const rec = parsed as Record<string, unknown>
          if (rec.action === 'pair' || rec.type === 'auth') {
            targetSuffix = '/pair'
            const pairPayload: { pin: string; label?: string } = {
              pin: typeof rec.pin === 'string' ? rec.pin : String(rec.pin ?? ''),
            }
            if (typeof rec.label === 'string' && rec.label.trim()) {
              pairPayload.label = rec.label.trim()
            }
            outboundBody = JSON.stringify(pairPayload)
            headers.set('Content-Type', 'application/json')
          } else {
            const cmdPayload: Record<string, unknown> = {}
            for (const [key, value] of Object.entries(rec)) {
              if (DIRECTOR_COMMAND_ALLOWED_KEYS.has(key) && value !== undefined) {
                cmdPayload[key] = value
              }
            }
            if (cmdPayload.requestId === undefined && typeof rec.requestID === 'string') {
              cmdPayload.requestId = rec.requestID
            }
            if (
              cmdPayload.type === 'stageTextUpdate' &&
              cmdPayload.authorLabel === undefined &&
              typeof rec.label === 'string' &&
              rec.label.trim()
            ) {
              cmdPayload.authorLabel = rec.label.trim()
            }
            outboundBody = JSON.stringify(cmdPayload)
            headers.set('Content-Type', 'application/json')
          }
        }
      } catch {
        // Forward raw bytes to `/command` so Go returns a canonical 400 invalid_json response.
      }
    }

    const rewritten = new Request(
      `${incomingUrl.origin}${roomBasePath}${targetSuffix}${incomingUrl.search}`,
      {
        method: 'POST',
        headers,
        body: outboundBody,
      },
    )
    return proxyGoApiRequest(rewritten, roomScopedOptions)
  }

  return proxyErrorResponse(405, 'METHOD_NOT_ALLOWED', 'Method not allowed.', requestId)
}
