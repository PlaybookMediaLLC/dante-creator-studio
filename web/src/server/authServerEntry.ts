/**
 * Standalone Node HTTP entrypoint running the full 18-plugin Better Auth Enterprise
 * service (`web/src/server/auth.ts`) alongside the Go `dante-api` microservice.
 *
 * Deploy as `dante-auth` container (Cloud Run / Fly.io / Kubernetes) behind
 * Cloudflare edge proxy (`DANTE_AUTH_ORIGIN=https://auth.usedante.app`).
 */

import { createHash, timingSafeEqual } from 'node:crypto'
import { createServer, type IncomingMessage, type ServerResponse } from 'node:http'
import { pathToFileURL } from 'node:url'
import { SCIM_MANAGED_CREATION_REQUEST_ID_CONFLICT } from '@better-auth/scim'
import { getMigrations } from 'better-auth/db/migration'
import { toNodeHandler } from 'better-auth/node'
import { Pool } from 'pg'
import { createDanteAuth, type DanteAuth, type DanteAuthOptions, getDanteAuth } from './auth'
import { createResendEmailTransport } from './authEmail'

export const INTERNAL_SERVICE_SECRET_HEADER = 'X-Internal-Service-Secret'
export const INTERNAL_API_KEY_VERIFY_PATH = '/internal/api-key/verify'
export const SCIM_GENERATE_TOKEN_PATH = '/api/auth/scim/generate-token'
export const API_KEY_CREATE_ORG_SCOPED_PATH = '/api/auth/api-key/create-org-scoped'
export const ALLOWED_ORG_API_KEY_SCOPES = [
  'scripts:read',
  'scripts:write',
  'director:control',
  'handoff:export',
] as const
const ALLOWED_ORG_API_KEY_SCOPE_SET: ReadonlySet<string> = new Set(ALLOWED_ORG_API_KEY_SCOPES)
const MAX_INTERNAL_VERIFY_BODY_BYTES = 16 * 1024
const SCIM_CREDENTIAL_TTL_MS = 365 * 24 * 60 * 60 * 1000
const SCIM_MAX_ACTIVE_CREDENTIALS = 5
const READINESS_PROBE_TIMEOUT_MS = 2_000
const ORIGIN_CTRL_OR_SPACE_RE = /[\u0000-\u0020\u007f]/
const CUSTOM_ENDPOINT_RATE_LIMIT_WINDOW_MS = 60_000
const CUSTOM_ENDPOINT_RATE_LIMIT_MAX_REQUESTS = 20
const CUSTOM_ENDPOINT_RATE_LIMIT_MAX_KEYS = 10_000
const DEFAULT_SCIM_SCOPES = [
  'scim.users.read',
  'scim.users.write',
  'scim.groups.read',
  'scim.groups.write',
] as const

const DANTE_ROLE_RANK: Readonly<Record<string, number>> = {
  editor: 1,
  creator: 2,
  admin: 3,
  owner: 4,
}

function clampOrgApiKeyRole(bindingRole: string, liveMemberRole: unknown): string {
  const normalizedBinding = bindingRole.trim().toLowerCase()
  const normalizedMember =
    typeof liveMemberRole === 'string' ? liveMemberRole.trim().toLowerCase() : ''
  const bindingRank = DANTE_ROLE_RANK[normalizedBinding]
  const memberRank = DANTE_ROLE_RANK[normalizedMember]
  if (bindingRank === undefined || memberRank === undefined) {
    return 'editor'
  }
  return memberRank < bindingRank ? normalizedMember : normalizedBinding
}

const customEndpointRateBuckets = new Map<string, { count: number; resetAtMs: number }>()

export function resetCustomEndpointRateLimiter(): void {
  customEndpointRateBuckets.clear()
}

function resolveClientIpForRateLimit(req: Request): string {
  const cfIp = req.headers.get('cf-connecting-ip')?.trim() ?? ''
  if (cfIp && !ORIGIN_CTRL_OR_SPACE_RE.test(cfIp)) {
    return cfIp
  }
  const isProd = typeof process !== 'undefined' && process.env?.NODE_ENV === 'production'
  if (!isProd) {
    const realIp = req.headers.get('x-real-ip')?.trim() ?? ''
    if (realIp && !ORIGIN_CTRL_OR_SPACE_RE.test(realIp)) {
      return realIp
    }
  }
  return 'unknown'
}

function checkCustomEndpointRateLimit(
  endpointKey: string,
  req: Request,
  actorUserId: string,
  auth: DanteAuth,
  nowMs = Date.now(),
): { allowed: true } | { allowed: false; retryAfterSec: number } {
  if (auth.options.rateLimit?.enabled === false) {
    return { allowed: true }
  }
  if (customEndpointRateBuckets.size > CUSTOM_ENDPOINT_RATE_LIMIT_MAX_KEYS) {
    for (const [key, entry] of customEndpointRateBuckets.entries()) {
      if (nowMs >= entry.resetAtMs) {
        customEndpointRateBuckets.delete(key)
      }
    }
  }
  const clientIp = resolveClientIpForRateLimit(req)
  const keys = [`${endpointKey}:ip:${clientIp}`, `${endpointKey}:user:${actorUserId}`]
  let maxRetryAfterSec = 0
  for (const key of keys) {
    const existing = customEndpointRateBuckets.get(key)
    if (existing && nowMs < existing.resetAtMs && existing.count >= CUSTOM_ENDPOINT_RATE_LIMIT_MAX_REQUESTS) {
      maxRetryAfterSec = Math.max(
        maxRetryAfterSec,
        Math.max(1, Math.ceil((existing.resetAtMs - nowMs) / 1000)),
      )
    }
  }
  if (maxRetryAfterSec > 0) {
    return { allowed: false, retryAfterSec: maxRetryAfterSec }
  }
  for (const key of keys) {
    const existing = customEndpointRateBuckets.get(key)
    if (!existing || nowMs >= existing.resetAtMs) {
      customEndpointRateBuckets.set(key, {
        count: 1,
        resetAtMs: nowMs + CUSTOM_ENDPOINT_RATE_LIMIT_WINDOW_MS,
      })
    } else {
      existing.count += 1
    }
  }
  return { allowed: true }
}

interface OrgScopedApiKeyBinding {
  orgId: string
  role: string
  scopes: string[]
}

function scopesToBetterAuthPermissions(scopes: readonly string[]): Record<string, string[]> {
  const permissions: Record<string, string[]> = {}
  for (const scope of scopes) {
    const colonIdx = scope.indexOf(':')
    if (colonIdx <= 0 || colonIdx === scope.length - 1) continue
    const resource = scope.slice(0, colonIdx)
    const action = scope.slice(colonIdx + 1)
    const existing = permissions[resource] ?? []
    if (!existing.includes(action)) {
      existing.push(action)
    }
    permissions[resource] = existing
  }
  return permissions
}

function flattenPermissionsToScopes(
  permissions: Record<string, string[]> | null | undefined,
): string[] {
  if (!permissions) return []
  const scopes: string[] = []
  for (const [resource, actions] of Object.entries(permissions)) {
    const cleanResource = resource.trim()
    if (!cleanResource || !Array.isArray(actions)) continue
    for (const action of actions) {
      if (typeof action !== 'string') continue
      const cleanAction = action.trim()
      if (!cleanAction) continue
      const combined = `${cleanResource}:${cleanAction}`
      if (!scopes.includes(combined)) {
        scopes.push(combined)
      }
    }
  }
  return scopes
}

function readPersistedOrgScopedBinding(keyRecord: Record<string, unknown>): OrgScopedApiKeyBinding | null {
  const rawMeta = keyRecord.metadata
  let metaObj: Record<string, unknown> | null = null
  if (rawMeta && typeof rawMeta === 'object' && !Array.isArray(rawMeta)) {
    metaObj = rawMeta as Record<string, unknown>
  } else if (typeof rawMeta === 'string' && rawMeta.trim().startsWith('{')) {
    try {
      const parsed: unknown = JSON.parse(rawMeta)
      if (parsed && typeof parsed === 'object' && !Array.isArray(parsed)) {
        metaObj = parsed as Record<string, unknown>
      }
    } catch {
      metaObj = null
    }
  }
  const bindingRaw = metaObj?._danteOrgScoped
  if (!bindingRaw || typeof bindingRaw !== 'object' || Array.isArray(bindingRaw)) {
    return null
  }
  const rec = bindingRaw as Record<string, unknown>
  const orgId = typeof rec.orgId === 'string' ? rec.orgId.trim() : ''
  if (!orgId) return null
  const scopesRaw = Array.isArray(rec.scopes) ? rec.scopes : []
  const scopes = scopesRaw
    .filter((s): s is string => typeof s === 'string' && ALLOWED_ORG_API_KEY_SCOPE_SET.has(s))
  const rawRole = typeof rec.role === 'string' ? rec.role.trim().toLowerCase() : 'creator'
  const role = DANTE_ROLE_RANK[rawRole] !== undefined ? rawRole : 'editor'
  return {
    orgId,
    role,
    scopes,
  }
}

export interface AdvisoryLockClient {
  query: (sql: string, params?: unknown[]) => Promise<unknown>
  release: (destroy?: Error | boolean) => void
}

export interface AdvisoryLockPool {
  connect: () => Promise<AdvisoryLockClient>
}

function asAdvisoryLockPool(candidate: unknown): AdvisoryLockPool | null {
  if (
    candidate &&
    (typeof candidate === 'object' || typeof candidate === 'function') &&
    typeof (candidate as Record<string, unknown>).connect === 'function'
  ) {
    return candidate as AdvisoryLockPool
  }
  return null
}

const scimOrgMutationQueues = new Map<string, Promise<unknown>>()

export function serializeScimOrgMutation<T>(
  organizationId: string,
  work: () => Promise<T>,
  pool?: AdvisoryLockPool | null,
): Promise<T> {
  const runWithAdvisoryLock = async (): Promise<T> => {
    if (!pool) {
      return await work()
    }
    const client = await pool.connect()
    let lockAcquired = false
    let destroyClient = false
    try {
      await client.query("SELECT pg_advisory_lock(hashtext('dante:scim:' || $1))", [organizationId])
      lockAcquired = true
      return await work()
    } catch (err) {
      if (!lockAcquired) {
        destroyClient = true
      }
      throw err
    } finally {
      if (lockAcquired) {
        try {
          await client.query("SELECT pg_advisory_unlock(hashtext('dante:scim:' || $1))", [
            organizationId,
          ])
        } catch {
          // Force-destroy the client if unlock fails so Postgres closes the session
          // and automatically releases the session-level advisory lock.
          destroyClient = true
        }
      }
      client.release(destroyClient)
    }
  }

  const previous = scimOrgMutationQueues.get(organizationId) ?? Promise.resolve()
  const current = previous.then(runWithAdvisoryLock, runWithAdvisoryLock)
  const tracked = current.finally(() => {
    if (scimOrgMutationQueues.get(organizationId) === tracked) {
      scimOrgMutationQueues.delete(organizationId)
    }
  })
  scimOrgMutationQueues.set(organizationId, tracked)
  return current
}

function parseOriginHeader(raw: string | null): string | null {
  const trimmed = raw?.trim() ?? ''
  if (!trimmed || trimmed.toLowerCase() === 'null' || ORIGIN_CTRL_OR_SPACE_RE.test(trimmed)) {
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

function buildAllowedScimOrigins(auth: DanteAuth, req: Request): Set<string> {
  const allowed = new Set<string>()
  const addCandidate = (candidate: unknown) => {
    if (typeof candidate !== 'string') return
    const normalized = parseOriginHeader(candidate)
    if (normalized && normalized !== 'https://appleid.apple.com') {
      allowed.add(normalized)
    }
  }

  const configuredTrusted = auth.options.trustedOrigins
  if (Array.isArray(configuredTrusted)) {
    for (const entry of configuredTrusted) {
      addCandidate(entry)
    }
  }
  if (typeof auth.options.baseURL === 'string') {
    addCandidate(auth.options.baseURL)
  }

  const isProd = typeof process !== 'undefined' && process.env?.NODE_ENV === 'production'
  if (!isProd) {
    const hostHeader = req.headers.get('host')?.trim() ?? ''
    if (hostHeader && !ORIGIN_CTRL_OR_SPACE_RE.test(hostHeader) && !hostHeader.includes('/')) {
      addCandidate(`http://${hostHeader}`)
      addCandidate(`https://${hostHeader}`)
    }
  }

  return allowed
}

function buildDeterministicScimCreationRequestId(organizationId: string): string {
  const raw = `dante-scim-org-${organizationId}`.slice(0, 255)
  return raw.length >= 16 ? raw : raw.padEnd(16, '0')
}

function isScimCreationConflictError(error: unknown): boolean {
  if (!error || typeof error !== 'object') return false
  const rec = error as Record<string, unknown>
  const body =
    rec.body && typeof rec.body === 'object' ? (rec.body as Record<string, unknown>) : null
  const code =
    typeof body?.code === 'string'
      ? body.code
      : typeof rec.code === 'string'
        ? rec.code
        : ''
  if (code === SCIM_MANAGED_CREATION_REQUEST_ID_CONFLICT) {
    return true
  }
  const message =
    typeof rec.message === 'string'
      ? rec.message
      : typeof body?.message === 'string'
        ? body.message
        : ''
  return message.includes(SCIM_MANAGED_CREATION_REQUEST_ID_CONFLICT)
}

function isTolerableScimRevokeError(error: unknown): boolean {
  if (!error || typeof error !== 'object') return false
  const rec = error as Record<string, unknown>
  const statusCode = typeof rec.statusCode === 'number' ? rec.statusCode : undefined
  if (statusCode === 404 || statusCode === 409) {
    return true
  }
  const status = typeof rec.status === 'string' ? rec.status.toUpperCase() : ''
  if (status === 'NOT_FOUND' || status === 'CONFLICT') {
    return true
  }
  const body =
    rec.body && typeof rec.body === 'object' ? (rec.body as Record<string, unknown>) : null
  const code = (
    typeof body?.code === 'string'
      ? body.code
      : typeof rec.code === 'string'
        ? rec.code
        : ''
  ).toUpperCase()
  if (
    code === 'NOT_FOUND' ||
    code === 'ALREADY_REVOKED' ||
    code === 'CREDENTIAL_NOT_FOUND' ||
    code === 'CONFLICT'
  ) {
    return true
  }
  const message =
    typeof rec.message === 'string'
      ? rec.message
      : typeof body?.message === 'string'
        ? body.message
        : ''
  return /not found|already revoked|is not active/i.test(message)
}

interface QueryableDatabase {
  query: (sql: string) => Promise<unknown>
}

function asQueryableDatabase(candidate: unknown): QueryableDatabase | null {
  if (
    candidate &&
    (typeof candidate === 'object' || typeof candidate === 'function') &&
    typeof (candidate as Record<string, unknown>).query === 'function'
  ) {
    return candidate as QueryableDatabase
  }
  return null
}

async function checkDatabaseReadiness(
  db: QueryableDatabase | null,
  timeoutMs = READINESS_PROBE_TIMEOUT_MS,
): Promise<boolean> {
  if (!db) return true
  let timer: ReturnType<typeof setTimeout> | undefined
  try {
    await Promise.race([
      db.query('SELECT 1'),
      new Promise<never>((_resolve, reject) => {
        timer = setTimeout(() => reject(new Error('Database readiness probe timed out.')), timeoutMs)
      }),
    ])
    return true
  } catch {
    return false
  } finally {
    if (timer) clearTimeout(timer)
  }
}

export interface ScimGenerateTokenResponse {
  scimToken?: string
  connectionId?: string
  providerId?: string
  organizationId?: string
  error?: string
}

export interface OrgScopedApiKeyCreateResponse {
  id?: string
  name?: string
  key?: string
  prefix?: string
  organizationId?: string
  role?: string
  scopes?: string[]
  permissions?: Record<string, string[]>
  createdAt?: string | null
  expiresAt?: string | null
  error?: string
}

export interface InternalApiKeyVerifyResponse {
  valid: boolean
  key: {
    id: string
    referenceId: string
    userId: string
    orgId?: string
    role?: string
    scopes: string[]
    createdAt: string | null
    expiresAt: string | null
    enabled: boolean
    permissions: Record<string, string[]> | null
  } | null
  user: {
    id: string
    email: string
    emailVerified: boolean
    banned: boolean
  } | null
  error?: string
}

function constantTimeSecretEquals(provided: string, expected: string): boolean {
  const providedDigest = createHash('sha256').update(provided, 'utf8').digest()
  const expectedDigest = createHash('sha256').update(expected, 'utf8').digest()
  return timingSafeEqual(providedDigest, expectedDigest)
}

function toIsoStringOrNull(value: unknown): string | null {
  if (value instanceof Date) {
    return Number.isNaN(value.getTime()) ? null : value.toISOString()
  }
  if (typeof value === 'string' && value.trim().length > 0) {
    return value.trim()
  }
  return null
}

function internalJsonResponse(
  status: number,
  payload: InternalApiKeyVerifyResponse,
  extraHeaders?: Record<string, string>,
): Response {
  return new Response(JSON.stringify(payload), {
    status,
    headers: {
      'Content-Type': 'application/json; charset=utf-8',
      'Cache-Control': 'no-store',
      'X-Content-Type-Options': 'nosniff',
      ...extraHeaders,
    },
  })
}

async function readBoundedTextBody(req: Request, maxBytes: number): Promise<string | null> {
  const declared = Number(req.headers.get('content-length') ?? '')
  if (Number.isFinite(declared) && declared > maxBytes) {
    await req.body?.cancel().catch(() => {})
    return null
  }
  if (!req.body) {
    return ''
  }
  const reader = req.body.getReader()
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
        return null
      }
      chunks.push(value)
    }
  } finally {
    reader.releaseLock()
  }
  const combined = new Uint8Array(total)
  let offset = 0
  for (const chunk of chunks) {
    combined.set(chunk, offset)
    offset += chunk.byteLength
  }
  return new TextDecoder('utf-8').decode(combined)
}

/**
 * Authenticated internal endpoint handler for `POST /internal/api-key/verify`.
 *
 * Protected by constant-time `X-Internal-Service-Secret` checked against
 * `serviceSecret` (or `process.env.DANTE_AUTH_SERVICE_SECRET`), failing closed
 * with `503` when unset and `401` on mismatch. Calls `auth.api.verifyApiKey`,
 * enforces `!user?.banned`, and returns authoritative key + user identity fields
 * without client-writable metadata.
 */
export async function handleInternalApiKeyVerify(
  req: Request,
  auth: DanteAuth,
  serviceSecret?: string,
): Promise<Response> {
  if (req.method.toUpperCase() !== 'POST') {
    return internalJsonResponse(
      405,
      { valid: false, key: null, user: null, error: 'METHOD_NOT_ALLOWED' },
      { Allow: 'POST' },
    )
  }

  const expectedSecret = (
    serviceSecret !== undefined ? serviceSecret : (process.env.DANTE_AUTH_SERVICE_SECRET ?? '')
  ).trim()
  if (!expectedSecret) {
    return internalJsonResponse(503, {
      valid: false,
      key: null,
      user: null,
      error: 'INTERNAL_SERVICE_SECRET_UNCONFIGURED',
    })
  }

  const providedSecret = req.headers.get(INTERNAL_SERVICE_SECRET_HEADER)?.trim() ?? ''
  if (!providedSecret || !constantTimeSecretEquals(providedSecret, expectedSecret)) {
    return internalJsonResponse(401, {
      valid: false,
      key: null,
      user: null,
      error: 'UNAUTHORIZED',
    })
  }

  const rawBody = await readBoundedTextBody(req, MAX_INTERNAL_VERIFY_BODY_BYTES)
  if (rawBody === null) {
    return internalJsonResponse(413, {
      valid: false,
      key: null,
      user: null,
      error: 'PAYLOAD_TOO_LARGE',
    })
  }

  let parsedBody: unknown
  try {
    parsedBody = rawBody.length > 0 ? JSON.parse(rawBody) : null
  } catch {
    return internalJsonResponse(400, {
      valid: false,
      key: null,
      user: null,
      error: 'INVALID_JSON',
    })
  }

  const rawKey =
    parsedBody &&
    typeof parsedBody === 'object' &&
    typeof (parsedBody as Record<string, unknown>).key === 'string'
      ? ((parsedBody as Record<string, unknown>).key as string).trim()
      : ''
  if (!rawKey) {
    return internalJsonResponse(400, {
      valid: false,
      key: null,
      user: null,
      error: 'MISSING_API_KEY',
    })
  }

  let verification: Awaited<ReturnType<DanteAuth['api']['verifyApiKey']>>
  try {
    verification = await auth.api.verifyApiKey({ body: { key: rawKey } })
  } catch {
    return internalJsonResponse(200, {
      valid: false,
      key: null,
      user: null,
      error: 'INVALID_API_KEY',
    })
  }

  if (!verification?.valid || !verification.key) {
    return internalJsonResponse(200, {
      valid: false,
      key: null,
      user: null,
      error: verification?.error?.code ?? 'INVALID_API_KEY',
    })
  }

  const keyRecord = verification.key as Record<string, unknown>
  if (keyRecord.enabled === false) {
    return internalJsonResponse(200, {
      valid: false,
      key: null,
      user: null,
      error: 'KEY_DISABLED',
    })
  }

  const referenceId =
    typeof keyRecord.referenceId === 'string' ? keyRecord.referenceId.trim() : ''
  const rawUserId = typeof keyRecord.userId === 'string' ? keyRecord.userId.trim() : ''
  const ownerId = rawUserId || referenceId
  if (!ownerId) {
    return internalJsonResponse(200, {
      valid: false,
      key: null,
      user: null,
      error: 'INVALID_API_KEY',
    })
  }

  const authCtx = await auth.$context
  const user = await authCtx.internalAdapter.findUserById(ownerId)
  if (!user) {
    return internalJsonResponse(200, {
      valid: false,
      key: null,
      user: null,
      error: 'USER_NOT_FOUND',
    })
  }

  const userRecord = user as Record<string, unknown>
  if (userRecord.banned) {
    return internalJsonResponse(200, {
      valid: false,
      key: null,
      user: null,
      error: 'USER_BANNED',
    })
  }

  const rawPermissions = keyRecord.permissions
  const permissions =
    rawPermissions && typeof rawPermissions === 'object' && !Array.isArray(rawPermissions)
      ? (rawPermissions as Record<string, string[]>)
      : null
  const keyId = typeof keyRecord.id === 'string' ? keyRecord.id : ''
  const canonicalScopes = flattenPermissionsToScopes(permissions)
  const binding = readPersistedOrgScopedBinding(keyRecord)

  let effectiveOrgRole: string | undefined
  if (binding) {
    let activeMembership: { role?: unknown } | null = null
    try {
      activeMembership = await authCtx.adapter.findOne<{ role?: unknown }>({
        model: 'member',
        where: [
          { field: 'organizationId', value: binding.orgId },
          { field: 'userId', value: user.id },
        ],
      })
    } catch {
      activeMembership = null
    }
    if (!activeMembership) {
      return internalJsonResponse(200, {
        valid: false,
        key: null,
        user: null,
        error: 'ORG_MEMBERSHIP_REVOKED',
      })
    }
    effectiveOrgRole = clampOrgApiKeyRole(binding.role, activeMembership.role)
  }

  const effectiveScopes =
    canonicalScopes.length > 0 ? canonicalScopes : (binding?.scopes ?? [])

  return internalJsonResponse(200, {
    valid: true,
    key: {
      id: keyId,
      referenceId: referenceId || user.id,
      userId: user.id,
      ...(binding ? { orgId: binding.orgId, role: effectiveOrgRole ?? 'editor' } : {}),
      scopes: effectiveScopes,
      createdAt: toIsoStringOrNull(keyRecord.createdAt),
      expiresAt: toIsoStringOrNull(keyRecord.expiresAt),
      enabled: keyRecord.enabled !== false,
      permissions,
    },
    user: {
      id: user.id,
      email: user.email,
      emailVerified: Boolean(user.emailVerified),
      banned: false,
    },
  })
}

function orgScopedApiKeyJsonResponse(
  status: number,
  payload: OrgScopedApiKeyCreateResponse,
  extraHeaders?: Record<string, string>,
): Response {
  return new Response(JSON.stringify(payload), {
    status,
    headers: {
      'Content-Type': 'application/json; charset=utf-8',
      'Cache-Control': 'no-store',
      'X-Content-Type-Options': 'nosniff',
      ...extraHeaders,
    },
  })
}

/**
 * Authenticated organization-admin endpoint handler for
 * `POST /api/auth/api-key/create-org-scoped`.
 *
 * Enforces strict CSRF checks (`Sec-Fetch-Site`, trusted `Origin`, JSON
 * `Content-Type`), an active non-banned Better Auth session (`401`/`403`),
 * `owner` or `admin` membership in `organizationId` (`403`), and strict scope
 * allowlist validation (`400`), then mints a server-scoped API key with
 * authoritative org binding recorded server-side.
 */
export async function handleCreateOrgScopedApiKey(
  req: Request,
  auth: DanteAuth,
): Promise<Response> {
  if (req.method.toUpperCase() !== 'POST') {
    return orgScopedApiKeyJsonResponse(405, { error: 'METHOD_NOT_ALLOWED' }, { Allow: 'POST' })
  }

  const secFetchSite = req.headers.get('sec-fetch-site')?.trim().toLowerCase()
  if (secFetchSite === 'cross-site') {
    return orgScopedApiKeyJsonResponse(403, { error: 'CSRF_REJECTED' })
  }

  const normalizedOrigin = parseOriginHeader(req.headers.get('origin'))
  const allowedOrigins = buildAllowedScimOrigins(auth, req)
  if (!normalizedOrigin || !allowedOrigins.has(normalizedOrigin)) {
    return orgScopedApiKeyJsonResponse(403, { error: 'CSRF_REJECTED' })
  }

  const contentType = req.headers.get('content-type')?.trim().toLowerCase() ?? ''
  if (!contentType.startsWith('application/json')) {
    return orgScopedApiKeyJsonResponse(415, { error: 'UNSUPPORTED_MEDIA_TYPE' })
  }

  let sessionResult: Awaited<ReturnType<DanteAuth['api']['getSession']>> | null = null
  try {
    sessionResult = await auth.api.getSession({ headers: req.headers })
  } catch {
    sessionResult = null
  }
  const actorUserId = sessionResult?.user?.id?.trim() ?? ''
  if (!actorUserId) {
    return orgScopedApiKeyJsonResponse(401, { error: 'UNAUTHORIZED' })
  }

  const sessionUserRecord = sessionResult?.user as Record<string, unknown> | undefined
  if (sessionUserRecord?.banned === true) {
    return orgScopedApiKeyJsonResponse(403, { error: 'USER_BANNED' })
  }

  const apiKeyRateCheck = checkCustomEndpointRateLimit(
    'api-key:create-org-scoped',
    req,
    actorUserId,
    auth,
  )
  if (!apiKeyRateCheck.allowed) {
    return orgScopedApiKeyJsonResponse(
      429,
      { error: 'RATE_LIMITED' },
      { 'Retry-After': String(apiKeyRateCheck.retryAfterSec) },
    )
  }

  const rawBody = await readBoundedTextBody(req, MAX_INTERNAL_VERIFY_BODY_BYTES)
  if (rawBody === null) {
    return orgScopedApiKeyJsonResponse(413, { error: 'PAYLOAD_TOO_LARGE' })
  }

  let parsedBody: unknown
  try {
    parsedBody = rawBody.length > 0 ? JSON.parse(rawBody) : null
  } catch {
    return orgScopedApiKeyJsonResponse(400, { error: 'INVALID_JSON' })
  }

  const bodyRecord =
    parsedBody && typeof parsedBody === 'object' && !Array.isArray(parsedBody)
      ? (parsedBody as Record<string, unknown>)
      : null

  const name = typeof bodyRecord?.name === 'string' ? bodyRecord.name.trim() : ''
  if (!name || name.length > 128) {
    return orgScopedApiKeyJsonResponse(400, { error: 'INVALID_NAME' })
  }

  const organizationId =
    typeof bodyRecord?.organizationId === 'string' ? bodyRecord.organizationId.trim() : ''
  if (!organizationId) {
    return orgScopedApiKeyJsonResponse(400, { error: 'MISSING_ORGANIZATION_ID' })
  }

  const rawScopes = bodyRecord?.scopes
  if (!Array.isArray(rawScopes) || rawScopes.length === 0) {
    return orgScopedApiKeyJsonResponse(400, { error: 'INVALID_SCOPES' })
  }

  const validatedScopes: string[] = []
  for (const rawScope of rawScopes) {
    if (typeof rawScope !== 'string') {
      return orgScopedApiKeyJsonResponse(400, { error: 'INVALID_SCOPES' })
    }
    const cleanScope = rawScope.trim()
    if (!ALLOWED_ORG_API_KEY_SCOPE_SET.has(cleanScope)) {
      return orgScopedApiKeyJsonResponse(400, { error: 'INVALID_SCOPES' })
    }
    if (!validatedScopes.includes(cleanScope)) {
      validatedScopes.push(cleanScope)
    }
  }
  if (validatedScopes.length === 0) {
    return orgScopedApiKeyJsonResponse(400, { error: 'INVALID_SCOPES' })
  }

  const authCtx = await auth.$context
  let membership: { role?: unknown } | null = null
  try {
    membership = await authCtx.adapter.findOne<{ role?: unknown }>({
      model: 'member',
      where: [
        { field: 'organizationId', value: organizationId },
        { field: 'userId', value: actorUserId },
      ],
    })
  } catch {
    membership = null
  }
  const memberRole = typeof membership?.role === 'string' ? membership.role.trim() : ''
  if (memberRole !== 'owner' && memberRole !== 'admin') {
    return orgScopedApiKeyJsonResponse(403, { error: 'FORBIDDEN' })
  }

  const permissions = scopesToBetterAuthPermissions(validatedScopes)

  try {
    const created = await auth.api.createApiKey({
      body: {
        name,
        userId: actorUserId,
        permissions,
      },
    })
    const createdRec = created as Record<string, unknown>
    const keyId = typeof createdRec.id === 'string' ? createdRec.id : ''
    const rawKey = typeof createdRec.key === 'string' ? createdRec.key : ''
    if (!keyId || !rawKey) {
      return orgScopedApiKeyJsonResponse(500, { error: 'API_KEY_CREATION_FAILED' })
    }

    const binding: OrgScopedApiKeyBinding = {
      orgId: organizationId,
      role: 'creator',
      scopes: validatedScopes,
    }

    try {
      await authCtx.adapter.update({
        model: 'apikey',
        where: [{ field: 'id', value: keyId }],
        update: {
          metadata: {
            _danteOrgScoped: binding,
          },
        },
      })
    } catch (metadataErr) {
      // Best-effort rollback so persisting metadata failures never leave an
      // unscoped orphan API key in the database.
      try {
        await authCtx.adapter.delete({
          model: 'apikey',
          where: [{ field: 'id', value: keyId }],
        })
      } catch {
        // Best-effort cleanup; outer catch returns 500.
      }
      throw metadataErr
    }

    return orgScopedApiKeyJsonResponse(200, {
      id: keyId,
      name: typeof createdRec.name === 'string' ? createdRec.name : name,
      key: rawKey,
      prefix: typeof createdRec.prefix === 'string' ? createdRec.prefix : 'dante_',
      organizationId,
      role: binding.role,
      scopes: validatedScopes,
      permissions,
      createdAt: toIsoStringOrNull(createdRec.createdAt),
      expiresAt: toIsoStringOrNull(createdRec.expiresAt),
    })
  } catch {
    return orgScopedApiKeyJsonResponse(500, { error: 'API_KEY_CREATION_FAILED' })
  }
}

function scimJsonResponse(
  status: number,
  payload: ScimGenerateTokenResponse,
  extraHeaders?: Record<string, string>,
): Response {
  return new Response(JSON.stringify(payload), {
    status,
    headers: {
      'Content-Type': 'application/json; charset=utf-8',
      'Cache-Control': 'no-store',
      'X-Content-Type-Options': 'nosniff',
      ...extraHeaders,
    },
  })
}

/**
 * Authenticated organization-admin endpoint handler for
 * `POST /api/auth/scim/generate-token`.
 *
 * Enforces strict CSRF checks (`Sec-Fetch-Site`, trusted `Origin`, JSON
 * `Content-Type`), an active non-banned Better Auth session (`401`/`403`),
 * requires `organizationId` within a 16 KiB JSON payload (`400`/`413`),
 * verifies `scim: ['manage']` permission in that organization (failing closed
 * `403`), serializes per-org creation/rotation with deterministic
 * `creationRequestId`, and revokes older active credentials on rotation.
 */
export async function handleScimGenerateToken(
  req: Request,
  auth: DanteAuth,
  advisoryLockPool?: AdvisoryLockPool | null,
): Promise<Response> {
  if (req.method.toUpperCase() !== 'POST') {
    return scimJsonResponse(405, { error: 'METHOD_NOT_ALLOWED' }, { Allow: 'POST' })
  }

  const secFetchSite = req.headers.get('sec-fetch-site')?.trim().toLowerCase()
  if (secFetchSite === 'cross-site') {
    return scimJsonResponse(403, { error: 'CSRF_REJECTED' })
  }

  const normalizedOrigin = parseOriginHeader(req.headers.get('origin'))
  const allowedOrigins = buildAllowedScimOrigins(auth, req)
  if (!normalizedOrigin || !allowedOrigins.has(normalizedOrigin)) {
    return scimJsonResponse(403, { error: 'CSRF_REJECTED' })
  }

  const contentType = req.headers.get('content-type')?.trim().toLowerCase() ?? ''
  if (!contentType.startsWith('application/json')) {
    return scimJsonResponse(415, { error: 'UNSUPPORTED_MEDIA_TYPE' })
  }

  let sessionResult: Awaited<ReturnType<DanteAuth['api']['getSession']>> | null = null
  try {
    sessionResult = await auth.api.getSession({ headers: req.headers })
  } catch {
    sessionResult = null
  }
  const actorUserId = sessionResult?.user?.id?.trim() ?? ''
  if (!actorUserId) {
    return scimJsonResponse(401, { error: 'UNAUTHORIZED' })
  }

  const sessionUserRecord = sessionResult?.user as Record<string, unknown> | undefined
  if (sessionUserRecord?.banned === true) {
    return scimJsonResponse(403, { error: 'USER_BANNED' })
  }

  const scimRateCheck = checkCustomEndpointRateLimit('scim:generate-token', req, actorUserId, auth)
  if (!scimRateCheck.allowed) {
    return scimJsonResponse(
      429,
      { error: 'RATE_LIMITED' },
      { 'Retry-After': String(scimRateCheck.retryAfterSec) },
    )
  }

  const rawBody = await readBoundedTextBody(req, MAX_INTERNAL_VERIFY_BODY_BYTES)
  if (rawBody === null) {
    return scimJsonResponse(413, { error: 'PAYLOAD_TOO_LARGE' })
  }

  let parsedBody: unknown
  try {
    parsedBody = rawBody.length > 0 ? JSON.parse(rawBody) : null
  } catch {
    return scimJsonResponse(400, { error: 'INVALID_JSON' })
  }

  const bodyRecord =
    parsedBody && typeof parsedBody === 'object' && !Array.isArray(parsedBody)
      ? (parsedBody as Record<string, unknown>)
      : null
  const organizationId =
    typeof bodyRecord?.organizationId === 'string' ? bodyRecord.organizationId.trim() : ''
  if (!organizationId) {
    return scimJsonResponse(400, { error: 'MISSING_ORGANIZATION_ID' })
  }

  const rawProviderId =
    typeof bodyRecord?.providerId === 'string' ? bodyRecord.providerId.trim() : ''
  const providerId = rawProviderId || `scim-${organizationId}`

  let allowed = false
  try {
    const permissionResult = await auth.api.hasPermission({
      headers: req.headers,
      body: {
        organizationId,
        permissions: { scim: ['manage'] },
      },
    })
    allowed = Boolean(permissionResult?.success)
  } catch {
    allowed = false
  }
  if (!allowed) {
    return scimJsonResponse(403, { error: 'FORBIDDEN' })
  }

  const effectiveLockPool = asAdvisoryLockPool(advisoryLockPool ?? auth.options.database)

  try {
    const revokePriorCredentialSafely = async (
      connectionId: string,
      credentialId: string,
    ): Promise<void> => {
      try {
        await auth.api.revokeSCIMManagedCredential({
          body: {
            connectionId,
            provisioningDomainId: organizationId,
            credentialId,
            actorId: actorUserId,
          },
        })
      } catch (err) {
        if (!isTolerableScimRevokeError(err)) {
          throw err
        }
      }
    }

    const rotateAndRevokeOlder = async (connectionId: string, expiresAt: Date) => {
      const existing = await auth.api.getSCIMManagedConnection({
        body: {
          connectionId,
          provisioningDomainId: organizationId,
        },
      })
      const priorActive = existing.credentials
        .filter((cred) => cred.status === 'active')
        .sort((a, b) => a.createdAt.getTime() - b.createdAt.getTime())

      // If all active credential slots are already occupied, free slots before rotating.
      const slotsToFreeBeforeRotate = Math.max(
        0,
        priorActive.length - (SCIM_MAX_ACTIVE_CREDENTIALS - 1),
      )
      const preRevokedIds = new Set<string>()
      for (let i = 0; i < slotsToFreeBeforeRotate; i += 1) {
        const cred = priorActive[i]
        if (!cred) continue
        await revokePriorCredentialSafely(connectionId, cred.credentialId)
        preRevokedIds.add(cred.credentialId)
      }

      const rotated = await auth.api.rotateSCIMManagedCredential({
        body: {
          connectionId,
          provisioningDomainId: organizationId,
          actorId: actorUserId,
          scopes: DEFAULT_SCIM_SCOPES,
          expiresAt,
        },
      })

      // Immediately revoke all prior active credentials so compromised tokens are invalidated
      // and consecutive rotations never exhaust maxActiveCredentials.
      for (const cred of priorActive) {
        if (
          preRevokedIds.has(cred.credentialId) ||
          cred.credentialId === rotated.credential.credentialId
        ) {
          continue
        }
        await revokePriorCredentialSafely(connectionId, cred.credentialId)
      }

      return rotated
    }

    const result = await serializeScimOrgMutation(
      organizationId,
      async () => {
        const expiresAt = new Date(Date.now() + SCIM_CREDENTIAL_TTL_MS)
        const listed = await auth.api.listSCIMManagedConnections({
          body: { provisioningDomainId: organizationId },
        })
        const activeConnection = listed.connections.find((conn) => conn.status === 'active')

        if (activeConnection) {
          return await rotateAndRevokeOlder(activeConnection.connectionId, expiresAt)
        }

        try {
          return await auth.api.createSCIMManagedConnection({
            body: {
              creationRequestId: buildDeterministicScimCreationRequestId(organizationId),
              provisioningDomainId: organizationId,
              actorId: actorUserId,
              scopes: DEFAULT_SCIM_SCOPES,
              expiresAt,
            },
          })
        } catch (createErr) {
          if (!isScimCreationConflictError(createErr)) {
            throw createErr
          }
          const retryListed = await auth.api.listSCIMManagedConnections({
            body: { provisioningDomainId: organizationId },
          })
          const createdConn = retryListed.connections.find((conn) => conn.status === 'active')
          if (!createdConn) {
            throw createErr
          }
          return await rotateAndRevokeOlder(createdConn.connectionId, expiresAt)
        }
      },
      effectiveLockPool,
    )

    return scimJsonResponse(200, {
      scimToken: result.token,
      connectionId: result.connection.connectionId,
      providerId,
      organizationId,
    })
  } catch {
    return scimJsonResponse(500, { error: 'SCIM_TOKEN_GENERATION_FAILED' })
  }
}

async function nodeRequestToWebRequest(
  req: IncomingMessage,
  pathname: string,
  maxBytes: number,
): Promise<{ request: Request } | { tooLarge: true }> {
  const method = (req.method ?? 'GET').toUpperCase()
  const headers = new Headers()
  for (const [key, value] of Object.entries(req.headers)) {
    if (Array.isArray(value)) {
      for (const item of value) {
        headers.append(key, item)
      }
    } else if (typeof value === 'string') {
      headers.set(key, value)
    }
  }

  const hasBody = method !== 'GET' && method !== 'HEAD'
  if (!hasBody) {
    return {
      request: new Request(`http://localhost${pathname}`, { method, headers }),
    }
  }

  const declared = Number(headers.get('content-length') ?? '')
  if (Number.isFinite(declared) && declared > maxBytes) {
    req.resume()
    return { tooLarge: true }
  }

  const chunks: Buffer[] = []
  let total = 0
  for await (const chunk of req) {
    const buf = typeof chunk === 'string' ? Buffer.from(chunk) : Buffer.from(chunk as Uint8Array)
    total += buf.byteLength
    if (total > maxBytes) {
      req.resume()
      return { tooLarge: true }
    }
    chunks.push(buf)
  }

  return {
    request: new Request(`http://localhost${pathname}`, {
      method,
      headers,
      body: Buffer.concat(chunks),
    }),
  }
}

async function writeWebResponseToNode(webResponse: Response, res: ServerResponse): Promise<void> {
  const headerEntries: Record<string, string> = {}
  webResponse.headers.forEach((value, key) => {
    headerEntries[key] = value
  })
  res.writeHead(webResponse.status, headerEntries)
  const text = await webResponse.text()
  res.end(text)
}

export interface BetterAuthMigrationPlan {
  toBeCreated: ReadonlyArray<{ table: string; fields: Record<string, unknown> }>
  toBeAdded: ReadonlyArray<{ table: string; fields: Record<string, unknown> }>
  toBeAddedIndexes?: ReadonlyArray<{ table: string; name: string }>
  runMigrations: () => Promise<void>
}

export interface BetterAuthMigrationSummary {
  tablesCreated: number
  columnsAdded: number
  indexesAdded: number
  lockAcquired: boolean
}

export type BetterAuthMigrationPlanner = (
  options: DanteAuth['options'],
) => Promise<BetterAuthMigrationPlan>

/**
 * Executes Better Auth 1.7.30 programmatic database migrations (`getMigrations`).
 *
 * When backed by a PostgreSQL `pool`, acquires a dedicated session-level advisory
 * lock (`pg_advisory_lock(hashtext('dante:better-auth:migrate'))`) so concurrent
 * replicas starting simultaneously serialize schema creation/alteration cleanly.
 * If unlocking fails, the client is force-destroyed so PostgreSQL terminates the
 * session and automatically releases the advisory lock.
 */
export async function runBetterAuthMigrations(
  auth: DanteAuth,
  pool?: AdvisoryLockPool | null,
  getMigrationsImpl: BetterAuthMigrationPlanner = getMigrations,
): Promise<BetterAuthMigrationSummary> {
  const effectivePool = asAdvisoryLockPool(pool ?? auth.options.database)

  const executeMigrations = async (lockAcquired: boolean): Promise<BetterAuthMigrationSummary> => {
    const plan = await getMigrationsImpl(auth.options)
    const tablesCreated = plan.toBeCreated.length
    const columnsAdded = plan.toBeAdded.reduce(
      (sum, entry) => sum + Object.keys(entry.fields).length,
      0,
    )
    const indexesAdded = plan.toBeAddedIndexes?.length ?? 0
    await plan.runMigrations()
    console.info(
      `[dante-auth] Better Auth migrations complete: ${tablesCreated} table(s) created, ${columnsAdded} column(s) added, ${indexesAdded} index(es) added.`,
    )
    return {
      tablesCreated,
      columnsAdded,
      indexesAdded,
      lockAcquired,
    }
  }

  if (!effectivePool) {
    return await executeMigrations(false)
  }

  const client = await effectivePool.connect()
  let lockAcquired = false
  let destroyClient = false
  try {
    await client.query("SELECT pg_advisory_lock(hashtext('dante:better-auth:migrate'))")
    lockAcquired = true
    return await executeMigrations(true)
  } catch (err) {
    if (!lockAcquired) {
      destroyClient = true
    }
    throw err
  } finally {
    if (lockAcquired) {
      try {
        await client.query("SELECT pg_advisory_unlock(hashtext('dante:better-auth:migrate'))")
      } catch {
        // Force-destroy the client if unlock fails so Postgres closes the session
        // and automatically releases the session-level advisory lock.
        destroyClient = true
      }
    }
    client.release(destroyClient)
  }
}

function createDanteAuthRuntime(authOptions?: DanteAuthOptions) {
  const databaseUrl = process.env.DATABASE_URL?.trim()
  const pool =
    !authOptions?.database && databaseUrl
      ? new Pool({
          connectionString: databaseUrl,
          max: 20,
          idleTimeoutMillis: 30_000,
          connectionTimeoutMillis: 5_000,
        })
      : null

  if (pool) {
    pool.on('error', (err) => {
      console.error('[dante-auth] idle pg pool error:', err.message)
    })
  }

  const readinessPool = pool ?? asQueryableDatabase(authOptions?.database)
  const advisoryLockPool = pool ?? asAdvisoryLockPool(authOptions?.database)

  const resendApiKey = process.env.RESEND_API_KEY?.trim()
  const emailTransport =
    !authOptions?.emailTransport && resendApiKey
      ? createResendEmailTransport({
          apiKey: resendApiKey,
          from: process.env.DANTE_EMAIL_FROM,
        })
      : undefined

  const effectiveAuthOptions: DanteAuthOptions | undefined =
    authOptions || pool || emailTransport
      ? {
          ...authOptions,
          ...(pool ? { database: pool } : {}),
          ...(emailTransport ? { emailTransport } : {}),
        }
      : undefined

  // Fails closed in production if secrets, email transport, or real database adapter are missing.
  const auth = effectiveAuthOptions ? createDanteAuth(effectiveAuthOptions) : getDanteAuth()

  let poolClosed = false
  const closePoolOnce = async (): Promise<void> => {
    if (pool && !poolClosed) {
      poolClosed = true
      await pool.end().catch(() => {})
    }
  }

  return {
    auth,
    pool,
    readinessPool,
    advisoryLockPool,
    closePoolOnce,
  }
}

function createDanteAuthHttpServer(runtime: ReturnType<typeof createDanteAuthRuntime>) {
  const { auth, readinessPool, advisoryLockPool, closePoolOnce } = runtime
  const handler = toNodeHandler(auth)
  const server = createServer((req, res) => {
    res.setHeader('X-Content-Type-Options', 'nosniff')
    const method = (req.method ?? 'GET').toUpperCase()
    let pathname = '/'
    try {
      pathname = new URL(req.url ?? '/', 'http://localhost').pathname
    } catch {
      res.writeHead(400, {
        'Content-Type': 'application/json; charset=utf-8',
        'Cache-Control': 'no-store',
      })
      res.end(JSON.stringify({ error: 'Malformed request URL.' }))
      return
    }

    if ((method === 'GET' || method === 'HEAD') && pathname === '/healthz') {
      res.writeHead(200, {
        'Content-Type': 'application/json; charset=utf-8',
        'Cache-Control': 'no-store',
      })
      res.end(method === 'HEAD' ? undefined : JSON.stringify({ status: 'OK', service: 'dante-auth' }))
      return
    }

    if ((method === 'GET' || method === 'HEAD') && pathname === '/readyz') {
      Promise.resolve()
        .then(async () => {
          const ready = await checkDatabaseReadiness(readinessPool, READINESS_PROBE_TIMEOUT_MS)
          const status = ready ? 200 : 503
          res.writeHead(status, {
            'Content-Type': 'application/json; charset=utf-8',
            'Cache-Control': 'no-store',
          })
          res.end(
            method === 'HEAD'
              ? undefined
              : JSON.stringify(
                  ready
                    ? { status: 'READY', service: 'dante-auth' }
                    : {
                        status: 'UNAVAILABLE',
                        service: 'dante-auth',
                        error: 'DATABASE_UNREACHABLE',
                      },
                ),
          )
        })
        .catch(() => {
          if (!res.headersSent) {
            res.writeHead(503, {
              'Content-Type': 'application/json; charset=utf-8',
              'Cache-Control': 'no-store',
            })
            res.end(
              method === 'HEAD'
                ? undefined
                : JSON.stringify({
                    status: 'UNAVAILABLE',
                    service: 'dante-auth',
                    error: 'DATABASE_UNREACHABLE',
                  }),
            )
          } else if (!res.writableEnded) {
            res.end()
          }
        })
      return
    }

    if (pathname === API_KEY_CREATE_ORG_SCOPED_PATH) {
      Promise.resolve()
        .then(async () => {
          const converted = await nodeRequestToWebRequest(
            req,
            pathname,
            MAX_INTERNAL_VERIFY_BODY_BYTES,
          )
          if ('tooLarge' in converted) {
            await writeWebResponseToNode(
              orgScopedApiKeyJsonResponse(413, { error: 'PAYLOAD_TOO_LARGE' }),
              res,
            )
            return
          }
          const keyRes = await handleCreateOrgScopedApiKey(converted.request, auth)
          await writeWebResponseToNode(keyRes, res)
        })
        .catch(() => {
          if (!res.headersSent) {
            res.writeHead(500, {
              'Content-Type': 'application/json; charset=utf-8',
              'Cache-Control': 'no-store',
              'X-Content-Type-Options': 'nosniff',
            })
            res.end(JSON.stringify({ error: 'API_KEY_CREATION_FAILED' }))
          } else if (!res.writableEnded) {
            res.end()
          }
        })
      return
    }

    if (pathname === SCIM_GENERATE_TOKEN_PATH) {
      Promise.resolve()
        .then(async () => {
          const converted = await nodeRequestToWebRequest(
            req,
            pathname,
            MAX_INTERNAL_VERIFY_BODY_BYTES,
          )
          if ('tooLarge' in converted) {
            await writeWebResponseToNode(
              scimJsonResponse(413, { error: 'PAYLOAD_TOO_LARGE' }),
              res,
            )
            return
          }
          const scimRes = await handleScimGenerateToken(
            converted.request,
            auth,
            advisoryLockPool,
          )
          await writeWebResponseToNode(scimRes, res)
        })
        .catch(() => {
          if (!res.headersSent) {
            res.writeHead(500, {
              'Content-Type': 'application/json; charset=utf-8',
              'Cache-Control': 'no-store',
              'X-Content-Type-Options': 'nosniff',
            })
            res.end(JSON.stringify({ error: 'SCIM_TOKEN_GENERATION_FAILED' }))
          } else if (!res.writableEnded) {
            res.end()
          }
        })
      return
    }

    if (pathname === INTERNAL_API_KEY_VERIFY_PATH) {
      Promise.resolve()
        .then(async () => {
          const converted = await nodeRequestToWebRequest(
            req,
            pathname,
            MAX_INTERNAL_VERIFY_BODY_BYTES,
          )
          if ('tooLarge' in converted) {
            await writeWebResponseToNode(
              internalJsonResponse(413, {
                valid: false,
                key: null,
                user: null,
                error: 'PAYLOAD_TOO_LARGE',
              }),
              res,
            )
            return
          }
          const verifyRes = await handleInternalApiKeyVerify(
            converted.request,
            auth,
            process.env.DANTE_AUTH_SERVICE_SECRET,
          )
          await writeWebResponseToNode(verifyRes, res)
        })
        .catch(() => {
          if (!res.headersSent) {
            res.writeHead(500, {
              'Content-Type': 'application/json; charset=utf-8',
              'Cache-Control': 'no-store',
              'X-Content-Type-Options': 'nosniff',
            })
            res.end(
              JSON.stringify({
                valid: false,
                key: null,
                user: null,
                error: 'INTERNAL_SERVER_ERROR',
              }),
            )
          } else if (!res.writableEnded) {
            res.end()
          }
        })
      return
    }

    Promise.resolve()
      .then(() => handler(req, res))
      .catch(() => {
        if (!res.headersSent) {
          res.writeHead(500, {
            'Content-Type': 'application/json; charset=utf-8',
            'Cache-Control': 'no-store',
            'X-Content-Type-Options': 'nosniff',
          })
          res.end(JSON.stringify({ error: 'Authentication service encountered an internal error.' }))
        } else if (!res.writableEnded) {
          res.end()
        }
      })
  })

  server.headersTimeout = 15_000
  server.requestTimeout = 30_000
  server.keepAliveTimeout = 5_000

  const handleShutdown = () => {
    server.close(() => {
      void closePoolOnce()
    })
  }
  process.once('SIGTERM', handleShutdown)
  process.once('SIGINT', handleShutdown)
  server.once('close', () => {
    process.removeListener('SIGTERM', handleShutdown)
    process.removeListener('SIGINT', handleShutdown)
    void closePoolOnce()
  })

  return server
}

export function startDanteAuthServer(
  port = Number(process.env.PORT ?? 9899),
  authOptions?: DanteAuthOptions,
) {
  const runtime = createDanteAuthRuntime(authOptions)
  const server = createDanteAuthHttpServer(runtime)
  server.listen(port)
  return server
}

async function runMainEntry(): Promise<void> {
  const cliArgs = process.argv.slice(2)
  const migrateOnly = cliArgs.includes('--migrate-only')
  const autoMigrate = process.env.DANTE_AUTH_AUTO_MIGRATE?.trim().toLowerCase() === 'true'
  const port = Number(process.env.PORT ?? 9899)

  if (migrateOnly) {
    const runtime = createDanteAuthRuntime()
    try {
      await runBetterAuthMigrations(runtime.auth, runtime.advisoryLockPool)
    } finally {
      await runtime.closePoolOnce()
    }
    process.exit(0)
  }

  if (autoMigrate) {
    const runtime = createDanteAuthRuntime()
    try {
      await runBetterAuthMigrations(runtime.auth, runtime.advisoryLockPool)
    } catch (err) {
      await runtime.closePoolOnce()
      throw err
    }
    const server = createDanteAuthHttpServer(runtime)
    server.listen(port)
    return
  }

  startDanteAuthServer(port)
}

const isMainEntry =
  typeof process !== 'undefined' &&
  typeof process.argv?.[1] === 'string' &&
  import.meta.url === pathToFileURL(process.argv[1]).href

if (isMainEntry) {
  void runMainEntry().catch((err: unknown) => {
    console.error(
      '[dante-auth] startup failed:',
      err instanceof Error ? err.message : String(err),
    )
    process.exit(1)
  })
}
