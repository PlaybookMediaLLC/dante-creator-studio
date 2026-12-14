import { apiKey } from '@better-auth/api-key'
import { passkey } from '@better-auth/passkey'
import { type SCIMConnectionOptions, scim } from '@better-auth/scim'
import { sso } from '@better-auth/sso'
import { type BetterAuthOptions, betterAuth, getAuthTables } from 'better-auth'
import { type MemoryDB, memoryAdapter } from 'better-auth/adapters/memory'
import { APIError, createAuthMiddleware, getSessionFromCtx, isAPIError } from 'better-auth/api'
import { deleteSessionCookie } from 'better-auth/cookies'
import {
  admin,
  bearer,
  deviceAuthorization,
  emailOTP,
  haveIBeenPwned,
  jwt,
  lastLoginMethod,
  magicLink,
  multiSession,
  oneTimeToken,
  openAPI,
  organization,
  twoFactor,
} from 'better-auth/plugins'
import { tanstackStartCookies } from 'better-auth/tanstack-start'
import {
  type BetterAuthLifecycleEvent,
  type BetterAuthLifecycleEventInput,
  createBetterAuthLifecycleEvent,
  emitBetterAuthLifecycleEvent,
} from './authEvents'
import { danteAccessControl, danteRoles, isDanteRoleName } from './authPermissions'

export interface DanteAuthEnv {
  BETTER_AUTH_URL?: string
  BETTER_AUTH_SECRET?: string
  APPLE_CLIENT_ID?: string
  APPLE_CLIENT_SECRET?: string
  APPLE_APP_BUNDLE_IDENTIFIER?: string
  GOOGLE_CLIENT_ID?: string
  GOOGLE_CLIENT_SECRET?: string
  GITHUB_CLIENT_ID?: string
  GITHUB_CLIENT_SECRET?: string
  DANTE_SCIM_CREDENTIAL_HASH_SECRET?: string
  DANTE_TRUSTED_ORIGINS?: string
  DANTE_AUTH_WEBHOOK_SECRET?: string
  DANTE_GO_API_ORIGIN?: string
  NODE_ENV?: string
}

export interface MagicLinkDeliveryPayload {
  email: string
  url: string
  token: string
}

export interface EmailOTPDeliveryPayload {
  email: string
  otp: string
  type: 'sign-in' | 'email-verification' | 'forget-password' | 'change-email'
}

export interface VerificationEmailPayload {
  email: string
  url: string
  token: string
  userId: string
}

export interface PasswordResetEmailPayload {
  email: string
  url: string
  token: string
  userId: string
}

export interface OrganizationInvitationEmailPayload {
  id: string
  email: string
  role: string
  organizationId: string
  organizationName: string
  inviterEmail: string
}

export interface DeleteAccountDeliveryPayload {
  email: string
  url: string
  token: string
  userId: string
}

export interface DanteAuthEmailTransport {
  sendMagicLink: (payload: MagicLinkDeliveryPayload) => Promise<void> | void
  sendVerificationOTP: (payload: EmailOTPDeliveryPayload) => Promise<void> | void
  sendVerificationEmail: (payload: VerificationEmailPayload) => Promise<void> | void
  sendPasswordReset: (payload: PasswordResetEmailPayload) => Promise<void> | void
  sendOrganizationInvitation: (payload: OrganizationInvitationEmailPayload) => Promise<void> | void
  sendDeleteAccountVerification?: (payload: DeleteAccountDeliveryPayload) => Promise<void> | void
}

export interface DanteAuthOptions {
  env?: DanteAuthEnv
  baseURL?: string
  secret?: string
  database?: BetterAuthOptions['database']
  memoryDb?: MemoryDB
  trustedOrigins?: string[]
  emailTransport?: Partial<DanteAuthEmailTransport>
  requireEmailVerification?: boolean
  requireDeleteAccountVerification?: boolean
  sendVerificationOnSignUp?: boolean
  enableRateLimit?: boolean
  enableBreachCheck?: boolean
  scimConnections?: readonly SCIMConnectionOptions[]
  scimCredentialHashSecret?: string
  allowDevDefaults?: boolean
  lifecycleEventEmitter?: (event: BetterAuthLifecycleEvent) => Promise<void> | void
  authWebhookSecret?: string
  goApiOrigin?: string
}

export interface BetterAuthFeatureDescriptor {
  readonly id: string
  readonly pluginId: string
  readonly name: string
  readonly category: 'passwordless' | 'mfa' | 'enterprise' | 'tokens' | 'native' | 'operations'
  readonly summary: string
}

/**
 * Canonical manifest of all 18 Better Auth plugins enabled in Dante for Creators.
 * Consumed by Studio Auth/Enterprise settings surfaces and verification tests.
 */
export const BETTER_AUTH_ENABLED_FEATURES: readonly BetterAuthFeatureDescriptor[] = [
  {
    id: 'magicLink',
    pluginId: 'magic-link',
    name: 'Email Magic Link',
    category: 'passwordless',
    summary: 'Single-use passwordless email sign-in links with pluggable delivery.',
  },
  {
    id: 'emailOTP',
    pluginId: 'email-otp',
    name: '6-Digit Email OTP',
    category: 'passwordless',
    summary: '6-digit verification and sign-in passcodes delivered via email.',
  },
  {
    id: 'twoFactor',
    pluginId: 'two-factor',
    name: 'Two-Factor Authentication (TOTP)',
    category: 'mfa',
    summary: 'Authenticator TOTP codes, single-use backup codes, and 30-day trusted devices.',
  },
  {
    id: 'passkey',
    pluginId: 'passkey',
    name: 'Passkeys (WebAuthn)',
    category: 'mfa',
    summary: 'Phishing-resistant Touch ID, Face ID, and hardware security key sign-in.',
  },
  {
    id: 'organization',
    pluginId: 'organization',
    name: 'Organizations & Teams RBAC',
    category: 'enterprise',
    summary: 'Multi-tenant studios, sub-teams, and least-privilege owner/admin/creator/editor roles.',
  },
  {
    id: 'sso',
    pluginId: 'sso',
    name: 'Enterprise SSO (SAML 2.0 & OIDC)',
    category: 'enterprise',
    summary: 'SP-initiated SAML 2.0 and OIDC SSO with DNS domain verification and org provisioning.',
  },
  {
    id: 'scim',
    pluginId: 'scim',
    name: 'SCIM 2.0 Directory Sync',
    category: 'enterprise',
    summary: 'Automated enterprise user and group lifecycle provisioning from Okta, Entra ID, and Google Workspace.',
  },
  {
    id: 'jwt',
    pluginId: 'jwt',
    name: 'Asymmetric JWT & JWKS',
    category: 'tokens',
    summary: 'ES256 and EdDSA JWTs via /api/auth/jwks embedding org_id, role, and plan_tier for Go APIs.',
  },
  {
    id: 'bearer',
    pluginId: 'bearer',
    name: 'Bearer Token Auth',
    category: 'tokens',
    summary: 'Authorization Bearer session support for macOS, iOS, and CLI clients.',
  },
  {
    id: 'apiKey',
    pluginId: 'api-key',
    name: 'Scoped API Keys',
    category: 'tokens',
    summary: 'Hashed, prefixed dante_ machine keys for OBS, Stream Deck, and CI automation with rate limits.',
  },
  {
    id: 'deviceAuthorization',
    pluginId: 'device-authorization',
    name: 'RFC 8628 Device Authorization',
    category: 'native',
    summary: 'Zero-redirect code handoff flow for Dante macOS, iOS, CLI, and OBS Companion sign-in.',
  },
  {
    id: 'multiSession',
    pluginId: 'multi-session',
    name: 'Multi-Session Switching',
    category: 'operations',
    summary: 'Simultaneous browser sessions so agency producers switch across creator accounts cleanly.',
  },
  {
    id: 'admin',
    pluginId: 'admin',
    name: 'Platform Support Admin',
    category: 'operations',
    summary: 'Audited support impersonation, user moderation, and emergency session revocation.',
  },
  {
    id: 'haveIBeenPwned',
    pluginId: 'have-i-been-pwned',
    name: 'Compromised Password Protection',
    category: 'mfa',
    summary: 'k-anonymity Have I Been Pwned SHA-1 prefix screening on password creation and reset.',
  },
  {
    id: 'oneTimeToken',
    pluginId: 'one-time-token',
    name: 'One-Time Handoff Tokens',
    category: 'native',
    summary: 'Short-lived hashed single-use tokens for seamless macOS/iOS/web surface handoffs.',
  },
  {
    id: 'lastLoginMethod',
    pluginId: 'last-login-method',
    name: 'Last Login Method Memory',
    category: 'operations',
    summary: 'Remembers the user’s previous sign-in provider (Apple, Passkey, Magic Link, SSO).',
  },
  {
    id: 'openAPI',
    pluginId: 'open-api',
    name: 'Auth OpenAPI Schema',
    category: 'operations',
    summary: 'Auto-generated OpenAPI 3 specification for Better Auth endpoints.',
  },
  {
    id: 'tanstackStartCookies',
    pluginId: 'tanstack-start-cookies',
    name: 'TanStack Start Edge Cookies',
    category: 'operations',
    summary: 'First-class TanStack Start cookie propagation adapter (mounted last in plugin pipeline).',
  },
] as const

const DEFAULT_BASE_URL = 'https://creators.usedante.app'
const DEV_FALLBACK_AUTH_SECRET = 'dante-dev-only-better-auth-secret-do-not-use-in-prod-32b'
const DEV_FALLBACK_SCIM_SECRET = 'dante-dev-only-scim-hmac-secret-do-not-use-in-prod-32b'
const DEV_PLACEHOLDER_SECRET_RE = /do-not-use-in-prod|placeholder|changeme|dante-dev-only/i
const MIN_PRODUCTION_SECRET_LENGTH = 32

const ALLOWED_DEVICE_CLIENTS = new Set<string>([
  'dante-macos',
  'dante-ios',
  'dante-cli',
  'dante-obs',
])

const PASSWORDLESS_EMAIL_SIGNIN_VERIFY_PATHS: ReadonlySet<string> = new Set([
  '/magic-link/verify',
  '/sign-in/email-otp',
  '/email-otp/verify-email',
])

const MFA_PROTECTED_MUTATION_PATHS: ReadonlySet<string> = new Set([
  '/passkey/generate-register-options',
  '/passkey/verify-registration',
  '/passkey/delete-passkey',
  '/two-factor/disable',
  '/two-factor/generate-backup-codes',
  '/two-factor/get-totp-uri',
  '/device/approve',
])

function extractEmailDomain(rawEmail: string): string {
  const trimmed = rawEmail.trim().toLowerCase()
  const atIdx = trimmed.lastIndexOf('@')
  if (atIdx <= 0 || atIdx >= trimmed.length - 1) return ''
  return trimmed.slice(atIdx + 1)
}

function doesEmailMatchSsoProviderDomain(rawEmail: string, rawProviderDomains: string): boolean {
  const emailDomain = extractEmailDomain(rawEmail)
  if (!emailDomain) return false
  const allowedDomains = rawProviderDomains
    .split(',')
    .map((entry) => entry.trim().toLowerCase().replace(/^@/, ''))
    .filter((entry) => entry.length > 0)
  return allowedDomains.includes(emailDomain)
}

function isDomainVerifiedFlag(value: unknown): boolean {
  return value === true || value === 1
}

interface SsoProviderLookupAdapter {
  findOne: <T>(args: {
    model: string
    where: Array<{ field: string; value: string }>
  }) => Promise<T | null>
}

async function verifyOrgBoundSsoProvider(
  adapter: SsoProviderLookupAdapter | null | undefined,
  orgId: string | null | undefined,
  ssoProvider: string | null | undefined,
): Promise<boolean> {
  const normalizedOrgId = typeof orgId === 'string' ? orgId.trim() : ''
  const normalizedProvider = typeof ssoProvider === 'string' ? ssoProvider.trim() : ''
  if (!adapter || !normalizedOrgId || !normalizedProvider) {
    return false
  }
  try {
    const providerRow = await adapter.findOne<{
      providerId?: unknown
      organizationId?: unknown
      domainVerified?: unknown
    }>({
      model: 'ssoProvider',
      where: [
        { field: 'providerId', value: normalizedProvider },
        { field: 'organizationId', value: normalizedOrgId },
      ],
    })
    return Boolean(providerRow && isDomainVerifiedFlag(providerRow.domainVerified))
  } catch {
    return false
  }
}

const DEVICE_APPROVAL_POSTURE_TTL_MS = 15 * 60_000
const DEVICE_POSTURE_IDENTIFIER_PREFIX = 'device-posture:'

interface PendingDeviceApprovalPosture {
  userId: string
  mfaVerified: boolean
  authMethod: string
  ssoProvider: string | null
  activeOrganizationId: string | null
  activeTeamId: string | null
}

function parsePendingDeviceApprovalPosture(rawValue: unknown): PendingDeviceApprovalPosture | null {
  if (typeof rawValue !== 'string' || rawValue.trim().length === 0) {
    return null
  }
  try {
    const parsed: unknown = JSON.parse(rawValue)
    if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
      return null
    }
    const rec = parsed as Record<string, unknown>
    const userId = readOptionalStringClaim(rec, 'userId')
    if (!userId) {
      return null
    }
    const rawAuthMethod = readOptionalStringClaim(rec, 'authMethod')
    const authMethod =
      rawAuthMethod && rawAuthMethod.toLowerCase() !== 'api_key' ? rawAuthMethod : 'email'
    return {
      userId,
      mfaVerified: Boolean(rec.mfaVerified),
      authMethod,
      ssoProvider: readOptionalStringClaim(rec, 'ssoProvider'),
      activeOrganizationId: readOptionalStringClaim(rec, 'activeOrganizationId'),
      activeTeamId: readOptionalStringClaim(rec, 'activeTeamId'),
    }
  } catch {
    return null
  }
}

const noopEmailTransport: DanteAuthEmailTransport = {
  sendMagicLink: async () => {},
  sendVerificationOTP: async () => {},
  sendVerificationEmail: async () => {},
  sendPasswordReset: async () => {},
  sendOrganizationInvitation: async () => {},
}

function readProcessEnv(): DanteAuthEnv {
  if (typeof process === 'undefined' || !process.env) {
    return {}
  }
  const env = process.env
  return {
    BETTER_AUTH_URL: env.BETTER_AUTH_URL,
    BETTER_AUTH_SECRET: env.BETTER_AUTH_SECRET,
    APPLE_CLIENT_ID: env.APPLE_CLIENT_ID,
    APPLE_CLIENT_SECRET: env.APPLE_CLIENT_SECRET,
    APPLE_APP_BUNDLE_IDENTIFIER: env.APPLE_APP_BUNDLE_IDENTIFIER,
    GOOGLE_CLIENT_ID: env.GOOGLE_CLIENT_ID,
    GOOGLE_CLIENT_SECRET: env.GOOGLE_CLIENT_SECRET,
    GITHUB_CLIENT_ID: env.GITHUB_CLIENT_ID,
    GITHUB_CLIENT_SECRET: env.GITHUB_CLIENT_SECRET,
    DANTE_SCIM_CREDENTIAL_HASH_SECRET: env.DANTE_SCIM_CREDENTIAL_HASH_SECRET,
    DANTE_TRUSTED_ORIGINS: env.DANTE_TRUSTED_ORIGINS,
    DANTE_AUTH_WEBHOOK_SECRET: env.DANTE_AUTH_WEBHOOK_SECRET,
    DANTE_GO_API_ORIGIN: env.DANTE_GO_API_ORIGIN,
    NODE_ENV: env.NODE_ENV,
  }
}

function nonEmptyOrFallback(value: string | undefined, fallback: string): string {
  const trimmed = value?.trim()
  return trimmed && trimmed.length > 0 ? trimmed : fallback
}

function parseBaseUrlDetails(rawBaseUrl: string): { origin: string; hostname: string } {
  try {
    const parsed = new URL(rawBaseUrl)
    return { origin: parsed.origin, hostname: parsed.hostname }
  } catch {
    return { origin: DEFAULT_BASE_URL, hostname: 'creators.usedante.app' }
  }
}

function buildTrustedOrigins(
  baseOrigin: string,
  envTrustedOrigins: string | undefined,
  extraTrustedOrigins: string[] | undefined,
  isProd: boolean,
): string[] {
  const origins = new Set<string>([
    baseOrigin,
    DEFAULT_BASE_URL,
    // Required for Sign in with Apple `response_mode=form_post` callbacks.
    'https://appleid.apple.com',
  ])

  if (!isProd) {
    origins.add('http://localhost:4173')
    origins.add('http://127.0.0.1:4173')
    origins.add('http://localhost:3000')
  }

  if (envTrustedOrigins) {
    for (const entry of envTrustedOrigins.split(',')) {
      const trimmed = entry.trim()
      if (trimmed.length > 0) {
        origins.add(trimmed)
      }
    }
  }

  if (extraTrustedOrigins) {
    for (const entry of extraTrustedOrigins) {
      const trimmed = entry.trim()
      if (trimmed.length > 0) {
        origins.add(trimmed)
      }
    }
  }

  return Array.from(origins)
}

function readOptionalStringClaim(record: Record<string, unknown>, key: string): string | null {
  const value = record[key]
  if (typeof value === 'string' && value.trim().length > 0) {
    return value.trim()
  }
  return null
}

function readOptionalBooleanClaim(
  record: Record<string, unknown>,
  key: string,
  fallback: boolean,
): boolean {
  const value = record[key]
  return typeof value === 'boolean' ? value : fallback
}

function isDevPlaceholderSecret(value: string): boolean {
  return (
    value === DEV_FALLBACK_AUTH_SECRET ||
    value === DEV_FALLBACK_SCIM_SECRET ||
    DEV_PLACEHOLDER_SECRET_RE.test(value)
  )
}

function resolveSecretOrFailClosed(
  rawValue: string | undefined,
  envName: string,
  devFallback: string,
  isProd: boolean,
): string {
  const trimmed = rawValue?.trim() ?? ''
  if (isProd) {
    if (trimmed.length < MIN_PRODUCTION_SECRET_LENGTH || isDevPlaceholderSecret(trimmed)) {
      throw new Error(
        `${envName} must be configured with a strong non-placeholder secret (>= ${MIN_PRODUCTION_SECRET_LENGTH} chars) in production.`,
      )
    }
    return trimmed
  }
  return trimmed.length > 0 ? trimmed : devFallback
}

function parseRealOAuthPair(
  clientId: string | undefined,
  clientSecret: string | undefined,
): { clientId: string; clientSecret: string } | null {
  const id = clientId?.trim() ?? ''
  const secret = clientSecret?.trim() ?? ''
  if (!id || !secret) return null
  if (DEV_PLACEHOLDER_SECRET_RE.test(id) || DEV_PLACEHOLDER_SECRET_RE.test(secret)) return null
  return { clientId: id, clientSecret: secret }
}

function buildSocialProviders(env: DanteAuthEnv, isProd: boolean): BetterAuthOptions['socialProviders'] {
  const appleBundleId = env.APPLE_APP_BUNDLE_IDENTIFIER?.trim()
  if (!isProd) {
    return {
      apple: {
        clientId: nonEmptyOrFallback(env.APPLE_CLIENT_ID, 'app.usedante.creators.web.dev'),
        clientSecret: nonEmptyOrFallback(env.APPLE_CLIENT_SECRET, 'dev-apple-client-secret-placeholder'),
        ...(appleBundleId ? { appBundleIdentifier: appleBundleId } : {}),
      },
      google: {
        clientId: nonEmptyOrFallback(env.GOOGLE_CLIENT_ID, 'dev-google-client-id.apps.googleusercontent.com'),
        clientSecret: nonEmptyOrFallback(env.GOOGLE_CLIENT_SECRET, 'dev-google-client-secret-placeholder'),
      },
      github: {
        clientId: nonEmptyOrFallback(env.GITHUB_CLIENT_ID, 'dev-github-client-id'),
        clientSecret: nonEmptyOrFallback(env.GITHUB_CLIENT_SECRET, 'dev-github-client-secret-placeholder'),
      },
    }
  }

  const providers: NonNullable<BetterAuthOptions['socialProviders']> = {}
  const applePair = parseRealOAuthPair(env.APPLE_CLIENT_ID, env.APPLE_CLIENT_SECRET)
  if (applePair) {
    providers.apple = {
      ...applePair,
      ...(appleBundleId ? { appBundleIdentifier: appleBundleId } : {}),
    }
  }
  const googlePair = parseRealOAuthPair(env.GOOGLE_CLIENT_ID, env.GOOGLE_CLIENT_SECRET)
  if (googlePair) {
    providers.google = googlePair
  }
  const githubPair = parseRealOAuthPair(env.GITHUB_CLIENT_ID, env.GITHUB_CLIENT_SECRET)
  if (githubPair) {
    providers.github = githubPair
  }
  return providers
}

function createDanteMemoryDatabase(seedDb?: MemoryDB): BetterAuthOptions['database'] {
  const db: MemoryDB = seedDb ?? {}
  const adapterFactory = memoryAdapter(db)
  return (authOptions: BetterAuthOptions) => {
    const tables = getAuthTables(authOptions)
    for (const table of Object.values(tables)) {
      if (!Array.isArray(db[table.modelName])) {
        db[table.modelName] = []
      }
    }
    return adapterFactory(authOptions)
  }
}

/**
 * Creates a fully configured Dante for Creators Better Auth 1.7.30 instance
 * with all 18 enterprise and creator plugins enabled.
 *
 * Uses a caller-supplied Postgres/D1 adapter in production or falls back to
 * Better Auth's in-memory adapter for zero-DB local development and Vitest.
 */
export function createDanteAuth(options?: DanteAuthOptions) {
  const env: DanteAuthEnv = {
    ...readProcessEnv(),
    ...options?.env,
  }

  const baseURL = nonEmptyOrFallback(options?.baseURL ?? env.BETTER_AUTH_URL, DEFAULT_BASE_URL)
  const { origin: baseOrigin, hostname: baseHostname } = parseBaseUrlDetails(baseURL)
  const isProd = env.NODE_ENV === 'production' && options?.allowDevDefaults !== true

  const secret = resolveSecretOrFailClosed(
    options?.secret ?? env.BETTER_AUTH_SECRET,
    'BETTER_AUTH_SECRET',
    DEV_FALLBACK_AUTH_SECRET,
    isProd,
  )
  const scimSecret = resolveSecretOrFailClosed(
    options?.scimCredentialHashSecret ?? env.DANTE_SCIM_CREDENTIAL_HASH_SECRET,
    'DANTE_SCIM_CREDENTIAL_HASH_SECRET',
    DEV_FALLBACK_SCIM_SECRET,
    isProd,
  )

  if (isProd && !options?.database) {
    throw new Error(
      'A real database adapter must be configured for Better Auth in production (in-memory adapter is prohibited).',
    )
  }

  if (isProd && !options?.emailTransport) {
    throw new Error(
      'An emailTransport must be configured for Better Auth in production (no-op email transport is prohibited).',
    )
  }

  const emailTransport: DanteAuthEmailTransport = {
    ...noopEmailTransport,
    ...options?.emailTransport,
  }
  const requireDeleteAccountVerification =
    options?.requireDeleteAccountVerification ?? isProd

  const database: BetterAuthOptions['database'] =
    options?.database ?? createDanteMemoryDatabase(options?.memoryDb)

  const trustedOrigins = buildTrustedOrigins(
    baseOrigin,
    env.DANTE_TRUSTED_ORIGINS,
    options?.trustedOrigins,
    isProd,
  )

  const socialProviders = buildSocialProviders(env, isProd)
  const webhookSecret = options?.authWebhookSecret ?? env.DANTE_AUTH_WEBHOOK_SECRET
  const goApiOrigin = options?.goApiOrigin ?? env.DANTE_GO_API_ORIGIN

  const ORG_CREATION_BUFFER_TTL_MS = 30_000

  const orgWebhookQueues = new Map<string, Promise<void>>()
  // Track in-flight org creations strictly from `beforeCreateOrganization` -> `afterCreateOrganization`
  // with per-entry timestamps so pre-hook 400/401 errors can never corrupt refcounts and aborted
  // creations expire cleanly after 30s without leaking memory.
  const creatingOrgSlugs = new Map<string, number>()
  const creatingOrgSlugTimestamps = new Map<string, number[]>()
  const pendingOrgMemberEvents = new Map<
    string,
    { createdAt: number; events: BetterAuthLifecycleEventInput[] }
  >()

  const sweepStaleOrgCreationState = (nowMs = Date.now()): void => {
    for (const [slug, timestamps] of creatingOrgSlugTimestamps.entries()) {
      const fresh = timestamps.filter((ts) => nowMs - ts < ORG_CREATION_BUFFER_TTL_MS)
      if (fresh.length === 0) {
        creatingOrgSlugTimestamps.delete(slug)
        creatingOrgSlugs.delete(slug)
      } else {
        creatingOrgSlugTimestamps.set(slug, fresh)
        creatingOrgSlugs.set(slug, fresh.length)
      }
    }
    for (const [orgId, buffered] of pendingOrgMemberEvents.entries()) {
      if (nowMs - buffered.createdAt >= ORG_CREATION_BUFFER_TTL_MS) {
        pendingOrgMemberEvents.delete(orgId)
      }
    }
  }

  const markCreatingOrgSlug = (slug: string | null): void => {
    const nowMs = Date.now()
    sweepStaleOrgCreationState(nowMs)
    if (!slug) return
    const list = creatingOrgSlugTimestamps.get(slug) ?? []
    list.push(nowMs)
    creatingOrgSlugTimestamps.set(slug, list)
    creatingOrgSlugs.set(slug, list.length)
  }

  const releaseCreatingOrgSlug = (slug: string | null): void => {
    sweepStaleOrgCreationState(Date.now())
    if (!slug) return
    const list = creatingOrgSlugTimestamps.get(slug)
    if (!list || list.length <= 1) {
      creatingOrgSlugTimestamps.delete(slug)
      creatingOrgSlugs.delete(slug)
    } else {
      list.shift()
      creatingOrgSlugs.set(slug, list.length)
    }
  }

  const isCreatingOrgSlug = (slug: string | null): boolean => {
    sweepStaleOrgCreationState(Date.now())
    if (!slug) return false
    return (creatingOrgSlugs.get(slug) ?? 0) > 0
  }

  const emitLifecycleEvent = async (input: BetterAuthLifecycleEventInput): Promise<void> => {
    const event = createBetterAuthLifecycleEvent(input)
    const dispatch = async (): Promise<void> => {
      try {
        if (options?.lifecycleEventEmitter) {
          await options.lifecycleEventEmitter(event)
          return
        }
        await emitBetterAuthLifecycleEvent(event, {
          secret: webhookSecret,
          origin: goApiOrigin,
          env,
          isProd,
        })
      } catch {
        // Fail safe: lifecycle telemetry/revocation delivery must never crash Better Auth flows.
      }
    }

    const queueKey = event.org_id
    if (!queueKey) {
      await dispatch()
      return
    }

    const previous = orgWebhookQueues.get(queueKey) ?? Promise.resolve()
    const current = previous.then(dispatch, dispatch)
    const tracked = current.finally(() => {
      if (orgWebhookQueues.get(queueKey) === tracked) {
        orgWebhookQueues.delete(queueKey)
      }
    })
    orgWebhookQueues.set(queueKey, tracked)
    await current
  }

  type AuthMemberLookupContext = {
    adapter: {
      findOne: <T>(args: {
        model: string
        where: Array<{ field: string; value: string }>
      }) => Promise<T | null>
      findMany: <T>(args: {
        model: string
        where?: Array<{ field: string; value: string }>
        limit?: number
      }) => Promise<T[]>
      updateMany: (args: {
        model: string
        where: Array<{ field: string; value: string }>
        update: Record<string, unknown>
      }) => Promise<number>
      delete: (args: {
        model: string
        where: Array<{ field: string; value: string }>
      }) => Promise<void>
    }
  }
  let resolveAuthContext: (() => Promise<AuthMemberLookupContext>) | null = null

  const authInstance = betterAuth({
    appName: 'Dante for Creators',
    baseURL,
    basePath: '/api/auth',
    secret,
    database,
    trustedOrigins,
    emailAndPassword: {
      enabled: true,
      minPasswordLength: 10,
      maxPasswordLength: 128,
      requireEmailVerification: options?.requireEmailVerification ?? isProd,
      revokeSessionsOnPasswordReset: true,
      onPasswordReset: async ({ user }) => {
        await emitLifecycleEvent({
          type: 'user.password_changed',
          user_id: user.id,
        })
      },
      sendResetPassword: async ({ user, url, token }) => {
        await emailTransport.sendPasswordReset({
          email: user.email,
          url,
          token,
          userId: user.id,
        })
      },
    },
    emailVerification: {
      sendOnSignUp: options?.sendVerificationOnSignUp ?? isProd,
      autoSignInAfterVerification: true,
      sendVerificationEmail: async ({ user, url, token }) => {
        await emailTransport.sendVerificationEmail({
          email: user.email,
          url,
          token,
          userId: user.id,
        })
      },
    },
    user: {
      deleteUser: {
        enabled: true,
        deleteTokenExpiresIn: 60 * 60 * 24,
        ...(requireDeleteAccountVerification
          ? {
              sendDeleteAccountVerification: async ({ user, url, token }) => {
                await emailTransport.sendDeleteAccountVerification?.({
                  email: user.email,
                  url,
                  token,
                  userId: user.id,
                })
              },
            }
          : {}),
        afterDelete: async (user) => {
          await emitLifecycleEvent({
            type: 'user.deleted',
            user_id: user.id,
          })
        },
      },
    },
    socialProviders,
    session: {
      expiresIn: 60 * 60 * 24 * 7,
      updateAge: 60 * 60 * 24,
      freshAge: 60 * 15,
      additionalFields: {
        mfaVerified: {
          type: 'boolean',
          required: false,
          defaultValue: false,
          input: false,
        },
        authMethod: {
          type: 'string',
          required: false,
          defaultValue: 'email',
          input: false,
        },
        ssoProvider: {
          type: 'string',
          required: false,
          input: false,
        },
      },
      // Disable stateless cookieCache so sign-out, revoke-sessions, and delete-user
      // invalidate even replayed session cookies immediately against the database.
      cookieCache: {
        enabled: false,
      },
    },
    account: {
      accountLinking: {
        enabled: true,
        trustedProviders: [],
        allowDifferentEmails: false,
      },
    },
    advanced: {
      useSecureCookies: isProd,
      ipAddress: {
        ipAddressHeaders: isProd ? ['cf-connecting-ip'] : ['cf-connecting-ip', 'x-real-ip'],
      },
    },
    rateLimit: {
      enabled: options?.enableRateLimit ?? true,
      storage: isProd && options?.database ? 'database' : 'memory',
      window: 60,
      max: 100,
      customRules: {
        '/sign-in/magic-link': { window: 60, max: 5 },
        '/sign-in/email': { window: 60, max: 10 },
        '/sign-up/email': { window: 60, max: 5 },
        '/two-factor/*': { window: 60, max: 8 },
        '/email-otp/send-verification-otp': { window: 60, max: 5 },
        '/device': { window: 60, max: 10 },
        '/device/token': { window: 60, max: 30 },
        '/device/*': { window: 60, max: 10 },
        '/passkey/*': { window: 60, max: 10 },
        '/token': { window: 60, max: 600 },
      },
    },
    hooks: {
      before: createAuthMiddleware(async (ctx) => {
        // P0-1a: Block passwordless email sign-in bypass for 2FA-enabled accounts.
        if (PASSWORDLESS_EMAIL_SIGNIN_VERIFY_PATHS.has(ctx.path)) {
          let targetEmail: string | null = null
          if (ctx.path === '/magic-link/verify') {
            const rawToken =
              ctx.query && typeof ctx.query === 'object'
                ? readOptionalStringClaim(ctx.query as Record<string, unknown>, 'token')
                : null
            if (rawToken) {
              const pending = await ctx.context.internalAdapter.findVerificationValue(
                `magic-link:${rawToken}`,
              )
              if (pending && typeof pending.value === 'string') {
                try {
                  const parsed: unknown = JSON.parse(pending.value)
                  if (parsed && typeof parsed === 'object' && !Array.isArray(parsed)) {
                    targetEmail = readOptionalStringClaim(
                      parsed as Record<string, unknown>,
                      'email',
                    )
                  }
                } catch {
                  targetEmail = null
                }
              }
            }
          } else if (ctx.body && typeof ctx.body === 'object') {
            targetEmail = readOptionalStringClaim(ctx.body as Record<string, unknown>, 'email')
          }

          if (targetEmail) {
            const matched = await ctx.context.internalAdapter.findUserByEmail(
              targetEmail.toLowerCase(),
            )
            const matchedUserRecord = matched?.user as Record<string, unknown> | undefined
            if (matchedUserRecord?.twoFactorEnabled === true) {
              throw new APIError('FORBIDDEN', {
                code: 'TWO_FACTOR_REQUIRED',
                message:
                  'Two-factor authentication is required. Sign in with password + TOTP or a passkey.',
              })
            }
          }
          return
        }

        // P0-1b: Require verified MFA on sensitive MFA/passkey/device-approval mutation routes
        // whenever the authenticated user has 2FA enabled.
        if (MFA_PROTECTED_MUTATION_PATHS.has(ctx.path)) {
          const activeSession = ctx.context.session ?? (await getSessionFromCtx(ctx))
          if (activeSession) {
            const userRecord = activeSession.user as Record<string, unknown>
            const sessionRecord = activeSession.session as Record<string, unknown>
            if (userRecord.twoFactorEnabled === true && sessionRecord.mfaVerified !== true) {
              throw new APIError('FORBIDDEN', {
                code: 'MFA_REQUIRED',
                message:
                  'Multi-factor authentication verification is required for this security action.',
              })
            }
          }
          return
        }

        // P0-2a: Block arbitrary personal/unscoped SSO registration and require org owner/admin.
        if (ctx.path === '/sso/register') {
          const bodyRecord =
            ctx.body && typeof ctx.body === 'object' && !Array.isArray(ctx.body)
              ? (ctx.body as Record<string, unknown>)
              : null
          const organizationId = bodyRecord
            ? readOptionalStringClaim(bodyRecord, 'organizationId')
            : null
          if (!organizationId) {
            throw new APIError('BAD_REQUEST', {
              code: 'ORGANIZATION_REQUIRED',
              message: 'Enterprise SSO providers must be bound to an organization.',
            })
          }
          const activeSession = ctx.context.session ?? (await getSessionFromCtx(ctx))
          const actorUserId = activeSession?.user?.id?.trim() ?? ''
          if (!actorUserId) {
            throw new APIError('UNAUTHORIZED', {
              code: 'UNAUTHORIZED',
              message: 'Authentication required to register an SSO provider.',
            })
          }
          const membership = await ctx.context.adapter.findOne<{ role?: unknown }>({
            model: 'member',
            where: [
              { field: 'organizationId', value: organizationId },
              { field: 'userId', value: actorUserId },
            ],
          })
          const memberRole = typeof membership?.role === 'string' ? membership.role.trim() : ''
          if (memberRole !== 'owner' && memberRole !== 'admin') {
            throw new APIError('FORBIDDEN', {
              code: 'FORBIDDEN',
              message:
                'Organization owner or admin role is required to register an SSO provider.',
            })
          }
        }
      }),
      after: createAuthMiddleware(async (ctx) => {
        const returned = ctx.context.returned

        // Defensive P0-1a guard: if a passwordless verification route ever produced a session
        // for a 2FA-enabled account, immediately delete the session and reject.
        if (PASSWORDLESS_EMAIL_SIGNIN_VERIFY_PATHS.has(ctx.path)) {
          const createdSession = ctx.context.newSession
          const createdUserRecord = createdSession?.user as Record<string, unknown> | undefined
          if (createdSession && createdUserRecord?.twoFactorEnabled === true) {
            try {
              await ctx.context.internalAdapter.deleteSession(createdSession.session.token)
            } catch {
              // Best-effort cleanup before rejecting.
            }
            try {
              ctx.context.setNewSession(null)
              deleteSessionCookie(ctx)
            } catch {
              // Best-effort cookie cleanup before rejecting.
            }
            throw new APIError('FORBIDDEN', {
              code: 'TWO_FACTOR_REQUIRED',
              message:
                'Two-factor authentication is required. Sign in with password + TOTP or a passkey.',
            })
          }
        }

        // Defensive P2 guard: if `/verify-email` auto-sign-in minted an unverified session for a
        // 2FA-enabled user, immediately revoke the new session and clear its cookie while still
        // allowing email verification (`emailVerified = true`) to succeed.
        if (ctx.path === '/verify-email') {
          const createdSession = ctx.context.newSession
          const createdUserRecord = createdSession?.user as Record<string, unknown> | undefined
          const createdSessionRecord = createdSession?.session as Record<string, unknown> | undefined
          if (
            createdSession &&
            createdUserRecord?.twoFactorEnabled === true &&
            createdSessionRecord?.mfaVerified !== true
          ) {
            try {
              await ctx.context.internalAdapter.deleteSession(createdSession.session.token)
            } catch {
              // Best-effort cleanup of auto-signed-in session.
            }
            try {
              ctx.context.setNewSession(null)
              deleteSessionCookie(ctx)
            } catch {
              // Best-effort cookie cleanup.
            }
          }
        }

        const isSsoCallback =
          ctx.path.startsWith('/sso/callback') ||
          ctx.path.includes('/callback/sso') ||
          ctx.path.startsWith('/sso/saml2/sp/acs')
        const isSsoRedirect =
          isSsoCallback && isAPIError(returned) && returned.statusCode === 302

        if (!isSsoRedirect && (isAPIError(returned) || returned instanceof Error)) {
          return
        }

        // Promote session.authMethod='sso' (and ssoProvider) after successful SAML/OIDC SSO callback.
        // CRITICAL SECURITY INVARIANT: On SSO callback paths, promote ONLY a freshly minted
        // `ctx.context.newSession?.session?.token` — NEVER fall back to an existing
        // `ctx.context.session?.session?.token` or `returnedRecord?.token`, so a signed-in
        // password user hitting an SSO ACS/callback URL cannot elevate their non-SSO session.
        if (isSsoCallback) {
          const newSsoSessionToken = ctx.context.newSession?.session?.token
          if (typeof newSsoSessionToken === 'string' && newSsoSessionToken.length > 0) {
            const paramsRecord =
              ctx.params && typeof ctx.params === 'object'
                ? (ctx.params as Record<string, unknown>)
                : null
            const paramProviderId =
              paramsRecord && typeof paramsRecord.providerId === 'string'
                ? paramsRecord.providerId.trim()
                : ''
            const pathTail = ctx.path.split('/').filter(Boolean).pop() ?? ''
            const providerId =
              paramProviderId ||
              (pathTail &&
              pathTail !== 'callback' &&
              pathTail !== 'sso' &&
              pathTail !== 'acs'
                ? pathTail
                : '')
            try {
              const sessionUpdate: Record<string, unknown> = {
                authMethod: 'sso',
                ...(providerId ? { ssoProvider: providerId } : {}),
              }
              await ctx.context.internalAdapter.updateSession(newSsoSessionToken, sessionUpdate)
            } catch {
              // Fail safe: never break SSO completion if session was already updated/rotated.
            }
          }
          return
        }

        const returnedRecord =
          returned && typeof returned === 'object' ? (returned as Record<string, unknown>) : null
        const activeSessionToken =
          ctx.context.newSession?.session?.token ??
          ctx.context.session?.session?.token ??
          (typeof returnedRecord?.token === 'string' && returnedRecord.token.length > 0
            ? returnedRecord.token
            : undefined)

        // Promote session.mfaVerified after successful TOTP, backup-code, or Passkey verification.
        // CRITICAL SECURITY INVARIANT: On `/passkey/verify-authentication`, promote ONLY the
        // freshly minted `ctx.context.newSession?.session?.token` — NEVER fall back to an existing
        // session token.
        if (ctx.path === '/passkey/verify-authentication') {
          const newPasskeySessionToken = ctx.context.newSession?.session?.token
          if (typeof newPasskeySessionToken === 'string' && newPasskeySessionToken.length > 0) {
            try {
              await ctx.context.internalAdapter.updateSession(newPasskeySessionToken, {
                mfaVerified: true,
                authMethod: 'passkey',
              })
            } catch {
              // Fail safe: never break auth completion if session was already updated/rotated.
            }
          }
          return
        }

        if (
          ctx.path === '/two-factor/verify-totp' ||
          ctx.path === '/two-factor/verify-backup-code'
        ) {
          if (activeSessionToken) {
            try {
              await ctx.context.internalAdapter.updateSession(activeSessionToken, {
                mfaVerified: true,
              })
            } catch {
              // Fail safe: never break auth completion if session was already updated/rotated.
            }
          }
          return
        }

        // P0-1: Immediately downgrade persisted SSO session posture when switching active org
        // to an organization that does not own a verified SSO provider matching `ssoProvider`.
        if (ctx.path === '/organization/set-active') {
          const activeSession =
            ctx.context.session ?? ctx.context.newSession ?? (await getSessionFromCtx(ctx))
          const sessionToken = activeSession?.session?.token
          if (typeof sessionToken === 'string' && sessionToken.length > 0) {
            try {
              const persistedSession = await ctx.context.adapter.findOne<Record<string, unknown>>({
                model: 'session',
                where: [{ field: 'token', value: sessionToken }],
              })
              if (persistedSession) {
                const currentAuthMethod = readOptionalStringClaim(persistedSession, 'authMethod')
                if (currentAuthMethod?.toLowerCase() === 'sso') {
                  const newOrgId =
                    readOptionalStringClaim(persistedSession, 'activeOrganizationId') ??
                    (returnedRecord ? readOptionalStringClaim(returnedRecord, 'id') : null)
                  const currentSsoProvider = readOptionalStringClaim(persistedSession, 'ssoProvider')
                  const isVerifiedForOrg = await verifyOrgBoundSsoProvider(
                    ctx.context.adapter,
                    newOrgId,
                    currentSsoProvider,
                  )
                  if (!isVerifiedForOrg) {
                    await ctx.context.internalAdapter.updateSession(sessionToken, {
                      authMethod: 'external_sso',
                      ssoProvider: null,
                    })
                  }
                }
              }
            } catch {
              // Fail safe: `/get-session` and `jwt.definePayload` also enforce org-bound SSO.
            }
          }
          return
        }

        // P0-1: Enforce org-bound verified SSO on `/get-session` so opaque Bearer session
        // introspection (Go `VerifySessionToken`) can NEVER observe stale cross-org `authMethod='sso'`.
        if (ctx.path === '/get-session') {
          const returnedSession =
            returnedRecord?.session &&
            typeof returnedRecord.session === 'object' &&
            !Array.isArray(returnedRecord.session)
              ? (returnedRecord.session as Record<string, unknown>)
              : null
          if (returnedSession) {
            const sessionAuthMethod = readOptionalStringClaim(returnedSession, 'authMethod')
            if (sessionAuthMethod?.toLowerCase() === 'sso') {
              const activeOrgId = readOptionalStringClaim(returnedSession, 'activeOrganizationId')
              const sessionSsoProvider = readOptionalStringClaim(returnedSession, 'ssoProvider')
              const isVerifiedForOrg = await verifyOrgBoundSsoProvider(
                ctx.context.adapter,
                activeOrgId,
                sessionSsoProvider,
              )
              if (!isVerifiedForOrg) {
                const downgradedSession = {
                  ...returnedSession,
                  authMethod: 'external_sso',
                  ssoProvider: null,
                }
                if (ctx.context.session?.session) {
                  ctx.context.session = {
                    ...ctx.context.session,
                    session: {
                      ...ctx.context.session.session,
                      authMethod: 'external_sso',
                      ssoProvider: null,
                    },
                  }
                }
                return {
                  ...returnedRecord,
                  session: downgradedSession,
                }
              }
            }
          }
          return
        }

        const bodyRecord =
          ctx.body && typeof ctx.body === 'object' ? (ctx.body as Record<string, unknown>) : null

        // Capture approving browser session posture (MFA, SSO, active org/team) in the shared
        // database `verification` table so any replica handling `/device/token` can atomically
        // consume and propagate it onto the newly minted RFC 8628 device session.
        if (ctx.path === '/device/approve') {
          const approvingSession = ctx.context.session ?? (await getSessionFromCtx(ctx))
          const approvingUserId = approvingSession?.user?.id?.trim() ?? ''
          if (approvingSession && approvingUserId) {
            const sessionRecord = approvingSession.session as Record<string, unknown>
            const rawAuthMethod = readOptionalStringClaim(sessionRecord, 'authMethod')
            const authMethod =
              rawAuthMethod && rawAuthMethod.toLowerCase() !== 'api_key' ? rawAuthMethod : 'email'
            const posture: PendingDeviceApprovalPosture = {
              userId: approvingUserId,
              mfaVerified: Boolean(sessionRecord.mfaVerified),
              authMethod,
              ssoProvider: readOptionalStringClaim(sessionRecord, 'ssoProvider'),
              activeOrganizationId: readOptionalStringClaim(sessionRecord, 'activeOrganizationId'),
              activeTeamId: readOptionalStringClaim(sessionRecord, 'activeTeamId'),
            }
            const rawUserCode = bodyRecord ? readOptionalStringClaim(bodyRecord, 'userCode') : null
            let matchedDeviceCode: string | null = null
            if (rawUserCode) {
              try {
                const candidateCodes = [rawUserCode]
                const normalizedUserCode = rawUserCode.replace(/[^a-zA-Z0-9]/g, '').toUpperCase()
                if (normalizedUserCode && normalizedUserCode !== rawUserCode) {
                  candidateCodes.push(normalizedUserCode)
                }
                for (const candidateCode of candidateCodes) {
                  const deviceRow = await ctx.context.adapter.findOne<{
                    deviceCode?: unknown
                    userId?: unknown
                  }>({
                    model: 'deviceCode',
                    where: [{ field: 'userCode', value: candidateCode }],
                  })
                  const rowDeviceCode =
                    typeof deviceRow?.deviceCode === 'string' ? deviceRow.deviceCode.trim() : ''
                  const rowUserId =
                    typeof deviceRow?.userId === 'string' ? deviceRow.userId.trim() : ''
                  if (rowDeviceCode && rowUserId === approvingUserId) {
                    matchedDeviceCode = rowDeviceCode
                    break
                  }
                }
              } catch {
                matchedDeviceCode = null
              }
            }
            if (matchedDeviceCode) {
              const identifier = `${DEVICE_POSTURE_IDENTIFIER_PREFIX}${matchedDeviceCode}`
              try {
                await ctx.context.internalAdapter.deleteVerificationByIdentifier(identifier)
              } catch {
                // Best-effort cleanup of any prior posture record for this device code.
              }
              try {
                await ctx.context.internalAdapter.createVerificationValue({
                  identifier,
                  value: JSON.stringify(posture),
                  expiresAt: new Date(Date.now() + DEVICE_APPROVAL_POSTURE_TTL_MS),
                })
              } catch {
                // Fail safe: never break device approval if posture persistence fails.
              }
            }
          }
          return
        }

        // Propagate the approving browser session's posture onto the newly minted RFC 8628 device
        // session by atomically consuming the shared DB `verification` entry.
        if (ctx.path === '/device/token') {
          const accessToken = returnedRecord
            ? readOptionalStringClaim(returnedRecord, 'access_token')
            : null
          if (!accessToken) {
            return
          }
          try {
            const mintedSession = await ctx.context.adapter.findOne<{
              id?: unknown
              userId?: unknown
              token?: unknown
            }>({
              model: 'session',
              where: [{ field: 'token', value: accessToken }],
            })
            const mintedUserId =
              typeof mintedSession?.userId === 'string' ? mintedSession.userId.trim() : ''
            if (!mintedUserId) {
              return
            }
            const rawDeviceCode = bodyRecord
              ? readOptionalStringClaim(bodyRecord, 'device_code')
              : null
            if (!rawDeviceCode) {
              return
            }
            const consumed = await ctx.context.internalAdapter.consumeVerificationValue(
              `${DEVICE_POSTURE_IDENTIFIER_PREFIX}${rawDeviceCode}`,
            )
            if (!consumed) {
              return
            }
            const expiresAtMs = new Date(consumed.expiresAt).getTime()
            if (!Number.isFinite(expiresAtMs) || expiresAtMs <= Date.now()) {
              return
            }
            const posture = parsePendingDeviceApprovalPosture(consumed.value)
            if (!posture || posture.userId !== mintedUserId) {
              return
            }

            let propagatedOrgId = posture.activeOrganizationId
            let propagatedTeamId = posture.activeTeamId
            if (propagatedOrgId) {
              const membership = await ctx.context.adapter.findOne<{ id?: unknown }>({
                model: 'member',
                where: [
                  { field: 'organizationId', value: propagatedOrgId },
                  { field: 'userId', value: mintedUserId },
                ],
              })
              if (!membership) {
                propagatedOrgId = null
                propagatedTeamId = null
              }
            }

            let propagatedAuthMethod = posture.authMethod
            let propagatedSsoProvider = posture.ssoProvider
            if (propagatedAuthMethod.toLowerCase() === 'sso') {
              const verifiedOrgSso = await verifyOrgBoundSsoProvider(
                ctx.context.adapter,
                propagatedOrgId,
                propagatedSsoProvider,
              )
              if (!verifiedOrgSso) {
                propagatedAuthMethod = 'external_sso'
                propagatedSsoProvider = null
              }
            }

            const sessionUpdate: Record<string, unknown> = {
              mfaVerified: posture.mfaVerified,
              authMethod: propagatedAuthMethod,
              ssoProvider: propagatedSsoProvider,
              ...(propagatedOrgId ? { activeOrganizationId: propagatedOrgId } : {}),
              ...(propagatedOrgId && propagatedTeamId ? { activeTeamId: propagatedTeamId } : {}),
            }
            await ctx.context.internalAdapter.updateSession(accessToken, sessionUpdate)
            if (ctx.context.newSession?.session?.token === accessToken) {
              ctx.context.setNewSession({
                user: ctx.context.newSession.user,
                session: {
                  ...ctx.context.newSession.session,
                  ...sessionUpdate,
                },
              })
            }
          } catch {
            // Fail safe: never break device token issuance if session update fails.
          }
          return
        }

        const sessionUserId = ctx.context.session?.user?.id
        const extractApiKeyId = (): string | null =>
          (bodyRecord ? readOptionalStringClaim(bodyRecord, 'keyId') : null) ??
          (bodyRecord ? readOptionalStringClaim(bodyRecord, 'id') : null) ??
          (returnedRecord ? readOptionalStringClaim(returnedRecord, 'id') : null)

        if (ctx.path === '/api-key/delete') {
          const apiKeyId = extractApiKeyId()
          await emitLifecycleEvent({
            type: 'apikey.revoked',
            ...(apiKeyId ? { api_key_id: apiKeyId } : {}),
            ...(typeof sessionUserId === 'string' && sessionUserId.length > 0
              ? { user_id: sessionUserId }
              : {}),
          })
          return
        }
        if (ctx.path === '/api-key/update' && bodyRecord) {
          if (bodyRecord.enabled === false) {
            const apiKeyId = extractApiKeyId()
            await emitLifecycleEvent({
              type: 'apikey.revoked',
              ...(apiKeyId ? { api_key_id: apiKeyId } : {}),
              ...(typeof sessionUserId === 'string' && sessionUserId.length > 0
                ? { user_id: sessionUserId }
                : {}),
            })
          }
        }
      }),
    },
    databaseHooks: {
      session: {
        delete: {
          after: async (session) => {
            const sessionRecord = session as Record<string, unknown>
            const sessionId =
              typeof session.id === 'string' && session.id.length > 0
                ? session.id
                : readOptionalStringClaim(sessionRecord, 'id')
            const userId =
              typeof session.userId === 'string' && session.userId.length > 0
                ? session.userId
                : readOptionalStringClaim(sessionRecord, 'userId')
            await emitLifecycleEvent({
              type: 'session.revoked',
              ...(sessionId ? { session_id: sessionId } : {}),
              ...(userId ? { user_id: userId } : {}),
            })
          },
        },
      },
      user: {
        update: {
          after: async (user) => {
            const userRecord = user as Record<string, unknown>
            if (userRecord.banned === true) {
              await emitLifecycleEvent({
                type: 'user.banned',
                user_id: user.id,
              })
            }
          },
        },
      },
      account: {
        update: {
          after: async (account, context) => {
            if (account && typeof account === 'object') {
              const accountRecord = account as Record<string, unknown>
              const providerId =
                typeof account.providerId === 'string'
                  ? account.providerId
                  : readOptionalStringClaim(accountRecord, 'providerId')
              const password =
                typeof account.password === 'string'
                  ? account.password
                  : readOptionalStringClaim(accountRecord, 'password')
              const userId =
                typeof account.userId === 'string' && account.userId.length > 0
                  ? account.userId
                  : readOptionalStringClaim(accountRecord, 'userId')
              if (providerId === 'credential' && password && password.length > 0 && userId) {
                await emitLifecycleEvent({
                  type: 'user.password_changed',
                  user_id: userId,
                })
              }
              return
            }
            // Better Auth's internalAdapter.updatePassword uses updateManyWithHooks, which
            // passes the updated row count to `account.update.after` on password-change routes.
            if (typeof account === 'number' && account > 0 && context) {
              const path = typeof context.path === 'string' ? context.path : ''
              const isPasswordMutation =
                path.includes('change-password') || path.includes('set-password')
              const sessionUserId = context.context?.session?.user?.id
              if (isPasswordMutation && typeof sessionUserId === 'string' && sessionUserId.length > 0) {
                await emitLifecycleEvent({
                  type: 'user.password_changed',
                  user_id: sessionUserId,
                })
              }
            }
          },
        },
      },
    },
    plugins: [
      // 1. Passwordless Email Magic Link
      magicLink({
        expiresIn: 60 * 10,
        sendMagicLink: async ({ email, url, token }) => {
          await emailTransport.sendMagicLink({ email, url, token })
        },
      }),
      // 2. 6-Digit Email OTP
      emailOTP({
        otpLength: 6,
        expiresIn: 60 * 5,
        sendVerificationOTP: async ({ email, otp, type }) => {
          await emailTransport.sendVerificationOTP({ email, otp, type })
        },
      }),
      // 3. Two-Factor Authentication (TOTP + Backup Codes + Trusted Devices)
      twoFactor({
        issuer: 'Dante for Creators',
        totpOptions: {
          digits: 6,
          period: 30,
        },
        backupCodeOptions: {
          amount: 10,
          length: 10,
        },
        trustDeviceMaxAge: 60 * 60 * 24 * 30,
        allowPasswordless: true,
      }),
      // 4. WebAuthn Passkeys (Touch ID / Face ID / YubiKey)
      passkey({
        rpID: baseHostname,
        rpName: 'Dante for Creators',
        origin: baseOrigin,
        authenticatorSelection: {
          residentKey: 'preferred',
          userVerification: 'required',
        },
      }),
      // 5. Organizations, Teams & Custom Least-Privilege Studio RBAC
      organization({
        ac: danteAccessControl,
        roles: danteRoles,
        creatorRole: 'owner',
        requireEmailVerificationOnInvitation: true,
        teams: {
          enabled: true,
          maximumTeams: 20,
          allowRemovingAllTeams: false,
        },
        allowUserToCreateOrganization: true,
        membershipLimit: 250,
        organizationHooks: {
          beforeCreateOrganization: async ({ organization: org }) => {
            const orgRecord = org as Record<string, unknown>
            const slug = readOptionalStringClaim(orgRecord, 'slug')
            markCreatingOrgSlug(slug)
            return undefined
          },
          afterCreateOrganization: async ({ organization: org, user }) => {
            const orgRecord = org as Record<string, unknown>
            const userRecord = user as Record<string, unknown>
            const orgId = readOptionalStringClaim(orgRecord, 'id')
            const userId = readOptionalStringClaim(userRecord, 'id')
            const orgSlug = readOptionalStringClaim(orgRecord, 'slug')
            releaseCreatingOrgSlug(orgSlug)
            if (!orgId || !userId) {
              if (orgId) pendingOrgMemberEvents.delete(orgId)
              return
            }
            const orgName = readOptionalStringClaim(orgRecord, 'name')
            const email = readOptionalStringClaim(userRecord, 'email')
            const displayName = readOptionalStringClaim(userRecord, 'name')
            const bufferedMembers = pendingOrgMemberEvents.get(orgId)?.events ?? []
            pendingOrgMemberEvents.delete(orgId)
            await emitLifecycleEvent({
              type: 'organization.created',
              org_id: orgId,
              ...(orgName ? { org_name: orgName } : {}),
              ...(orgSlug ? { org_slug: orgSlug } : {}),
              user_id: userId,
              ...(email ? { email } : {}),
              ...(displayName ? { display_name: displayName } : {}),
              role: 'owner',
            })
            for (const memberEvent of bufferedMembers) {
              await emitLifecycleEvent(memberEvent)
            }
          },
          afterAddMember: async ({ member, user, organization: org }) => {
            const memberRecord = member as Record<string, unknown>
            const userRecord = user as Record<string, unknown>
            const orgRecord = org as Record<string, unknown>
            const orgId =
              readOptionalStringClaim(memberRecord, 'organizationId') ??
              readOptionalStringClaim(orgRecord, 'id')
            const userId =
              readOptionalStringClaim(memberRecord, 'userId') ??
              readOptionalStringClaim(userRecord, 'id')
            if (!orgId || !userId) return
            const email = readOptionalStringClaim(userRecord, 'email')
            const displayName = readOptionalStringClaim(userRecord, 'name')
            const memberEvent: BetterAuthLifecycleEventInput = {
              type: 'member.added',
              org_id: orgId,
              user_id: userId,
              ...(email ? { email } : {}),
              ...(displayName ? { display_name: displayName } : {}),
              role: readOptionalStringClaim(memberRecord, 'role') ?? 'editor',
            }
            const orgSlug = readOptionalStringClaim(orgRecord, 'slug')
            if (isCreatingOrgSlug(orgSlug)) {
              const existingBuffer = pendingOrgMemberEvents.get(orgId)
              if (existingBuffer) {
                existingBuffer.events.push(memberEvent)
              } else {
                pendingOrgMemberEvents.set(orgId, {
                  createdAt: Date.now(),
                  events: [memberEvent],
                })
              }
              return
            }
            await emitLifecycleEvent(memberEvent)
          },
          afterAcceptInvitation: async ({ member, user, organization: org }) => {
            const memberRecord = member as Record<string, unknown>
            const userRecord = user as Record<string, unknown>
            const orgRecord = org as Record<string, unknown>
            const orgId =
              readOptionalStringClaim(memberRecord, 'organizationId') ??
              readOptionalStringClaim(orgRecord, 'id')
            const userId =
              readOptionalStringClaim(memberRecord, 'userId') ??
              readOptionalStringClaim(userRecord, 'id')
            if (!orgId || !userId) return
            const email = readOptionalStringClaim(userRecord, 'email')
            const displayName = readOptionalStringClaim(userRecord, 'name')
            await emitLifecycleEvent({
              type: 'member.added',
              org_id: orgId,
              user_id: userId,
              ...(email ? { email } : {}),
              ...(displayName ? { display_name: displayName } : {}),
              role: readOptionalStringClaim(memberRecord, 'role') ?? 'editor',
            })
          },
          afterRemoveMember: async ({ member, user, organization: org }) => {
            const memberRecord = member as Record<string, unknown>
            const userRecord = user as Record<string, unknown>
            const orgRecord = org as Record<string, unknown>
            const userId =
              readOptionalStringClaim(memberRecord, 'userId') ??
              readOptionalStringClaim(userRecord, 'id')
            const orgId =
              readOptionalStringClaim(memberRecord, 'organizationId') ??
              readOptionalStringClaim(orgRecord, 'id')
            if (userId && orgId && resolveAuthContext) {
              try {
                const authCtx = await resolveAuthContext()
                await authCtx.adapter.updateMany({
                  model: 'session',
                  where: [
                    { field: 'userId', value: userId },
                    { field: 'activeOrganizationId', value: orgId },
                  ],
                  update: {
                    activeOrganizationId: null,
                    activeTeamId: null,
                  },
                })
              } catch {
                // Fail safe: definePayload also verifies live membership before minting org_id.
              }
            }
            await emitLifecycleEvent({
              type: 'member.removed',
              ...(userId ? { user_id: userId } : {}),
              ...(orgId ? { org_id: orgId } : {}),
            })
          },
          afterDeleteOrganization: async ({ organization: org, user }) => {
            const orgRecord = org as Record<string, unknown>
            const userRecord = user as Record<string, unknown>
            const orgId = readOptionalStringClaim(orgRecord, 'id')
            const actorId = readOptionalStringClaim(userRecord, 'id') ?? 'system'
            if (!orgId) return

            // P1-2a: Decommission all SCIM managed connections & revoke active credentials for the deleted org.
            try {
              const listed = await authInstance.api.listSCIMManagedConnections({
                body: { provisioningDomainId: orgId },
              })
              for (const conn of listed.connections) {
                if (conn.status === 'decommissioned') continue
                try {
                  await authInstance.api.decommissionSCIMManagedConnection({
                    body: {
                      connectionId: conn.connectionId,
                      provisioningDomainId: orgId,
                      actorId,
                    },
                  })
                } catch {
                  try {
                    const details = await authInstance.api.getSCIMManagedConnection({
                      body: {
                        connectionId: conn.connectionId,
                        provisioningDomainId: orgId,
                      },
                    })
                    for (const cred of details.credentials) {
                      if (cred.status === 'active') {
                        await authInstance.api
                          .revokeSCIMManagedCredential({
                            body: {
                              connectionId: conn.connectionId,
                              provisioningDomainId: orgId,
                              credentialId: cred.credentialId,
                              actorId,
                            },
                          })
                          .catch(() => {})
                      }
                    }
                  } catch {
                    // Best-effort SCIM cleanup on org deletion.
                  }
                }
              }
            } catch {
              // Fail safe: never block org deletion if SCIM catalog is unavailable.
            }

            // P1-2b: Delete all org-scoped API keys whose persisted metadata binds them to this orgId.
            if (resolveAuthContext) {
              try {
                const authCtx = await resolveAuthContext()
                const allKeys = await authCtx.adapter.findMany<{
                  id?: unknown
                  userId?: unknown
                  metadata?: unknown
                }>({
                  model: 'apikey',
                  limit: 10_000,
                })
                for (const keyRow of allKeys) {
                  const rawMeta = keyRow.metadata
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
                  const binding =
                    metaObj?._danteOrgScoped &&
                    typeof metaObj._danteOrgScoped === 'object' &&
                    !Array.isArray(metaObj._danteOrgScoped)
                      ? (metaObj._danteOrgScoped as Record<string, unknown>)
                      : null
                  const boundOrgId =
                    typeof binding?.orgId === 'string' ? binding.orgId.trim() : ''
                  const keyId = typeof keyRow.id === 'string' ? keyRow.id : ''
                  if (boundOrgId === orgId && keyId) {
                    await authCtx.adapter.delete({
                      model: 'apikey',
                      where: [{ field: 'id', value: keyId }],
                    })
                    const keyUserId =
                      typeof keyRow.userId === 'string' && keyRow.userId.length > 0
                        ? keyRow.userId
                        : undefined
                    await emitLifecycleEvent({
                      type: 'apikey.revoked',
                      api_key_id: keyId,
                      org_id: orgId,
                      ...(keyUserId ? { user_id: keyUserId } : {}),
                    })
                  }
                }
              } catch {
                // Fail safe: internal API key verify also rejects keys when org membership is gone.
              }
            }
          },
          afterUpdateMemberRole: async ({ member, user, organization: org }) => {
            const memberRecord = member as Record<string, unknown>
            const userRecord = user as Record<string, unknown>
            const orgRecord = org as Record<string, unknown>
            const userId =
              readOptionalStringClaim(memberRecord, 'userId') ??
              readOptionalStringClaim(userRecord, 'id')
            const orgId =
              readOptionalStringClaim(memberRecord, 'organizationId') ??
              readOptionalStringClaim(orgRecord, 'id')
            const updatedRole = readOptionalStringClaim(memberRecord, 'role')
            await emitLifecycleEvent({
              type: 'member.role_updated',
              ...(userId ? { user_id: userId } : {}),
              ...(orgId ? { org_id: orgId } : {}),
              ...(updatedRole ? { role: updatedRole } : {}),
            })
          },
          afterRemoveTeamMember: async ({ teamMember, team, user, organization: org }) => {
            const teamMemberRecord = teamMember as Record<string, unknown>
            const teamRecord = team as Record<string, unknown>
            const userRecord = user as Record<string, unknown>
            const orgRecord = org as Record<string, unknown>
            const userId =
              readOptionalStringClaim(teamMemberRecord, 'userId') ??
              readOptionalStringClaim(userRecord, 'id')
            const orgId =
              readOptionalStringClaim(teamRecord, 'organizationId') ??
              readOptionalStringClaim(orgRecord, 'id')
            const teamId =
              readOptionalStringClaim(teamMemberRecord, 'teamId') ??
              readOptionalStringClaim(teamRecord, 'id')
            await emitLifecycleEvent({
              type: 'team.member_removed',
              ...(userId ? { user_id: userId } : {}),
              ...(orgId ? { org_id: orgId } : {}),
              ...(teamId ? { team_id: teamId } : {}),
            })
          },
        },
        sendInvitationEmail: async (data) => {
          await emailTransport.sendOrganizationInvitation({
            id: data.id,
            email: data.email,
            role: data.role,
            organizationId: data.organization.id,
            organizationName: data.organization.name,
            inviterEmail: data.inviter.user.email,
          })
        },
      }),
      // 6. Enterprise SAML 2.0 & OIDC SSO with Domain Verification & Org Provisioning
      sso({
        domainVerification: {
          enabled: true,
          tokenPrefix: 'dante-sso-verify',
        },
        // P0-2b: Strictly bind IdP-asserted email domains to the SSO provider's verified domain
        // inside the native SSO transaction BEFORE any new user or account link is created.
        resolveUser: async (input, { database: txDb }) => {
          const providerRecord = await txDb.findOne<{
            domain?: unknown
            domainVerified?: unknown
            organizationId?: unknown
          }>({
            model: 'ssoProvider',
            where:
              input.providerReference.source.type === 'persisted'
                ? [{ field: 'id', value: input.providerReference.source.recordId }]
                : [{ field: 'providerId', value: input.providerId }],
          })
          const providerOrgId =
            typeof providerRecord?.organizationId === 'string'
              ? providerRecord.organizationId.trim()
              : ''
          const providerDomain =
            typeof providerRecord?.domain === 'string' ? providerRecord.domain.trim() : ''
          const assertedEmail =
            typeof input.providerUser?.email === 'string' ? input.providerUser.email : ''

          if (
            !providerRecord ||
            !providerOrgId ||
            !isDomainVerifiedFlag(providerRecord.domainVerified) ||
            !doesEmailMatchSsoProviderDomain(assertedEmail, providerDomain)
          ) {
            return {
              action: 'reject',
              code: 'SSO_EMAIL_DOMAIN_MISMATCH',
              message:
                'SSO identity email domain does not match this organization’s verified SSO domain.',
            }
          }
          return { action: 'continue' }
        },
        organizationProvisioning: {
          disabled: false,
          // Better Auth SSO's TS type hardcodes 'member' | 'admin', while runtime
          // provisioning passes the string directly to our custom danteRoles catalog.
          defaultRole: 'editor' as unknown as 'member',
        },
        saml: {
          enableInResponseToValidation: true,
          allowIdpInitiated: false,
        },
      }),
      // 7. Enterprise SCIM 2.0 Directory Sync
      scim({
        connections: options?.scimConnections ?? [],
        managedConnections: {
          credentialHashSecret: scimSecret,
          maxActiveCredentials: 5,
          lastUsedWriteIntervalSeconds: 300,
        },
        // P1-2c: Remove org membership, clear active org sessions, and emit scim.user_deprovisioned
        // whenever SCIM deactivates or deletes a user in a provisioning domain (organizationId).
        projection: {
          reconcileUser: async (input, { database: txDb }) => {
            const orgId = input.provisioningDomainId?.trim()
            const userId = input.userId?.trim()
            if (!orgId || !userId) return
            if (!input.active) {
              await txDb.deleteMany({
                model: 'member',
                where: [
                  { field: 'organizationId', value: orgId },
                  { field: 'userId', value: userId },
                ],
              })
              await txDb.updateMany({
                model: 'session',
                where: [
                  { field: 'userId', value: userId },
                  { field: 'activeOrganizationId', value: orgId },
                ],
                update: {
                  activeOrganizationId: null,
                  activeTeamId: null,
                },
              })
              await emitLifecycleEvent({
                type: 'scim.user_deprovisioned',
                user_id: userId,
                org_id: orgId,
              })
            }
          },
        },
      }),
      // 8. Asymmetric ES256/EdDSA JWTs + /api/auth/jwks for Go backend verification
      jwt({
        jwks: {
          keyPairConfig: { alg: 'ES256' },
          keyPairConfigs: [{ alg: 'EdDSA', crv: 'Ed25519' }],
        },
        jwt: {
          issuer: baseOrigin,
          audience: 'dante-api',
          expirationTime: '15m',
          definePayload: async ({ user, session }) => {
            const userRecord = user as Record<string, unknown>
            const sessionRecord = session as Record<string, unknown>
            const candidateOrgId =
              readOptionalStringClaim(sessionRecord, 'activeOrganizationId') ??
              readOptionalStringClaim(userRecord, 'defaultOrganizationId')
            let effectiveOrgId: string | null = null
            let teamId: string | null = null
            let role: string
            let authCtx: AuthMemberLookupContext | null = null

            if (candidateOrgId) {
              let resolvedOrgRole: string | null = null
              try {
                if (resolveAuthContext) {
                  authCtx = await resolveAuthContext()
                  const membership = await authCtx.adapter.findOne<{ role?: unknown }>({
                    model: 'member',
                    where: [
                      { field: 'organizationId', value: candidateOrgId },
                      { field: 'userId', value: user.id },
                    ],
                  })
                  if (membership) {
                    effectiveOrgId = candidateOrgId
                    teamId = readOptionalStringClaim(sessionRecord, 'activeTeamId')
                    const memberRole =
                      typeof membership.role === 'string' ? membership.role.trim() : null
                    resolvedOrgRole =
                      memberRole && isDanteRoleName(memberRole) ? memberRole : 'editor'
                  }
                }
              } catch {
                effectiveOrgId = null
                teamId = null
                resolvedOrgRole = null
              }

              // P1-3: Never mint org_id in JWT without confirmed live membership.
              if (effectiveOrgId && resolvedOrgRole) {
                role = resolvedOrgRole
              } else {
                const rawUserRole = readOptionalStringClaim(userRecord, 'role')
                role = rawUserRole && isDanteRoleName(rawUserRole) ? rawUserRole : 'creator'
              }
            } else {
              const rawUserRole = readOptionalStringClaim(userRecord, 'role')
              role = rawUserRole && isDanteRoleName(rawUserRole) ? rawUserRole : 'creator'
            }

            const planTier = readOptionalStringClaim(userRecord, 'planTier') ?? 'free'
            const workspaceId = effectiveOrgId
              ? (readOptionalStringClaim(sessionRecord, 'workspaceId') ??
                  readOptionalStringClaim(userRecord, 'workspaceId') ??
                  effectiveOrgId)
              : `personal:${user.id}`
            const enforceLocalOnlyNda = readOptionalBooleanClaim(
              sessionRecord,
              'enforceLocalOnlyNda',
              readOptionalBooleanClaim(userRecord, 'enforceLocalOnlyNda', false),
            )
            const allowHostedAi = readOptionalBooleanClaim(
              sessionRecord,
              'allowHostedAi',
              readOptionalBooleanClaim(userRecord, 'allowHostedAi', true),
            )
            const sessionId =
              typeof session.id === 'string' && session.id.length > 0
                ? session.id
                : readOptionalStringClaim(sessionRecord, 'id')
            const emailVerified = Boolean(user.emailVerified)
            // Compute mfa_verified strictly from session-level verification (never user enrollment).
            const mfaVerified = Boolean(sessionRecord.mfaVerified)
            const rawAuthMethod = readOptionalStringClaim(sessionRecord, 'authMethod')
            let authMethod =
              rawAuthMethod && rawAuthMethod.toLowerCase() !== 'api_key' ? rawAuthMethod : 'email'
            let ssoProvider = readOptionalStringClaim(sessionRecord, 'ssoProvider')

            // P0-1/P0-3: Bind auth_method='sso' strictly to the active org's verified SSO provider.
            if (effectiveOrgId && authMethod.toLowerCase() === 'sso') {
              const lookupCtx = authCtx ?? (resolveAuthContext ? await resolveAuthContext() : null)
              const matchedVerifiedOrgSso = await verifyOrgBoundSsoProvider(
                lookupCtx?.adapter,
                effectiveOrgId,
                ssoProvider,
              )
              if (!matchedVerifiedOrgSso) {
                authMethod = 'external_sso'
                ssoProvider = null
              }
            }

            return {
              sub: user.id,
              sid: sessionId,
              jti: crypto.randomUUID(),
              email: user.email,
              email_verified: emailVerified,
              mfa_verified: mfaVerified,
              auth_method: authMethod,
              ...(ssoProvider ? { sso_provider: ssoProvider } : {}),
              org_id: effectiveOrgId,
              team_id: teamId,
              workspace_id: workspaceId,
              role,
              plan_tier: planTier,
              enforce_local_only_nda: enforceLocalOnlyNda,
              allow_hosted_ai: allowHostedAi,
            }
          },
        },
      }),
      // 9. Bearer Token Auth for macOS/iOS native apps & CLI
      bearer(),
      // 10. Scoped API Keys for OBS, Stream Deck & CLI automation
      apiKey({
        defaultPrefix: 'dante_',
        defaultKeyLength: 48,
        enableMetadata: false,
        requireName: true,
        keyExpiration: {
          defaultExpiresIn: 60 * 60 * 24 * 90,
          minExpiresIn: 1,
          maxExpiresIn: 365,
        },
        rateLimit: {
          enabled: true,
          timeWindow: 60_000,
          maxRequests: 120,
        },
      }),
      // 11. RFC 8628 Device Authorization Flow for macOS/iOS native sign-in
      deviceAuthorization({
        expiresIn: '15m',
        interval: '5s',
        userCodeLength: 6,
        verificationUri: `${baseOrigin}/app/security`,
        validateClient: (clientId) => ALLOWED_DEVICE_CLIENTS.has(clientId),
      }),
      // 12. Multi-Session switching for agency producers
      multiSession({
        maximumSessions: 5,
      }),
      // 13. Platform Support Admin (impersonation, session revocation)
      admin({
        defaultRole: 'user',
        adminRoles: ['admin'],
        impersonationSessionDuration: 60 * 60,
      }),
      // 14. Compromised password breach protection (HIBP k-anonymity)
      haveIBeenPwned({
        enabled: options?.enableBreachCheck ?? true,
        customPasswordCompromisedMessage:
          'This password appears in a known data breach. Please choose a stronger, unique password.',
      }),
      // 15. Short-lived cross-surface handoff tokens
      oneTimeToken({
        expiresIn: 3,
        storeToken: 'hashed',
      }),
      // 16. Remembers last login method badge (Apple / Passkey / Magic Link / SSO)
      lastLoginMethod({
        cookieName: 'dante.last_login_method',
        storeInDatabase: false,
      }),
      // 17. Auto-generated Better Auth OpenAPI schema
      openAPI({
        path: '/reference',
        disableDefaultReference: isProd,
      }),
      // 18. TanStack Start cookie propagation — MUST remain the final plugin!
      tanstackStartCookies(),
    ],
  })

  resolveAuthContext = () => authInstance.$context
  return authInstance
}

export type DanteAuth = ReturnType<typeof createDanteAuth>

let cachedDanteAuth: DanteAuth | null = null

export function getDanteAuth(): DanteAuth {
  if (!cachedDanteAuth) {
    cachedDanteAuth = createDanteAuth()
  }
  return cachedDanteAuth
}

export function resetDanteAuthSingleton(): void {
  cachedDanteAuth = null
}
