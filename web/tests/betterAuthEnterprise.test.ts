// @vitest-environment node
import { createHmac } from 'node:crypto'
import { readdirSync, readFileSync, statSync } from 'node:fs'
import { join, relative } from 'node:path'
import { APIError } from 'better-auth/api'
import { describe, expect, it, vi } from 'vitest'
import { AUTH_CLIENT_PLUGIN_IDS, createDanteAuthClient } from '../src/lib/authClient'
import { handleAuthRouteRequest } from '../src/routes/api.auth.$'
import { Route as AiGenerateRoute } from '../src/routes/api.v1.ai.generate'
import { Route as AiImageRoute } from '../src/routes/api.v1.ai.image'
import { Route as AiStatusRoute } from '../src/routes/api.v1.ai.status'
import { Route as DirectorRoomRoute } from '../src/routes/api.v1.director.$roomId'
import { Route as ReviewsTokenRoute } from '../src/routes/api.v1.reviews.$token'
import { isSafeAuthRedirectUrl } from '../src/routes/app'
import { buildSafeAppTarget } from '../src/routes/apps'
import { buildAppsRedirectLocation } from '../src/routes/apps.$'
import { parseDirectorSnapshot } from '../src/routes/director.$roomId'
import { normalizeHandoff, sanitizeHandoffDownloadUrl } from '../src/routes/handoff.$token'
import {
  DEFAULT_GO_API_ORIGIN,
  hasBetterAuthSessionCookie,
  MAX_AUTH_BODY_BYTES,
  MAX_GO_API_BODY_BYTES,
  parseValidatedGoApiOrigin,
  proxyBetterAuthRequest,
  proxyDirectorRoomRequest,
  proxyGoApiRequest,
  resolveGoApiOrigin,
} from '../src/server/apiProxy'
import {
  BETTER_AUTH_ENABLED_FEATURES,
  createDanteAuth,
  type DeleteAccountDeliveryPayload,
  type EmailOTPDeliveryPayload,
  type MagicLinkDeliveryPayload,
  type OrganizationInvitationEmailPayload,
  type PasswordResetEmailPayload,
  type VerificationEmailPayload,
} from '../src/server/auth'
import {
  createResendEmailTransport,
  DEFAULT_DANTE_EMAIL_FROM,
  RESEND_API_URL,
} from '../src/server/authEmail'
import {
  AUTH_EVENT_SIGNATURE_HEADER,
  type BetterAuthLifecycleEvent,
  createBetterAuthLifecycleEvent,
  emitBetterAuthLifecycleEvent,
  signAuthEventPayload,
  verifyAuthEventSignature,
} from '../src/server/authEvents'
import {
  authorizeDanteRole,
  danteRoles,
  isDanteRoleName,
} from '../src/server/authPermissions'
import {
  type AdvisoryLockClient,
  type AdvisoryLockPool,
  API_KEY_CREATE_ORG_SCOPED_PATH,
  handleCreateOrgScopedApiKey,
  handleInternalApiKeyVerify,
  handleScimGenerateToken,
  INTERNAL_SERVICE_SECRET_HEADER,
  type InternalApiKeyVerifyResponse,
  type OrgScopedApiKeyCreateResponse,
  resetCustomEndpointRateLimiter,
  runBetterAuthMigrations,
  SCIM_GENERATE_TOKEN_PATH,
  type ScimGenerateTokenResponse,
  serializeScimOrgMutation,
  startDanteAuthServer,
} from '../src/server/authServerEntry'

const TEST_BASE_URL = 'http://localhost:4173'
const TEST_AUTH_SECRET = 'test-better-auth-secret-minimum-32-characters-long'
const TEST_SCIM_SECRET = 'test-scim-hmac-credential-secret-minimum-32-chars'

function extractCookieHeader(response: Response): string {
  const rawHeaders = response.headers as Headers & { getSetCookie?: () => string[] }
  const setCookies =
    typeof rawHeaders.getSetCookie === 'function'
      ? rawHeaders.getSetCookie()
      : (response.headers.get('set-cookie') ?? '').split(/,(?=\s*[^;=]+=[^;]+)/)

  return setCookies
    .map((cookie) => cookie.split(';')[0]?.trim() ?? '')
    .filter((pair) => pair.length > 0 && pair.includes('='))
    .join('; ')
}

function createTestAuth(overrides?: Parameters<typeof createDanteAuth>[0]) {
  return createDanteAuth({
    baseURL: TEST_BASE_URL,
    secret: TEST_AUTH_SECRET,
    scimCredentialHashSecret: TEST_SCIM_SECRET,
    memoryDb: {},
    enableBreachCheck: false,
    enableRateLimit: false,
    ...overrides,
  })
}

describe('Better Auth 1.7.30 Enterprise Stack', () => {
  it('registers all 18 enterprise & creator plugins with tanstackStartCookies last', () => {
    const auth = createTestAuth()
    const pluginIds = (auth.options.plugins ?? []).map((plugin) => plugin.id)

    expect(BETTER_AUTH_ENABLED_FEATURES).toHaveLength(18)
    expect(pluginIds).toHaveLength(18)

    const expectedPluginIds = BETTER_AUTH_ENABLED_FEATURES.map((feature) => feature.pluginId)
    expect(pluginIds).toEqual(expectedPluginIds)
    expect(pluginIds[pluginIds.length - 1]).toBe('tanstack-start-cookies')

    expect(auth.options.emailAndPassword?.enabled).toBe(true)
    expect(auth.options.socialProviders?.apple).toBeDefined()
    expect(auth.options.socialProviders?.google).toBeDefined()
    expect(auth.options.socialProviders?.github).toBeDefined()
  })

  it('enforces least-privilege RBAC across owner, admin, creator, and editor roles', () => {
    expect(Object.keys(danteRoles)).toEqual(['owner', 'admin', 'creator', 'editor'])
    expect(isDanteRoleName('owner')).toBe(true)
    expect(isDanteRoleName('editor')).toBe(true)
    expect(isDanteRoleName('guest')).toBe(false)

    // Owner: unrestricted studio & enterprise governance including billing refund and org delete
    expect(authorizeDanteRole('owner', { organization: ['delete'] })).toBe(true)
    expect(authorizeDanteRole('owner', { billing: ['read', 'manage', 'refund'] })).toBe(true)
    expect(authorizeDanteRole('owner', { sso: ['manage'], scim: ['manage'] })).toBe(true)
    expect(authorizeDanteRole('owner', { ndaPolicy: ['manage'], auditLog: ['read'] })).toBe(true)
    expect(authorizeDanteRole('owner', { brandKit: ['manage'] })).toBe(true)

    // Admin: manages enterprise & billing, but CANNOT delete org or issue refunds
    expect(authorizeDanteRole('admin', { billing: ['read', 'manage'] })).toBe(true)
    expect(authorizeDanteRole('admin', { billing: ['refund'] })).toBe(false)
    expect(authorizeDanteRole('admin', { organization: ['update'] })).toBe(true)
    expect(authorizeDanteRole('admin', { organization: ['delete'] })).toBe(false)
    expect(authorizeDanteRole('admin', { sso: ['manage'], scim: ['manage'] })).toBe(true)
    expect(authorizeDanteRole('admin', { auditLog: ['read'], ndaPolicy: ['manage'] })).toBe(true)
    expect(authorizeDanteRole('admin', { approval: ['create', 'lock', 'revoke'] })).toBe(true)

    // Creator: full scripts, lock approvals, host/direct live sessions, read billing; no enterprise admin
    expect(authorizeDanteRole('creator', { script: ['create', 'read', 'update', 'delete', 'export'] })).toBe(true)
    expect(authorizeDanteRole('creator', { approval: ['create', 'lock'] })).toBe(true)
    expect(authorizeDanteRole('creator', { approval: ['revoke'] })).toBe(false)
    expect(authorizeDanteRole('creator', { director: ['host', 'direct', 'cue'] })).toBe(true)
    expect(authorizeDanteRole('creator', { billing: ['read'] })).toBe(true)
    expect(authorizeDanteRole('creator', { billing: ['manage'] })).toBe(false)
    expect(authorizeDanteRole('creator', { brandKit: ['manage'] })).toBe(false)
    expect(authorizeDanteRole('creator', { sso: ['manage'] })).toBe(false)
    expect(authorizeDanteRole('creator', { scim: ['manage'] })).toBe(false)
    expect(authorizeDanteRole('creator', { auditLog: ['read'] })).toBe(false)

    // Editor: least privilege — draft/export scripts, request approvals, cue director only
    expect(authorizeDanteRole('editor', { script: ['create', 'read', 'update', 'export'] })).toBe(true)
    expect(authorizeDanteRole('editor', { script: ['delete'] })).toBe(false)
    expect(authorizeDanteRole('editor', { approval: ['create'] })).toBe(true)
    expect(authorizeDanteRole('editor', { approval: ['lock'] })).toBe(false)
    expect(authorizeDanteRole('editor', { approval: ['revoke'] })).toBe(false)
    expect(authorizeDanteRole('editor', { director: ['cue'] })).toBe(true)
    expect(authorizeDanteRole('editor', { director: ['host'] })).toBe(false)
    expect(authorizeDanteRole('editor', { director: ['direct'] })).toBe(false)
    expect(authorizeDanteRole('editor', { billing: ['read'] })).toBe(false)
    expect(authorizeDanteRole('editor', { sso: ['manage'] })).toBe(false)
  })

  it('serves /api/auth/ok and /api/auth/jwks with X-Content-Type-Options: nosniff', async () => {
    const auth = createTestAuth()

    const okRes = await handleAuthRouteRequest(
      new Request(`${TEST_BASE_URL}/api/auth/ok`, { method: 'GET' }),
      auth,
    )
    expect(okRes.status).toBe(200)
    expect(okRes.headers.get('X-Content-Type-Options')).toBe('nosniff')
    const okJson = (await okRes.json()) as { ok?: boolean }
    expect(okJson.ok).toBe(true)

    const jwksRes = await handleAuthRouteRequest(
      new Request(`${TEST_BASE_URL}/api/auth/jwks`, { method: 'GET' }),
      auth,
    )
    expect(jwksRes.status).toBe(200)
    expect(jwksRes.headers.get('X-Content-Type-Options')).toBe('nosniff')
    const jwksJson = (await jwksRes.json()) as { keys?: unknown[] }
    expect(Array.isArray(jwksJson.keys)).toBe(true)
  })

  it('handles email+password signup, signin, JWT minting, magic link trigger, and organization creation', async () => {
    const sentMagicLinks: MagicLinkDeliveryPayload[] = []
    const auth = createTestAuth({
      emailTransport: {
        sendMagicLink: (payload) => {
          sentMagicLinks.push(payload)
        },
      },
    })

    // 1. Email + password sign-up
    const signUpRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/sign-up/email`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
        },
        body: JSON.stringify({
          name: 'Ada Creator',
          email: 'ada@usedante.app',
          password: 'SuperSecureStudioPassword!2026',
        }),
      }),
    )
    expect(signUpRes.status).toBe(200)
    const signUpBody = (await signUpRes.json()) as { user?: { email?: string; id?: string } }
    expect(signUpBody.user?.email).toBe('ada@usedante.app')
    expect(signUpBody.user?.id).toBeTruthy()

    // 2. Email + password sign-in
    const signInRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/sign-in/email`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
        },
        body: JSON.stringify({
          email: 'ada@usedante.app',
          password: 'SuperSecureStudioPassword!2026',
        }),
      }),
    )
    expect(signInRes.status).toBe(200)
    const cookieHeader = extractCookieHeader(signInRes)
    expect(cookieHeader).toContain('better-auth.session_token=')

    // 3. Organization creation under authenticated creator session
    const createOrgRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/organization/create`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          Cookie: cookieHeader,
        },
        body: JSON.stringify({
          name: 'Playbook Studio',
          slug: 'playbook-studio',
        }),
      }),
    )
    expect(createOrgRes.status).toBe(200)
    const orgBody = (await createOrgRes.json()) as {
      id?: string
      slug?: string
      members?: Array<{ role?: string }>
    }
    expect(orgBody.id).toBeTruthy()
    expect(orgBody.slug).toBe('playbook-studio')
    expect(orgBody.members?.[0]?.role).toBe('owner')

    // 4. Mint Better Auth JWT with custom Dante claims & verify JWKS key publication
    const tokenRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/token`, {
        method: 'GET',
        headers: {
          Origin: TEST_BASE_URL,
          Cookie: cookieHeader,
        },
      }),
    )
    expect(tokenRes.status).toBe(200)
    const tokenBody = (await tokenRes.json()) as { token?: string }
    expect(typeof tokenBody.token).toBe('string')
    const jwtParts = (tokenBody.token ?? '').split('.')
    expect(jwtParts).toHaveLength(3)
    const payloadJson = JSON.parse(
      Buffer.from(jwtParts[1] ?? '', 'base64url').toString('utf8'),
    ) as Record<string, unknown>
    expect(payloadJson.email).toBe('ada@usedante.app')
    expect(payloadJson.plan_tier).toBe('free')
    expect(payloadJson.aud).toBe('dante-api')
    // Active organization was set on creation, so JWT reflects authoritative 'owner' membership role.
    expect(payloadJson.role).toBe('owner')
    expect(payloadJson.role).not.toBe('user')
    expect(typeof payloadJson.workspace_id).toBe('string')
    expect(payloadJson.enforce_local_only_nda).toBe(false)
    expect(payloadJson.allow_hosted_ai).toBe(true)
    expect(typeof payloadJson.sid).toBe('string')
    expect((payloadJson.sid as string).length).toBeGreaterThan(0)
    expect(typeof payloadJson.jti).toBe('string')
    expect(payloadJson.jti).toMatch(
      /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i,
    )
    expect(payloadJson.email_verified).toBe(false)
    expect(payloadJson.mfa_verified).toBe(false)
    expect(payloadJson.auth_method).toBe('email')
    expect(payloadJson.sso_provider).toBeUndefined()

    // Verify per-route rate limit rules cover device, sign-up, and passkey routes
    const customRateRules = auth.options.rateLimit?.customRules ?? {}
    expect(customRateRules['/device/*']).toBeDefined()
    expect(customRateRules['/sign-up/email']).toBeDefined()
    expect(customRateRules['/passkey/*']).toBeDefined()

    const jwksAfterMint = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/jwks`, { method: 'GET' }),
    )
    const jwksBody = (await jwksAfterMint.json()) as { keys?: Array<{ alg?: string; kty?: string }> }
    expect((jwksBody.keys ?? []).length).toBeGreaterThanOrEqual(1)
    expect(jwksBody.keys?.[0]?.kty).toBe('EC')

    // 5. Magic Link trigger invokes pluggable email transport
    const magicLinkRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/sign-in/magic-link`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
        },
        body: JSON.stringify({
          email: 'ada@usedante.app',
          callbackURL: '/app',
        }),
      }),
    )
    expect(magicLinkRes.status).toBe(200)
    expect(sentMagicLinks).toHaveLength(1)
    expect(sentMagicLinks[0]?.email).toBe('ada@usedante.app')
    expect(sentMagicLinks[0]?.token).toBeTruthy()
    expect(sentMagicLinks[0]?.url).toContain('/api/auth/magic-link/verify')
  })

  it('constructs browser authClient cleanly with all enterprise client plugins', () => {
    const client = createDanteAuthClient({ baseURL: TEST_BASE_URL })
    expect(AUTH_CLIENT_PLUGIN_IDS).toHaveLength(13)
    expect(typeof client.signIn.email).toBe('function')
    expect(typeof client.signIn.magicLink).toBe('function')
    expect(typeof client.signIn.passkey).toBe('function')
    expect(typeof client.signIn.sso).toBe('function')
    expect(typeof client.organization.create).toBe('function')
    expect(typeof client.apiKey.create).toBe('function')
    expect(typeof client.device.code).toBe('function')
    expect(typeof client.multiSession.listDeviceSessions).toBe('function')
    expect(typeof client.oneTimeToken.generate).toBe('function')
    expect(typeof client.getLastUsedLoginMethod).toBe('function')
    expect(typeof client.token).toBe('function')
  })

  it('fails closed in production for missing/weak/placeholder secrets, missing DB, and OAuth/email verification hardening', () => {
    const strongSecret = 'prod-auth-secret-9f2a4c6e8b1d3f5a7c9e0b2d4f6a8c0e'
    const strongScim = 'prod-scim-secret-1a3c5e7b9d1f3a5c7e9b0d2f4a6c8e0a'
    const fakeDbAdapter = createTestAuth().options.database

    // Missing BETTER_AUTH_SECRET
    expect(() =>
      createDanteAuth({
        env: { NODE_ENV: 'production', DANTE_SCIM_CREDENTIAL_HASH_SECRET: strongScim },
        database: fakeDbAdapter,
      }),
    ).toThrow(/BETTER_AUTH_SECRET/)

    // Short BETTER_AUTH_SECRET (< 32 chars)
    expect(() =>
      createDanteAuth({
        env: {
          NODE_ENV: 'production',
          BETTER_AUTH_SECRET: 'too-short-secret',
          DANTE_SCIM_CREDENTIAL_HASH_SECRET: strongScim,
        },
        database: fakeDbAdapter,
      }),
    ).toThrow(/BETTER_AUTH_SECRET/)

    // Dev placeholder BETTER_AUTH_SECRET
    expect(() =>
      createDanteAuth({
        env: {
          NODE_ENV: 'production',
          BETTER_AUTH_SECRET: 'dante-dev-only-better-auth-secret-do-not-use-in-prod-32b',
          DANTE_SCIM_CREDENTIAL_HASH_SECRET: strongScim,
        },
        database: fakeDbAdapter,
      }),
    ).toThrow(/BETTER_AUTH_SECRET/)

    // Missing SCIM secret
    expect(() =>
      createDanteAuth({
        env: { NODE_ENV: 'production', BETTER_AUTH_SECRET: strongSecret },
        database: fakeDbAdapter,
      }),
    ).toThrow(/DANTE_SCIM_CREDENTIAL_HASH_SECRET/)

    // Missing real DB adapter in production
    expect(() =>
      createDanteAuth({
        env: {
          NODE_ENV: 'production',
          BETTER_AUTH_SECRET: strongSecret,
          DANTE_SCIM_CREDENTIAL_HASH_SECRET: strongScim,
        },
      }),
    ).toThrow(/database adapter/)

    // Missing emailTransport in production
    expect(() =>
      createDanteAuth({
        env: {
          NODE_ENV: 'production',
          BETTER_AUTH_SECRET: strongSecret,
          DANTE_SCIM_CREDENTIAL_HASH_SECRET: strongScim,
        },
        database: fakeDbAdapter,
      }),
    ).toThrow(/emailTransport/)

    // Valid production configuration: fail-closed email verification, delete account verification,
    // database rate limiting, CF-Connecting-IP header trust, no email-password account linking,
    // only explicitly configured real social providers registered
    const prodAuth = createDanteAuth({
      env: {
        NODE_ENV: 'production',
        BETTER_AUTH_SECRET: strongSecret,
        DANTE_SCIM_CREDENTIAL_HASH_SECRET: strongScim,
        APPLE_CLIENT_ID: 'app.usedante.creators.web',
        APPLE_CLIENT_SECRET: 'real-apple-secret-jwt-value',
      },
      database: fakeDbAdapter,
      emailTransport: createResendEmailTransport({ apiKey: 're_prod_verification_test_key' }),
    })

    expect(prodAuth.options.emailAndPassword?.requireEmailVerification).toBe(true)
    expect(prodAuth.options.emailAndPassword?.revokeSessionsOnPasswordReset).toBe(true)
    expect(typeof prodAuth.options.user?.deleteUser?.sendDeleteAccountVerification).toBe('function')
    expect(prodAuth.options.rateLimit?.storage).toBe('database')
    expect(prodAuth.options.rateLimit?.customRules?.['/device']).toEqual({ window: 60, max: 10 })
    expect(prodAuth.options.advanced?.useSecureCookies).toBe(true)
    expect(prodAuth.options.advanced?.ipAddress?.ipAddressHeaders).toEqual(['cf-connecting-ip'])
    expect(prodAuth.options.account?.accountLinking?.trustedProviders).toEqual([])
    expect(prodAuth.options.account?.accountLinking?.allowDifferentEmails).toBe(false)
    expect(prodAuth.options.socialProviders?.apple).toBeDefined()
    expect(prodAuth.options.socialProviders?.google).toBeUndefined()
    expect(prodAuth.options.socialProviders?.github).toBeUndefined()
  })

  it('triggers databaseHooks.session.delete.after on sign-out and emits session.revoked with session_id and user_id', async () => {
    const emittedEvents: BetterAuthLifecycleEvent[] = []
    const auth = createTestAuth({
      lifecycleEventEmitter: (event) => {
        emittedEvents.push(event)
      },
    })

    const signUpRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/sign-up/email`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
        },
        body: JSON.stringify({
          name: 'Grace Revoke',
          email: 'grace@usedante.app',
          password: 'SuperSecureStudioPassword!2026',
        }),
      }),
    )
    expect(signUpRes.status).toBe(200)
    const signUpBody = (await signUpRes.json()) as { user?: { id?: string } }
    const userId = signUpBody.user?.id
    expect(userId).toBeTruthy()

    const signInRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/sign-in/email`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
        },
        body: JSON.stringify({
          email: 'grace@usedante.app',
          password: 'SuperSecureStudioPassword!2026',
        }),
      }),
    )
    expect(signInRes.status).toBe(200)
    const cookieHeader = extractCookieHeader(signInRes)
    expect(cookieHeader).toContain('better-auth.session_token=')

    const sessionRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/get-session`, {
        method: 'GET',
        headers: {
          Origin: TEST_BASE_URL,
          Cookie: cookieHeader,
        },
      }),
    )
    expect(sessionRes.status).toBe(200)
    const sessionBody = (await sessionRes.json()) as {
      session?: { id?: string; userId?: string }
    }
    const sessionId = sessionBody.session?.id
    expect(sessionId).toBeTruthy()

    const signOutRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/sign-out`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          Cookie: cookieHeader,
        },
        body: JSON.stringify({}),
      }),
    )
    expect(signOutRes.status).toBe(200)

    const revokedEvent = emittedEvents.find((event) => event.type === 'session.revoked')
    expect(revokedEvent).toBeDefined()
    expect(revokedEvent?.session_id).toBe(sessionId)
    expect(revokedEvent?.user_id).toBe(userId)
    expect(revokedEvent?.event_id).toMatch(
      /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i,
    )
    expect(Number.isNaN(Date.parse(revokedEvent?.timestamp ?? ''))).toBe(false)
    expect(Number.isInteger(revokedEvent?.occurred_at)).toBe(true)
    expect((revokedEvent?.occurred_at ?? 0) > 1_700_000_000).toBe(true)
  })

  it('disables client-writable API key metadata, enforces mfa_verified strictly from session, and emits member/apikey lifecycle events', async () => {
    const emittedEvents: BetterAuthLifecycleEvent[] = []
    const memoryDb: Record<string, unknown[]> = {}
    const auth = createTestAuth({
      memoryDb,
      lifecycleEventEmitter: (event) => {
        emittedEvents.push(event)
      },
    })

    // 1. Verify apiKey plugin is registered (runtime enforcement of enableMetadata: false verified below)
    const apiKeyPlugin = (auth.options.plugins ?? []).find((plugin) => plugin.id === 'api-key')
    expect(apiKeyPlugin).toBeDefined()

    // Verify session.additionalFields are registered non-client-writable (input: false)
    const additionalSessionFields = auth.options.session?.additionalFields
    expect(additionalSessionFields?.mfaVerified?.input).toBe(false)
    expect(additionalSessionFields?.authMethod?.input).toBe(false)
    expect(additionalSessionFields?.ssoProvider?.input).toBe(false)

    // 2. Sign up & sign in two users (owner + member)
    const signUpOwner = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/sign-up/email`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL },
        body: JSON.stringify({
          name: 'Owner User',
          email: 'owner@usedante.app',
          password: 'SuperSecureStudioPassword!2026',
        }),
      }),
    )
    expect(signUpOwner.status).toBe(200)
    const ownerBody = (await signUpOwner.json()) as { user?: { id?: string } }
    const ownerId = ownerBody.user?.id ?? ''
    expect(ownerId).toBeTruthy()
    const ownerCookie = extractCookieHeader(signUpOwner)
    expect(ownerCookie).toContain('better-auth.session_token=')

    // 3. Client-supplied metadata on /api-key/create is rejected with METADATA_DISABLED (enableMetadata: false)
    const createWithMetadataRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/api-key/create`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          Cookie: ownerCookie,
        },
        body: JSON.stringify({
          name: 'Malicious Key',
          metadata: { role: 'owner', planTier: 'enterprise' },
        }),
      }),
    )
    expect(createWithMetadataRes.status).toBe(400)
    const metadataErrBody = (await createWithMetadataRes.json()) as { code?: string }
    expect(metadataErrBody.code).toBe('METADATA_DISABLED')

    // Create a legitimate API key without metadata and revoke it -> emits apikey.revoked
    const createKeyRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/api-key/create`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          Cookie: ownerCookie,
        },
        body: JSON.stringify({ name: 'OBS Deck Key' }),
      }),
    )
    expect(createKeyRes.status).toBe(200)
    const createdKey = (await createKeyRes.json()) as { id?: string; key?: string }
    expect(createdKey.id).toBeTruthy()
    expect(createdKey.key?.startsWith('dante_')).toBe(true)

    // 4. Verify handleInternalApiKeyVerify security & authoritative payload (P0-1)
    const serviceSecret = 'internal-service-secret-minimum-32-characters-long'

    // 503 fail-closed when secret is unset
    const unsetSecretRes = await handleInternalApiKeyVerify(
      new Request('http://localhost/internal/api-key/verify', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ key: createdKey.key }),
      }),
      auth,
      '',
    )
    expect(unsetSecretRes.status).toBe(503)

    // 401 when header missing or mismatched
    const missingSecretRes = await handleInternalApiKeyVerify(
      new Request('http://localhost/internal/api-key/verify', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ key: createdKey.key }),
      }),
      auth,
      serviceSecret,
    )
    expect(missingSecretRes.status).toBe(401)

    const wrongSecretRes = await handleInternalApiKeyVerify(
      new Request('http://localhost/internal/api-key/verify', {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          [INTERNAL_SERVICE_SECRET_HEADER]: 'wrong-secret-value-definitely-not-matching',
        },
        body: JSON.stringify({ key: createdKey.key }),
      }),
      auth,
      serviceSecret,
    )
    expect(wrongSecretRes.status).toBe(401)

    // 200 valid verification returns authoritative key + user identity
    const validVerifyRes = await handleInternalApiKeyVerify(
      new Request('http://localhost/internal/api-key/verify', {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          [INTERNAL_SERVICE_SECRET_HEADER]: serviceSecret,
        },
        body: JSON.stringify({ key: createdKey.key }),
      }),
      auth,
      serviceSecret,
    )
    expect(validVerifyRes.status).toBe(200)
    expect(validVerifyRes.headers.get('X-Content-Type-Options')).toBe('nosniff')
    expect(validVerifyRes.headers.get('Cache-Control')).toBe('no-store')
    const verifyBody = (await validVerifyRes.json()) as InternalApiKeyVerifyResponse
    expect(verifyBody.valid).toBe(true)
    expect(verifyBody.key?.id).toBe(createdKey.id)
    expect(verifyBody.key?.referenceId).toBe(ownerId)
    expect(verifyBody.key?.userId).toBe(ownerId)
    expect(verifyBody.key?.enabled).toBe(true)
    expect(verifyBody.user).toEqual({
      id: ownerId,
      email: 'owner@usedante.app',
      emailVerified: false,
      banned: false,
    })

    // 5. P1-5: mfa_verified MUST remain false when user.twoFactorEnabled is true but session.mfaVerified is false!
    const usersTable = (memoryDb.user ?? []) as Array<Record<string, unknown>>
    const sessionsTable = (memoryDb.session ?? []) as Array<Record<string, unknown>>
    const ownerRow = usersTable.find((u) => u.id === ownerId)
    expect(ownerRow).toBeDefined()
    if (ownerRow) {
      ownerRow.twoFactorEnabled = true
    }
    const ownerSessionRow = sessionsTable.find((s) => s.userId === ownerId)
    expect(ownerSessionRow).toBeDefined()
    if (ownerSessionRow) {
      ownerSessionRow.mfaVerified = false
      // Attempting 'api_key' as session authMethod must be rejected and fall back to 'email'
      ownerSessionRow.authMethod = 'api_key'
    }

    // Extract session_token only (without signed session_data cookie cache) so /api/auth/token reads live DB state
    const ownerSessionTokenCookie =
      ownerCookie
        .split(';')
        .map((pair) => pair.trim())
        .find((pair) => pair.startsWith('better-auth.session_token=')) ?? ownerCookie

    const tokenUnverifiedMfa = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/token`, {
        method: 'GET',
        headers: { Origin: TEST_BASE_URL, Cookie: ownerSessionTokenCookie },
      }),
    )
    expect(tokenUnverifiedMfa.status).toBe(200)
    const tokenUnverifiedBody = (await tokenUnverifiedMfa.json()) as { token?: string }
    const unverifiedPayload = JSON.parse(
      Buffer.from((tokenUnverifiedBody.token ?? '').split('.')[1] ?? '', 'base64url').toString('utf8'),
    ) as Record<string, unknown>
    expect(unverifiedPayload.mfa_verified).toBe(false)
    expect(unverifiedPayload.auth_method).toBe('email')

    // Once session.mfaVerified is true and session.ssoProvider is set, JWT reflects session state
    if (ownerSessionRow) {
      ownerSessionRow.mfaVerified = true
      ownerSessionRow.authMethod = 'sso'
      ownerSessionRow.ssoProvider = 'okta-studio'
    }
    const tokenVerifiedMfa = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/token`, {
        method: 'GET',
        headers: { Origin: TEST_BASE_URL, Cookie: ownerSessionTokenCookie },
      }),
    )
    expect(tokenVerifiedMfa.status).toBe(200)
    const tokenVerifiedBody = (await tokenVerifiedMfa.json()) as { token?: string }
    const verifiedPayload = JSON.parse(
      Buffer.from((tokenVerifiedBody.token ?? '').split('.')[1] ?? '', 'base64url').toString('utf8'),
    ) as Record<string, unknown>
    expect(verifiedPayload.mfa_verified).toBe(true)
    expect(verifiedPayload.auth_method).toBe('sso')
    expect(verifiedPayload.sso_provider).toBe('okta-studio')

    // 6. Banned user's API key MUST fail verification cleanly
    if (ownerRow) {
      ownerRow.banned = true
    }
    const bannedVerifyRes = await handleInternalApiKeyVerify(
      new Request('http://localhost/internal/api-key/verify', {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          [INTERNAL_SERVICE_SECRET_HEADER]: serviceSecret,
        },
        body: JSON.stringify({ key: createdKey.key }),
      }),
      auth,
      serviceSecret,
    )
    expect(bannedVerifyRes.status).toBe(200)
    const bannedVerifyBody = (await bannedVerifyRes.json()) as InternalApiKeyVerifyResponse
    expect(bannedVerifyBody.valid).toBe(false)
    expect(bannedVerifyBody.error).toBe('USER_BANNED')
    if (ownerRow) {
      ownerRow.banned = false
    }

    // 7. Deleting API key emits apikey.revoked lifecycle event with exact api_key_id (P0-1)
    const deleteKeyRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/api-key/delete`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          Cookie: ownerCookie,
        },
        body: JSON.stringify({ keyId: createdKey.id }),
      }),
    )
    expect(deleteKeyRes.status).toBe(200)
    expect(
      emittedEvents.some(
        (ev) =>
          ev.type === 'apikey.revoked' &&
          ev.user_id === ownerId &&
          ev.api_key_id === createdKey.id,
      ),
    ).toBe(true)

    // 7b. Disabling an API key via /api-key/update (enabled: false) ALSO emits apikey.revoked with api_key_id
    const secondKey = await auth.api.createApiKey({
      body: {
        name: 'Disable Me Key',
        userId: ownerId,
      },
    })
    const disableKeyRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/api-key/update`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          Cookie: ownerCookie,
        },
        body: JSON.stringify({ keyId: secondKey.id, enabled: false }),
      }),
    )
    expect(disableKeyRes.status).toBe(200)
    expect(
      emittedEvents.some(
        (ev) =>
          ev.type === 'apikey.revoked' &&
          ev.user_id === ownerId &&
          ev.api_key_id === secondKey.id,
      ),
    ).toBe(true)

    // 8. Organization member role update & removal emit member.role_updated and member.removed
    const signUpMember = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/sign-up/email`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL },
        body: JSON.stringify({
          name: 'Editor Member',
          email: 'editor@usedante.app',
          password: 'SuperSecureStudioPassword!2026',
        }),
      }),
    )
    expect(signUpMember.status).toBe(200)
    const memberUserBody = (await signUpMember.json()) as { user?: { id?: string } }
    const memberUserId = memberUserBody.user?.id ?? ''
    expect(memberUserId).toBeTruthy()

    const createOrgRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/organization/create`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          Cookie: ownerCookie,
        },
        body: JSON.stringify({ name: 'Hooks Studio', slug: 'hooks-studio' }),
      }),
    )
    expect(createOrgRes.status).toBe(200)
    const orgBody = (await createOrgRes.json()) as { id?: string }
    const orgId = orgBody.id ?? ''
    expect(orgId).toBeTruthy()

    const addedMember = await auth.api.addMember({
      body: {
        organizationId: orgId,
        userId: memberUserId,
        role: 'editor',
      },
    })
    expect(addedMember?.id).toBeTruthy()

    const updateRoleRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/organization/update-member-role`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          Cookie: ownerCookie,
        },
        body: JSON.stringify({
          organizationId: orgId,
          memberId: addedMember?.id,
          role: 'creator',
        }),
      }),
    )
    expect(updateRoleRes.status).toBe(200)
    expect(
      emittedEvents.some(
        (ev) =>
          ev.type === 'member.role_updated' &&
          ev.user_id === memberUserId &&
          ev.org_id === orgId &&
          ev.role === 'creator',
      ),
    ).toBe(true)

    const removeMemberRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/organization/remove-member`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          Cookie: ownerCookie,
        },
        body: JSON.stringify({
          organizationId: orgId,
          memberIdOrEmail: addedMember?.id,
        }),
      }),
    )
    expect(removeMemberRes.status).toBe(200)
    expect(
      emittedEvents.some(
        (ev) =>
          ev.type === 'member.removed' &&
          ev.user_id === memberUserId &&
          ev.org_id === orgId,
      ),
    ).toBe(true)
  })
})

describe('HMAC-SHA256 Signed Better Auth Lifecycle Events (authEvents.ts)', () => {
  const TEST_WEBHOOK_SECRET = 'dante-webhook-hmac-secret-minimum-32-characters-long'

  it('signs and verifies t=<unix>,v1=<64-hex> HMAC-SHA256 payloads and rejects tampering or stale timestamps', async () => {
    const rawBody = JSON.stringify({
      event_id: '00000000-0000-4000-8000-000000000001',
      type: 'session.revoked',
      timestamp: '2026-12-13T08:00:00.000Z',
      user_id: 'usr_123',
      session_id: 'ses_456',
    })
    const nowSec = 1_797_148_800

    const signed = await signAuthEventPayload(TEST_WEBHOOK_SECRET, rawBody, nowSec)
    expect(signed.timestamp).toBe(nowSec)
    expect(signed.signature).toMatch(/^[0-9a-f]{64}$/)
    expect(signed.header).toBe(`t=${nowSec},v1=${signed.signature}`)
    expect(signed.header).toMatch(/^t=\d+,v1=[0-9a-f]{64}$/)

    // Valid within replay window (exact timestamp and +299s skew)
    expect(await verifyAuthEventSignature(TEST_WEBHOOK_SECRET, rawBody, signed.header, nowSec)).toBe(
      true,
    )
    expect(
      await verifyAuthEventSignature(TEST_WEBHOOK_SECRET, rawBody, signed.header, nowSec + 299),
    ).toBe(true)

    // Tampered body rejected
    expect(
      await verifyAuthEventSignature(
        TEST_WEBHOOK_SECRET,
        rawBody.replace('ses_456', 'ses_999'),
        signed.header,
        nowSec,
      ),
    ).toBe(false)

    // Wrong secret rejected
    expect(
      await verifyAuthEventSignature(
        'wrong-webhook-secret-minimum-32-characters-long',
        rawBody,
        signed.header,
        nowSec,
      ),
    ).toBe(false)

    // Stale (>300s old) and far-future (>300s ahead) timestamps rejected
    expect(
      await verifyAuthEventSignature(TEST_WEBHOOK_SECRET, rawBody, signed.header, nowSec + 301),
    ).toBe(false)
    expect(
      await verifyAuthEventSignature(TEST_WEBHOOK_SECRET, rawBody, signed.header, nowSec - 301),
    ).toBe(false)

    // Malformed / uppercase hex headers rejected
    expect(
      await verifyAuthEventSignature(
        TEST_WEBHOOK_SECRET,
        rawBody,
        `t=${nowSec},v1=${signed.signature.toUpperCase()}`,
        nowSec,
      ),
    ).toBe(false)
    expect(await verifyAuthEventSignature(TEST_WEBHOOK_SECRET, rawBody, 'invalid', nowSec)).toBe(
      false,
    )
  })

  it('rejects SSRF origins before calling fetch, skips safely when unconfigured, and delivers signed POST events', async () => {
    const fetchSpy = vi.fn<typeof fetch>()

    // 1. Fails safe (skipped: true) when webhook secret or Go API origin is unset
    const skippedRes = await emitBetterAuthLifecycleEvent(
      {
        type: 'session.revoked',
        user_id: 'usr_dev',
        session_id: 'ses_dev',
      },
      {
        env: {},
        fetchImpl: fetchSpy,
      },
    )
    expect(skippedRes.delivered).toBe(false)
    expect(skippedRes.skipped).toBe(true)
    expect(fetchSpy).not.toHaveBeenCalled()

    // 2. Rejects SSRF origin before calling fetch
    const ssrfRes = await emitBetterAuthLifecycleEvent(
      {
        type: 'user.banned',
        user_id: 'usr_ssrf',
      },
      {
        secret: TEST_WEBHOOK_SECRET,
        origin: 'https://169.254.169.254',
        fetchImpl: fetchSpy,
      },
    )
    expect(ssrfRes.delivered).toBe(false)
    expect(ssrfRes.reason).toBe('invalid_go_api_origin')
    expect(fetchSpy).not.toHaveBeenCalled()

    // 3. Delivers signed POST to https://api.usedante.app/v1/internal/auth/events
    let capturedUrl = ''
    let capturedInit: RequestInit | undefined
    const fixedNowSec = 1_797_148_800
    const mockFetch: typeof fetch = async (input, init) => {
      capturedUrl = String(input)
      capturedInit = init
      return new Response(JSON.stringify({ accepted: true }), { status: 202 })
    }

    const deliveredRes = await emitBetterAuthLifecycleEvent(
      {
        type: 'session.revoked',
        user_id: 'usr_live',
        session_id: 'ses_live',
      },
      {
        secret: TEST_WEBHOOK_SECRET,
        origin: 'https://api.usedante.app',
        isProd: true,
        timestampSec: fixedNowSec,
        requestId: 'req_auth_evt_01',
        fetchImpl: mockFetch,
      },
    )

    expect(deliveredRes.delivered).toBe(true)
    expect(deliveredRes.status).toBe(202)
    expect(capturedUrl).toBe('https://api.usedante.app/v1/internal/auth/events')
    expect(capturedInit?.method).toBe('POST')
    expect(capturedInit?.redirect).toBe('manual')

    const sentHeaders = new Headers(capturedInit?.headers)
    expect(sentHeaders.get('content-type')).toBe('application/json')
    expect(sentHeaders.get('x-request-id')).toBe('req_auth_evt_01')
    const signatureHeader = sentHeaders.get(AUTH_EVENT_SIGNATURE_HEADER) ?? ''
    expect(signatureHeader).toMatch(/^t=1797148800,v1=[0-9a-f]{64}$/)

    const sentBody = typeof capturedInit?.body === 'string' ? capturedInit.body : ''
    expect(
      await verifyAuthEventSignature(TEST_WEBHOOK_SECRET, sentBody, signatureHeader, fixedNowSec),
    ).toBe(true)
    const parsedBody = JSON.parse(sentBody) as BetterAuthLifecycleEvent
    expect(parsedBody.type).toBe('session.revoked')
    expect(parsedBody.user_id).toBe('usr_live')
    expect(parsedBody.session_id).toBe('ses_live')
    expect(Number.isInteger(parsedBody.occurred_at)).toBe(true)
    expect(parsedBody.occurred_at).toBeGreaterThan(1_700_000_000)

    // 4. createBetterAuthLifecycleEvent aligns Unix integer occurred_at with ISO-8601 timestamp and optional token_id
    const beforeSec = Math.floor(Date.now() / 1000)
    const createdEvent = createBetterAuthLifecycleEvent({
      type: 'token.revoked',
      user_id: 'usr_tok',
      token_id: 'jti_abc_123',
    })
    const afterSec = Math.floor(Date.now() / 1000)
    expect(createdEvent.occurred_at).toBeGreaterThanOrEqual(beforeSec)
    expect(createdEvent.occurred_at).toBeLessThanOrEqual(afterSec)
    expect(Math.floor(Date.parse(createdEvent.timestamp) / 1000)).toBe(createdEvent.occurred_at)
    expect(createdEvent.token_id).toBe('jti_abc_123')
  })
})

describe('Hardened Go API Edge Proxy (apiProxy.ts)', () => {
  it('validates allowed HTTPS & loopback origins and blocks SSRF/insecure origins', () => {
    expect(parseValidatedGoApiOrigin(DEFAULT_GO_API_ORIGIN)?.origin).toBe('https://api.usedante.app')
    expect(parseValidatedGoApiOrigin('http://127.0.0.1:8080')?.origin).toBe('http://127.0.0.1:8080')
    expect(parseValidatedGoApiOrigin('http://localhost:8080')?.origin).toBe('http://localhost:8080')
    expect(parseValidatedGoApiOrigin('http://[::1]:8080')?.origin).toBe('http://[::1]:8080')

    const forbiddenOrigins = [
      'http://api.usedante.app',
      'https://169.254.169.254',
      'http://169.254.169.254',
      'https://10.0.0.5',
      'https://172.16.0.10',
      'https://192.168.1.50',
      'https://0.0.0.0',
      'https://metadata.google.internal',
      'https://user:secret@api.usedante.app',
      'https://api.usedante.app/injected-path',
      'https://api.usedante.app?foo=bar',
      'file:///etc/passwd',
      'ftp://api.usedante.app',
      'https://api.usedante.app\r\nX-Injected: 1',
      'https://[fe80::1]',
      'https://[fd00::1]',
      'https://[::ffff:127.0.0.1]',
      'https://[::169.254.169.254]',
      'https://[64:ff9b::169.254.169.254]',
      'https://[ff02::1]',
      'https://metadata.google.internal.',
      'https://169.254.169.254.',
      'https://service.internal.',
      'https://printer.local.',
    ]

    for (const origin of forbiddenOrigins) {
      expect(parseValidatedGoApiOrigin(origin), `Expected ${origin} to be rejected`).toBeNull()
    }

    // Production origin validation: disallow http, loopback, and non-allowlisted public hosts
    expect(parseValidatedGoApiOrigin('https://api.usedante.app', { isProd: true })?.origin).toBe(
      'https://api.usedante.app',
    )
    expect(parseValidatedGoApiOrigin('https://auth.usedante.app', { isProd: true })?.origin).toBe(
      'https://auth.usedante.app',
    )
    expect(parseValidatedGoApiOrigin('http://127.0.0.1:8080', { isProd: true })).toBeNull()
    expect(parseValidatedGoApiOrigin('http://localhost:8080', { isProd: true })).toBeNull()
    expect(parseValidatedGoApiOrigin('https://localhost', { isProd: true })).toBeNull()
    expect(parseValidatedGoApiOrigin('https://evil.example.com', { isProd: true })).toBeNull()
    expect(
      parseValidatedGoApiOrigin('https://staging-api.usedante.app', {
        isProd: true,
        allowedHosts: ['staging-api.usedante.app'],
      })?.origin,
    ).toBe('https://staging-api.usedante.app')
  })

  it('rejects SSRF origin and path traversal before calling fetch', async () => {
    const fetchSpy = vi.fn<typeof fetch>()

    const badOriginRes = await proxyGoApiRequest(
      new Request('https://creators.usedante.app/api/v1/scripts', { method: 'GET' }),
      {
        origin: 'https://169.254.169.254',
        fetchImpl: fetchSpy,
      },
    )
    expect(badOriginRes.status).toBe(500)
    expect(badOriginRes.headers.get('X-Content-Type-Options')).toBe('nosniff')
    expect(badOriginRes.headers.get('Cache-Control')).toBe('no-store')
    expect(fetchSpy).not.toHaveBeenCalled()

    const traversalRes = await proxyGoApiRequest(
      new Request('https://creators.usedante.app/api/v1/%2e%2e/admin', { method: 'GET' }),
      {
        origin: 'https://api.usedante.app',
        fetchImpl: fetchSpy,
      },
    )
    expect(traversalRes.status).toBe(400)
    expect(traversalRes.headers.get('X-Content-Type-Options')).toBe('nosniff')
    expect(traversalRes.headers.get('Cache-Control')).toBe('no-store')
    expect(fetchSpy).not.toHaveBeenCalled()
  })

  it('strips hop-by-hop headers, injects X-Request-ID and session JWT, and enforces security headers', async () => {
    let capturedUrl = ''
    let capturedInit: RequestInit | undefined

    const mockFetch: typeof fetch = async (input, init) => {
      capturedUrl = String(input)
      capturedInit = init
      return new Response(JSON.stringify({ scripts: [] }), {
        status: 200,
        headers: {
          'Content-Type': 'application/json',
          Connection: 'keep-alive, x-upstream-hop',
          'Keep-Alive': 'timeout=5',
          'X-Upstream-Hop': 'should-be-stripped',
          'Cache-Control': 'public, max-age=3600',
        },
      })
    }

    const req = new Request('https://creators.usedante.app/api/v1/scripts?limit=25', {
      method: 'GET',
      headers: {
        Cookie: 'better-auth.session_token=demo-cookie',
        Connection: 'keep-alive, x-custom-hop',
        'Keep-Alive': 'timeout=10',
        'Proxy-Authorization': 'Basic secret',
        'X-Custom-Hop': 'strip-me',
        'X-Forwarded-Host': 'evil.example',
        Accept: 'application/json',
      },
    })

    const res = await proxyGoApiRequest(req, {
      origin: 'https://api.usedante.app',
      resolveSessionJwt: async () => 'header.payload.signature-jwt',
      fetchImpl: mockFetch,
    })

    expect(capturedUrl).toBe('https://api.usedante.app/v1/scripts?limit=25')
    expect(capturedInit?.redirect).toBe('manual')

    const forwardedHeaders = new Headers(capturedInit?.headers)
    expect(forwardedHeaders.get('authorization')).toBe('Bearer header.payload.signature-jwt')
    expect(forwardedHeaders.has('cookie')).toBe(false)
    expect(forwardedHeaders.get('accept')).toBe('application/json')
    expect(forwardedHeaders.get('x-request-id')).toMatch(/^[0-9a-f-]{36}$/i)
    expect(forwardedHeaders.has('connection')).toBe(false)
    expect(forwardedHeaders.has('keep-alive')).toBe(false)
    expect(forwardedHeaders.has('proxy-authorization')).toBe(false)
    expect(forwardedHeaders.has('x-custom-hop')).toBe(false)
    expect(forwardedHeaders.has('x-forwarded-host')).toBe(false)

    expect(res.status).toBe(200)
    expect(res.headers.get('X-Content-Type-Options')).toBe('nosniff')
    expect(res.headers.get('Cache-Control')).toBe('no-store')
    expect(res.headers.get('X-Request-ID')).toBe(forwardedHeaders.get('x-request-id'))
    expect(res.headers.has('connection')).toBe(false)
    expect(res.headers.has('keep-alive')).toBe(false)
    expect(res.headers.has('x-upstream-hop')).toBe(false)
  })

  it('preserves explicit client Bearer token and valid incoming X-Request-ID', async () => {
    const resolveSpy = vi.fn(async () => 'should-not-override')
    let forwardedHeaders = new Headers()

    const mockFetch: typeof fetch = async (_input, init) => {
      forwardedHeaders = new Headers(init?.headers)
      return new Response(JSON.stringify({ ok: true }), { status: 200 })
    }

    const req = new Request('https://creators.usedante.app/api/v1/takes', {
      method: 'POST',
      headers: {
        Authorization: 'Bearer native-macos-token',
        'X-Request-ID': 'req_macos_012345',
        'Content-Type': 'application/json',
      },
      body: JSON.stringify({ title: 'Episode 42' }),
    })

    const res = await proxyGoApiRequest(req, {
      origin: 'http://127.0.0.1:8080',
      resolveSessionJwt: resolveSpy,
      fetchImpl: mockFetch,
    })

    expect(res.status).toBe(200)
    expect(resolveSpy).not.toHaveBeenCalled()
    expect(forwardedHeaders.get('authorization')).toBe('Bearer native-macos-token')
    expect(forwardedHeaders.get('x-request-id')).toBe('req_macos_012345')
    expect(res.headers.get('X-Request-ID')).toBe('req_macos_012345')
  })

  it('forwards explicit X-API-Key cleanly without calling resolveSessionJwt or leaking Cookie', async () => {
    const resolveSpy = vi.fn(async () => 'should-not-be-called')
    const fetchCalls: string[] = []
    let forwardedHeaders = new Headers()

    const mockFetch: typeof fetch = async (input, init) => {
      fetchCalls.push(String(input))
      forwardedHeaders = new Headers(init?.headers)
      return new Response(JSON.stringify({ ok: true }), { status: 200 })
    }

    const apiKeySecret = 'dante_live_obs_streamdeck_key_0123456789abcdef'
    const req = new Request('https://creators.usedante.app/api/v1/prompter/cue', {
      method: 'POST',
      headers: {
        'X-API-Key': apiKeySecret,
        Cookie: 'better-auth.session_token=browser-cookie-must-not-leak',
        'Content-Type': 'application/json',
      },
      body: JSON.stringify({ cue: 'next' }),
    })

    const res = await proxyGoApiRequest(req, {
      origin: 'https://api.usedante.app',
      resolveSessionJwt: resolveSpy,
      fetchImpl: mockFetch,
    })

    expect(res.status).toBe(200)
    expect(resolveSpy).not.toHaveBeenCalled()
    expect(fetchCalls).toEqual(['https://api.usedante.app/v1/prompter/cue'])
    expect(forwardedHeaders.get('x-api-key')).toBe(apiKeySecret)
    expect(forwardedHeaders.has('cookie')).toBe(false)
    expect(forwardedHeaders.has('authorization')).toBe(false)

    // Verify X-API-Key is never echoed in proxy error responses
    const failingFetch: typeof fetch = async () => {
      throw new Error(`network failure near ${apiKeySecret}`)
    }
    const errRes = await proxyGoApiRequest(
      new Request('https://creators.usedante.app/api/v1/prompter/cue', {
        method: 'POST',
        headers: {
          'X-API-Key': apiKeySecret,
          Cookie: 'better-auth.session_token=browser-cookie-must-not-leak',
        },
        body: JSON.stringify({ cue: 'next' }),
      }),
      {
        origin: 'https://api.usedante.app',
        resolveSessionJwt: resolveSpy,
        fetchImpl: failingFetch,
      },
    )
    expect(errRes.status).toBe(502)
    const errBodyText = await errRes.text()
    expect(errBodyText).not.toContain(apiKeySecret)
  })

  it('preserves multi-value Set-Cookie headers, skips /api/auth/token for non-session cookies, and enforces size/timeout limits', async () => {
    const fetchCalls: string[] = []
    const multiCookieFetch: typeof fetch = async (input) => {
      fetchCalls.push(String(input))
      const headers = new Headers({ 'Content-Type': 'application/json' })
      headers.append('Set-Cookie', 'better-auth.session_token=tok1; Path=/; HttpOnly; Secure')
      headers.append('Set-Cookie', 'dante.last_login_method=passkey; Path=/; Secure')
      return new Response(JSON.stringify({ ok: true }), { status: 200, headers })
    }

    // 1. Multi-value Set-Cookie preserved on proxyBetterAuthRequest
    const authRes = await proxyBetterAuthRequest(
      new Request('https://creators.usedante.app/api/auth/sign-in/email', { method: 'POST' }),
      { origin: 'https://auth.usedante.app', fetchImpl: multiCookieFetch },
    )
    expect(authRes.status).toBe(200)
    const authSetCookies = (
      authRes.headers as Headers & { getSetCookie?: () => string[] }
    ).getSetCookie?.()
    expect(authSetCookies).toHaveLength(2)
    expect(authSetCookies?.[0]).toContain('better-auth.session_token=tok1')
    expect(authSetCookies?.[1]).toContain('dante.last_login_method=passkey')

    // 2. Multi-value Set-Cookie preserved on proxyGoApiRequest & non-session cookies do NOT call /api/auth/token
    fetchCalls.length = 0
    const goRes = await proxyGoApiRequest(
      new Request('https://creators.usedante.app/api/v1/billing/status', {
        method: 'GET',
        headers: { Cookie: 'theme=dark; analytics=1' },
      }),
      {
        origin: 'https://api.usedante.app',
        env: { DANTE_AUTH_ORIGIN: 'https://auth.usedante.app' },
        fetchImpl: multiCookieFetch,
      },
    )
    expect(goRes.status).toBe(200)
    expect(fetchCalls).toEqual(['https://api.usedante.app/v1/billing/status'])
    expect(hasBetterAuthSessionCookie('theme=dark')).toBe(false)
    expect(hasBetterAuthSessionCookie('__Secure-better-auth.session_token=abc.123')).toBe(true)
    const goSetCookies = (
      goRes.headers as Headers & { getSetCookie?: () => string[] }
    ).getSetCookie?.()
    expect(goSetCookies).toHaveLength(2)

    // 3. Content-Length cap enforcement (413)
    const oversizedGoRes = await proxyGoApiRequest(
      new Request('https://creators.usedante.app/api/v1/sync', {
        method: 'POST',
        headers: { 'Content-Length': String(MAX_GO_API_BODY_BYTES + 1) },
      }),
      { origin: 'https://api.usedante.app', fetchImpl: multiCookieFetch },
    )
    expect(oversizedGoRes.status).toBe(413)

    const oversizedAuthRes = await proxyBetterAuthRequest(
      new Request('https://creators.usedante.app/api/auth/sign-in/email', {
        method: 'POST',
        headers: { 'Content-Length': String(MAX_AUTH_BODY_BYTES + 1) },
      }),
      { origin: 'https://auth.usedante.app', fetchImpl: multiCookieFetch },
    )
    expect(oversizedAuthRes.status).toBe(413)

    // 4. Timeout returns 504 on proxyBetterAuthRequest
    const timeoutFetch: typeof fetch = async () => {
      throw new DOMException('Timed out', 'AbortError')
    }
    const timeoutRes = await proxyBetterAuthRequest(
      new Request('https://creators.usedante.app/api/auth/get-session', { method: 'GET' }),
      { origin: 'https://auth.usedante.app', fetchImpl: timeoutFetch },
    )
    expect(timeoutRes.status).toBe(504)
  })

  it('blocks /api/v1/internal/*, strips internal auth headers, enforces CSRF before JWT exchange, and caps streaming bodies', async () => {
    const fetchSpy = vi.fn<typeof fetch>()
    const resolveSpy = vi.fn(async () => 'should-not-mint-jwt')

    // 1. P2-10: Block /api/v1/internal/* (and encoded / /v1/internal variants) with 403 FORBIDDEN_INTERNAL_PATH
    for (const internalUrl of [
      'https://creators.usedante.app/api/v1/internal/auth/events',
      'https://creators.usedante.app/api/v1/internal',
      'https://creators.usedante.app/api/v1/%69nternal/auth/events',
      'https://creators.usedante.app/v1/internal/auth/events',
    ]) {
      const internalRes = await proxyGoApiRequest(
        new Request(internalUrl, {
          method: 'POST',
          headers: { Origin: 'https://creators.usedante.app' },
          body: JSON.stringify({ type: 'user.banned' }),
        }),
        {
          origin: 'https://api.usedante.app',
          resolveSessionJwt: resolveSpy,
          fetchImpl: fetchSpy,
        },
      )
      expect(internalRes.status, `Expected 403 for ${internalUrl}`).toBe(403)
      const body = (await internalRes.json()) as { error?: { code?: string } }
      expect(body.error?.code).toBe('FORBIDDEN_INTERNAL_PATH')
    }
    expect(fetchSpy).not.toHaveBeenCalled()
    expect(resolveSpy).not.toHaveBeenCalled()

    // 2. P0-2: Block Sec-Fetch-Site: cross-site on state-changing requests BEFORE JWT exchange
    const crossSiteRes = await proxyGoApiRequest(
      new Request('https://creators.usedante.app/api/v1/scripts', {
        method: 'POST',
        headers: {
          Cookie: 'better-auth.session_token=victim-cookie',
          Origin: 'https://creators.usedante.app',
          'Sec-Fetch-Site': 'cross-site',
        },
        body: JSON.stringify({ title: 'Injected' }),
      }),
      {
        origin: 'https://api.usedante.app',
        resolveSessionJwt: resolveSpy,
        fetchImpl: fetchSpy,
      },
    )
    expect(crossSiteRes.status).toBe(403)
    expect(((await crossSiteRes.json()) as { error?: { code?: string } }).error?.code).toBe(
      'CSRF_REJECTED',
    )
    expect(resolveSpy).not.toHaveBeenCalled()
    expect(fetchSpy).not.toHaveBeenCalled()

    // 3. P0-2: Block cookie-authenticated POST with missing Origin and missing Referer
    const missingOriginRes = await proxyGoApiRequest(
      new Request('https://creators.usedante.app/api/v1/scripts', {
        method: 'POST',
        headers: {
          Cookie: 'better-auth.session_token=victim-cookie',
          'Content-Type': 'application/json',
        },
        body: JSON.stringify({ title: 'No Origin' }),
      }),
      {
        origin: 'https://api.usedante.app',
        resolveSessionJwt: resolveSpy,
        fetchImpl: fetchSpy,
      },
    )
    expect(missingOriginRes.status).toBe(403)
    expect(((await missingOriginRes.json()) as { error?: { code?: string } }).error?.code).toBe(
      'CSRF_REJECTED',
    )
    expect(resolveSpy).not.toHaveBeenCalled()
    expect(fetchSpy).not.toHaveBeenCalled()

    // 4. P0-2: Block mismatched Origin header
    const evilOriginRes = await proxyGoApiRequest(
      new Request('https://creators.usedante.app/api/v1/scripts', {
        method: 'DELETE',
        headers: {
          Cookie: 'better-auth.session_token=victim-cookie',
          Origin: 'https://evil.example.com',
        },
      }),
      {
        origin: 'https://api.usedante.app',
        resolveSessionJwt: resolveSpy,
        fetchImpl: fetchSpy,
      },
    )
    expect(evilOriginRes.status).toBe(403)
    expect(((await evilOriginRes.json()) as { error?: { code?: string } }).error?.code).toBe(
      'CSRF_REJECTED',
    )
    expect(resolveSpy).not.toHaveBeenCalled()

    // 5. P0-2 + P2-10: Allow cookie-authenticated POST with matching Origin AND strip spoofed internal headers
    let capturedGoHeaders = new Headers()
    const okGoRes = await proxyGoApiRequest(
      new Request('https://creators.usedante.app/api/v1/scripts', {
        method: 'POST',
        headers: {
          Cookie: 'better-auth.session_token=valid-cookie',
          Origin: 'https://creators.usedante.app',
          'Sec-Fetch-Site': 'same-origin',
          'X-Internal-Service-Secret': 'spoofed-internal-secret',
          'X-Dante-Auth-Signature': 't=123,v1=deadbeef',
          'Content-Type': 'application/json',
        },
        body: JSON.stringify({ title: 'Valid Studio Script' }),
      }),
      {
        origin: 'https://api.usedante.app',
        resolveSessionJwt: async () => 'valid.session.jwt',
        fetchImpl: async (_input, init) => {
          capturedGoHeaders = new Headers(init?.headers)
          return new Response(JSON.stringify({ ok: true }), { status: 201 })
        },
      },
    )
    expect(okGoRes.status).toBe(201)
    expect(capturedGoHeaders.get('authorization')).toBe('Bearer valid.session.jwt')
    expect(capturedGoHeaders.has('x-internal-service-secret')).toBe(false)
    expect(capturedGoHeaders.has('x-dante-auth-signature')).toBe(false)
    expect(capturedGoHeaders.has('cookie')).toBe(false)

    // Verify proxyBetterAuthRequest also strips X-Internal-Service-Secret and X-Dante-Auth-Signature
    let capturedAuthHeaders = new Headers()
    const okAuthRes = await proxyBetterAuthRequest(
      new Request('https://creators.usedante.app/api/auth/ok', {
        method: 'GET',
        headers: {
          'X-Internal-Service-Secret': 'spoofed-internal-secret',
          'X-Dante-Auth-Signature': 't=123,v1=deadbeef',
        },
      }),
      {
        origin: 'https://auth.usedante.app',
        fetchImpl: async (_input, init) => {
          capturedAuthHeaders = new Headers(init?.headers)
          return new Response(JSON.stringify({ ok: true }), { status: 200 })
        },
      },
    )
    expect(okAuthRes.status).toBe(200)
    expect(capturedAuthHeaders.has('x-internal-service-secret')).toBe(false)
    expect(capturedAuthHeaders.has('x-dante-auth-signature')).toBe(false)

    // 6. P2-10: Reject chunked/streaming body without Content-Length exceeding maxBodyBytes with 413 PAYLOAD_TOO_LARGE
    const chunkedStream = new ReadableStream<Uint8Array>({
      start(controller) {
        controller.enqueue(new Uint8Array(64))
        controller.enqueue(new Uint8Array(64))
        controller.close()
      },
    })
    const streamingReqInit = {
      method: 'POST',
      headers: {
        Origin: 'https://creators.usedante.app',
        'Content-Type': 'application/octet-stream',
      },
      body: chunkedStream,
      duplex: 'half',
    } as RequestInit
    const oversizedStreamRes = await proxyGoApiRequest(
      new Request('https://creators.usedante.app/api/v1/sync', streamingReqInit),
      {
        origin: 'https://api.usedante.app',
        maxBodyBytes: 100,
        fetchImpl: fetchSpy,
      },
    )
    expect(oversizedStreamRes.status).toBe(413)
    expect(((await oversizedStreamRes.json()) as { error?: { code?: string } }).error?.code).toBe(
      'PAYLOAD_TOO_LARGE',
    )
    expect(fetchSpy).not.toHaveBeenCalled()
  })

  it('hardens /apps/* redirects and handoff/auth URL validators against traversal and XSS', () => {
    expect(buildAppsRedirectLocation('studio', 'https://creators.usedante.app/apps/studio?tab=1')).toBe(
      '/app/studio?tab=1',
    )
    expect(buildAppsRedirectLocation('../admin', 'https://creators.usedante.app/apps/../admin')).toBe('/app')
    expect(
      buildAppsRedirectLocation('%2e%2e/admin', 'https://creators.usedante.app/apps/%2e%2e/admin'),
    ).toBe('/app')
    expect(buildAppsRedirectLocation('studio\r\nSet-Cookie: x=1', 'https://creators.usedante.app/apps/studio')).toBe(
      '/app',
    )
    expect(buildSafeAppTarget('/apps/security', '?code=ABC123')).toBe('/app/security?code=ABC123')
    expect(buildSafeAppTarget('/apps/..%2fadmin', '', 'https://creators.usedante.app/apps/..%2fadmin')).toBe(
      '/app',
    )

    // Handoff URL sanitizer
    expect(sanitizeHandoffDownloadUrl('/api/v1/handoff/tok123?format=fcpxml')).toBe(
      '/api/v1/handoff/tok123?format=fcpxml',
    )
    expect(
      sanitizeHandoffDownloadUrl('https://exports.r2.cloudflarestorage.com/pack.fcpxml?sig=abc'),
    ).toBe('https://exports.r2.cloudflarestorage.com/pack.fcpxml?sig=abc')
    expect(sanitizeHandoffDownloadUrl('https://api.usedante.app/v1/handoff/tok123')).toBe(
      'https://api.usedante.app/v1/handoff/tok123',
    )
    expect(sanitizeHandoffDownloadUrl('javascript:alert(1)')).toBeNull()
    expect(sanitizeHandoffDownloadUrl('data:text/html,<script>alert(1)</script>')).toBeNull()
    expect(sanitizeHandoffDownloadUrl('http://api.usedante.app/v1/handoff/tok123')).toBeNull()
    expect(sanitizeHandoffDownloadUrl('https://evil.example.com/pack.fcpxml')).toBeNull()
    expect(sanitizeHandoffDownloadUrl('/api/v1/handoff/../admin')).toBeNull()

    // Auth redirect validator
    expect(isSafeAuthRedirectUrl('/app')).toBe(true)
    expect(isSafeAuthRedirectUrl('/app/security?step=2')).toBe(true)
    expect(isSafeAuthRedirectUrl('https://appleid.apple.com/auth/authorize')).toBe(true)
    expect(isSafeAuthRedirectUrl('javascript:alert(1)')).toBe(false)
    expect(isSafeAuthRedirectUrl('data:text/html,evil')).toBe(false)
    expect(isSafeAuthRedirectUrl('vbscript:msgbox(1)')).toBe(false)
    expect(isSafeAuthRedirectUrl('//evil.example.com/phish')).toBe(false)
    expect(isSafeAuthRedirectUrl('http://evil.example.com/phish')).toBe(false)
  })
})

describe('Better Auth Teams, Account Deletion & Session Revocation', () => {
  it('supports full Better Auth Teams lifecycle, activeTeamId JWT claim, team.member_removed hook, and allowRemovingAllTeams=false', async () => {
    const emittedEvents: BetterAuthLifecycleEvent[] = []
    const auth = createTestAuth({
      lifecycleEventEmitter: (event) => {
        emittedEvents.push(event)
      },
    })

    const signUpOwner = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/sign-up/email`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL },
        body: JSON.stringify({
          name: 'Team Owner',
          email: 'team-owner@usedante.app',
          password: 'SuperSecureStudioPassword!2026',
        }),
      }),
    )
    expect(signUpOwner.status).toBe(200)
    const ownerBody = (await signUpOwner.json()) as { user?: { id?: string } }
    const ownerId = ownerBody.user?.id ?? ''
    expect(ownerId).toBeTruthy()
    const ownerCookie = extractCookieHeader(signUpOwner)
    const ownerSessionTokenCookie =
      ownerCookie
        .split(';')
        .map((pair) => pair.trim())
        .find((pair) => pair.startsWith('better-auth.session_token=')) ?? ownerCookie

    const signUpMember = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/sign-up/email`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL },
        body: JSON.stringify({
          name: 'Team Editor',
          email: 'team-editor@usedante.app',
          password: 'SuperSecureStudioPassword!2026',
        }),
      }),
    )
    expect(signUpMember.status).toBe(200)
    const memberBody = (await signUpMember.json()) as { user?: { id?: string } }
    const memberUserId = memberBody.user?.id ?? ''
    expect(memberUserId).toBeTruthy()

    const createOrgRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/organization/create`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          Cookie: ownerSessionTokenCookie,
        },
        body: JSON.stringify({ name: 'Teams Studio', slug: 'teams-studio' }),
      }),
    )
    expect(createOrgRes.status).toBe(200)
    const orgBody = (await createOrgRes.json()) as { id?: string }
    const orgId = orgBody.id ?? ''
    expect(orgId).toBeTruthy()

    await auth.api.addMember({
      body: { organizationId: orgId, userId: memberUserId, role: 'editor' },
    })

    // 1. Create a new team
    const createTeamRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/organization/create-team`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          Cookie: ownerSessionTokenCookie,
        },
        body: JSON.stringify({ name: 'Production Desk', organizationId: orgId }),
      }),
    )
    expect(createTeamRes.status).toBe(200)
    const createdTeam = (await createTeamRes.json()) as { id?: string; name?: string }
    const teamId = createdTeam.id ?? ''
    expect(teamId).toBeTruthy()
    expect(createdTeam.name).toBe('Production Desk')

    // 2. List teams includes both the default team and Production Desk
    const listTeamsRes = await auth.handler(
      new Request(
        `${TEST_BASE_URL}/api/auth/organization/list-teams?organizationId=${encodeURIComponent(orgId)}`,
        {
          method: 'GET',
          headers: { Origin: TEST_BASE_URL, Cookie: ownerSessionTokenCookie },
        },
      ),
    )
    expect(listTeamsRes.status).toBe(200)
    const teamsList = (await listTeamsRes.json()) as Array<{ id?: string; name?: string }>
    expect(teamsList.length).toBeGreaterThanOrEqual(2)
    expect(teamsList.some((t) => t.id === teamId && t.name === 'Production Desk')).toBe(true)

    // 3. Add owner & member to the new team
    for (const userId of [ownerId, memberUserId]) {
      const addRes = await auth.handler(
        new Request(`${TEST_BASE_URL}/api/auth/organization/add-team-member`, {
          method: 'POST',
          headers: {
            'Content-Type': 'application/json',
            Origin: TEST_BASE_URL,
            Cookie: ownerSessionTokenCookie,
          },
          body: JSON.stringify({ teamId, userId }),
        }),
      )
      expect(addRes.status).toBe(200)
    }

    // 4. Set active team & verify JWT contains team_id
    const setActiveTeamRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/organization/set-active-team`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          Cookie: ownerSessionTokenCookie,
        },
        body: JSON.stringify({ teamId }),
      }),
    )
    expect(setActiveTeamRes.status).toBe(200)

    const tokenRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/token`, {
        method: 'GET',
        headers: { Origin: TEST_BASE_URL, Cookie: ownerSessionTokenCookie },
      }),
    )
    expect(tokenRes.status).toBe(200)
    const tokenBody = (await tokenRes.json()) as { token?: string }
    const jwtPayload = JSON.parse(
      Buffer.from((tokenBody.token ?? '').split('.')[1] ?? '', 'base64url').toString('utf8'),
    ) as Record<string, unknown>
    expect(jwtPayload.org_id).toBe(orgId)
    expect(jwtPayload.team_id).toBe(teamId)

    // 5. Remove team member -> emits team.member_removed lifecycle event with team_id
    const removeTeamMemberRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/organization/remove-team-member`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          Cookie: ownerSessionTokenCookie,
        },
        body: JSON.stringify({ teamId, userId: memberUserId }),
      }),
    )
    expect(removeTeamMemberRes.status).toBe(200)
    expect(
      emittedEvents.some(
        (ev) =>
          ev.type === 'team.member_removed' &&
          ev.user_id === memberUserId &&
          ev.org_id === orgId &&
          ev.team_id === teamId,
      ),
    ).toBe(true)

    // 6. Removing the active team is forbidden (403); clearing activeTeamId allows removing it,
    // while removing the final remaining team is blocked (allowRemovingAllTeams: false)
    const removeWhileActiveRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/organization/remove-team`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          Cookie: ownerSessionTokenCookie,
        },
        body: JSON.stringify({ teamId, organizationId: orgId }),
      }),
    )
    expect(removeWhileActiveRes.status).toBe(403)

    const clearActiveTeamRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/organization/set-active-team`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          Cookie: ownerSessionTokenCookie,
        },
        body: JSON.stringify({ teamId: null }),
      }),
    )
    expect(clearActiveTeamRes.status).toBe(200)

    const removeTeamRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/organization/remove-team`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          Cookie: ownerSessionTokenCookie,
        },
        body: JSON.stringify({ teamId, organizationId: orgId }),
      }),
    )
    expect(removeTeamRes.status).toBe(200)

    const listAfterRemoveRes = await auth.handler(
      new Request(
        `${TEST_BASE_URL}/api/auth/organization/list-teams?organizationId=${encodeURIComponent(orgId)}`,
        {
          method: 'GET',
          headers: { Origin: TEST_BASE_URL, Cookie: ownerSessionTokenCookie },
        },
      ),
    )
    const remainingTeams = (await listAfterRemoveRes.json()) as Array<{ id?: string }>
    expect(remainingTeams).toHaveLength(1)
    expect(remainingTeams.some((t) => t.id === teamId)).toBe(false)

    const removeLastTeamRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/organization/remove-team`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          Cookie: ownerSessionTokenCookie,
        },
        body: JSON.stringify({ teamId: remainingTeams[0]?.id, organizationId: orgId }),
      }),
    )
    expect(removeLastTeamRes.status).toBe(400)
  })

  it('deletes cloud account via POST /api/auth/delete-user, emits user.deleted, invalidates session, and supports verification email mode', async () => {
    const emittedEvents: BetterAuthLifecycleEvent[] = []
    const auth = createTestAuth({
      lifecycleEventEmitter: (event) => {
        emittedEvents.push(event)
      },
    })

    const signUpRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/sign-up/email`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL },
        body: JSON.stringify({
          name: 'Delete Me',
          email: 'delete-me@usedante.app',
          password: 'SuperSecureStudioPassword!2026',
        }),
      }),
    )
    expect(signUpRes.status).toBe(200)
    const signUpBody = (await signUpRes.json()) as { user?: { id?: string } }
    const userId = signUpBody.user?.id ?? ''
    expect(userId).toBeTruthy()
    const cookieHeader = extractCookieHeader(signUpRes)
    const sessionTokenCookie =
      cookieHeader
        .split(';')
        .map((pair) => pair.trim())
        .find((pair) => pair.startsWith('better-auth.session_token=')) ?? cookieHeader

    const deleteRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/delete-user`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          Cookie: sessionTokenCookie,
        },
        body: JSON.stringify({
          password: 'SuperSecureStudioPassword!2026',
          callbackURL: '/app',
        }),
      }),
    )
    expect(deleteRes.status).toBe(200)
    const deleteBody = (await deleteRes.json()) as { success?: boolean }
    expect(deleteBody.success).toBe(true)

    expect(
      emittedEvents.some((ev) => ev.type === 'user.deleted' && ev.user_id === userId),
    ).toBe(true)

    const sessionAfterDelete = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/get-session`, {
        method: 'GET',
        headers: { Origin: TEST_BASE_URL, Cookie: sessionTokenCookie },
      }),
    )
    expect(sessionAfterDelete.status).toBe(200)
    expect(await sessionAfterDelete.json()).toBeNull()

    // Also verify requireDeleteAccountVerification sends verification email instead of deleting immediately
    const deleteDeliveries: DeleteAccountDeliveryPayload[] = []
    const verifiedAuth = createTestAuth({
      requireDeleteAccountVerification: true,
      emailTransport: {
        sendDeleteAccountVerification: (payload) => {
          deleteDeliveries.push(payload)
        },
      },
    })
    const signUpRes2 = await verifiedAuth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/sign-up/email`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL },
        body: JSON.stringify({
          name: 'Verified Delete',
          email: 'verify-delete@usedante.app',
          password: 'SuperSecureStudioPassword!2026',
        }),
      }),
    )
    expect(signUpRes2.status).toBe(200)
    const cookie2 = extractCookieHeader(signUpRes2)
    const deleteReq2 = await verifiedAuth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/delete-user`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          Cookie: cookie2,
        },
        body: JSON.stringify({
          password: 'SuperSecureStudioPassword!2026',
          callbackURL: '/app',
        }),
      }),
    )
    expect(deleteReq2.status).toBe(200)
    expect(deleteDeliveries).toHaveLength(1)
    expect(deleteDeliveries[0]?.email).toBe('verify-delete@usedante.app')
    expect(deleteDeliveries[0]?.token).toBeTruthy()
  })

  it('revokes all active sessions cleanly via POST /api/auth/revoke-sessions', async () => {
    const auth = createTestAuth()

    const signUpRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/sign-up/email`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL },
        body: JSON.stringify({
          name: 'Multi Device User',
          email: 'multi-device@usedante.app',
          password: 'SuperSecureStudioPassword!2026',
        }),
      }),
    )
    expect(signUpRes.status).toBe(200)

    const signIn1 = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/sign-in/email`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL },
        body: JSON.stringify({
          email: 'multi-device@usedante.app',
          password: 'SuperSecureStudioPassword!2026',
        }),
      }),
    )
    expect(signIn1.status).toBe(200)
    const tokenCookie1 =
      extractCookieHeader(signIn1)
        .split(';')
        .map((pair) => pair.trim())
        .find((pair) => pair.startsWith('better-auth.session_token=')) ?? ''
    expect(tokenCookie1).toContain('better-auth.session_token=')

    const signIn2 = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/sign-in/email`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL },
        body: JSON.stringify({
          email: 'multi-device@usedante.app',
          password: 'SuperSecureStudioPassword!2026',
        }),
      }),
    )
    expect(signIn2.status).toBe(200)
    const tokenCookie2 =
      extractCookieHeader(signIn2)
        .split(';')
        .map((pair) => pair.trim())
        .find((pair) => pair.startsWith('better-auth.session_token=')) ?? ''
    expect(tokenCookie2).toContain('better-auth.session_token=')
    expect(tokenCookie2).not.toBe(tokenCookie1)

    const revokeAllRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/revoke-sessions`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          Cookie: tokenCookie1,
        },
        body: JSON.stringify({}),
      }),
    )
    expect(revokeAllRes.status).toBe(200)
    const revokeBody = (await revokeAllRes.json()) as { status?: boolean }
    expect(revokeBody.status).toBe(true)

    for (const cookie of [tokenCookie1, tokenCookie2]) {
      const checkRes = await auth.handler(
        new Request(`${TEST_BASE_URL}/api/auth/get-session`, {
          method: 'GET',
          headers: { Origin: TEST_BASE_URL, Cookie: cookie },
        }),
      )
      expect(checkRes.status).toBe(200)
      expect(await checkRes.json()).toBeNull()
    }
  })

  it('sends HTML-escaped transactional emails via createResendEmailTransport and fails safely on non-2xx', async () => {
    expect(() => createResendEmailTransport({ apiKey: '   ' })).toThrow(/RESEND_API_KEY/)

    const sentRequests: Array<{
      url: string
      init?: RequestInit
      body: { from: string; to: string[]; subject: string; html: string; text: string }
    }> = []

    const mockFetch = vi.fn(async (input: RequestInfo | URL, init?: RequestInit) => {
      const parsedBody = JSON.parse(String(init?.body ?? '{}')) as {
        from: string
        to: string[]
        subject: string
        html: string
        text: string
      }
      sentRequests.push({
        url: String(input),
        init,
        body: parsedBody,
      })
      return new Response(JSON.stringify({ id: 're_test_123' }), {
        status: 200,
        headers: { 'Content-Type': 'application/json' },
      })
    }) as unknown as typeof fetch

    const transport = createResendEmailTransport({
      apiKey: 're_live_secret_token_value',
      fetchImpl: mockFetch,
    })

    await transport.sendMagicLink({
      email: 'creator@usedante.app',
      url: 'https://creators.usedante.app/api/auth/magic-link/verify?token=abc&next="><script>alert(1)</script>',
      token: 'abc',
    })
    await transport.sendVerificationOTP({
      email: 'creator@usedante.app',
      otp: '123456',
      type: 'sign-in',
    })
    await transport.sendVerificationEmail({
      email: 'creator@usedante.app',
      url: 'https://creators.usedante.app/verify?token=v1',
      token: 'v1',
      userId: 'usr_1',
    })
    await transport.sendPasswordReset({
      email: 'creator@usedante.app',
      url: 'https://creators.usedante.app/app/reset-password?token=r1',
      token: 'r1',
      userId: 'usr_1',
    })
    await transport.sendOrganizationInvitation({
      id: 'inv_<1>',
      email: 'invitee@usedante.app',
      role: 'editor',
      organizationId: 'org_1',
      organizationName: 'Studio <img src=x onerror=alert(1)>\r\nInjected',
      inviterEmail: 'owner@usedante.app',
    })
    await transport.sendDeleteAccountVerification({
      email: 'creator@usedante.app',
      url: 'https://creators.usedante.app/delete?token=d1',
      token: 'd1',
      userId: 'usr_1',
    })

    expect(sentRequests).toHaveLength(6)
    for (const req of sentRequests) {
      expect(req.url).toBe(RESEND_API_URL)
      expect(req.init?.method).toBe('POST')
      expect(req.init?.redirect).toBe('manual')
      const headers = new Headers(req.init?.headers)
      expect(headers.get('authorization')).toBe('Bearer re_live_secret_token_value')
      expect(req.body.from).toBe(DEFAULT_DANTE_EMAIL_FROM)
    }

    // Magic link URL must be HTML-escaped (zero unescaped <script> tag)
    expect(sentRequests[0]?.body.html).not.toContain('<script>')
    expect(sentRequests[0]?.body.html).toContain('&lt;script&gt;')

    // Organization invitation must escape HTML and strip CRLF from subject
    expect(sentRequests[4]?.body.subject).not.toContain('\r')
    expect(sentRequests[4]?.body.subject).not.toContain('\n')
    expect(sentRequests[4]?.body.html).not.toContain('<img')
    expect(sentRequests[4]?.body.html).toContain('&lt;img src=x onerror=alert(1)&gt;')

    // Non-2xx response must throw safely without leaking the API key
    const failingTransport = createResendEmailTransport({
      apiKey: 're_super_secret_do_not_leak',
      fetchImpl: vi.fn(async () => new Response('rate limited', { status: 429 })) as unknown as typeof fetch,
    })
    await expect(
      failingTransport.sendMagicLink({
        email: 'creator@usedante.app',
        url: 'https://creators.usedante.app/verify',
        token: 'tok',
      }),
    ).rejects.toThrow(/HTTP 429/)
    try {
      await failingTransport.sendMagicLink({
        email: 'creator@usedante.app',
        url: 'https://creators.usedante.app/verify',
        token: 'tok',
      })
    } catch (err) {
      expect(String(err)).not.toContain('re_super_secret_do_not_leak')
    }
  })

  it('enforces auth and RBAC on handleScimGenerateToken (401 unauth, 403 editor/creator, 200 owner/admin with rotation)', async () => {
    const auth = createTestAuth()

    // Non-POST rejected with 405
    const getRes = await handleScimGenerateToken(
      new Request(`${TEST_BASE_URL}/api/auth/scim/generate-token`, { method: 'GET' }),
      auth,
    )
    expect(getRes.status).toBe(405)
    expect(getRes.headers.get('Allow')).toBe('POST')

    // Unauthenticated rejected with 401 (with valid same-origin CSRF headers)
    const unauthRes = await handleScimGenerateToken(
      new Request(`${TEST_BASE_URL}/api/auth/scim/generate-token`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          'Sec-Fetch-Site': 'same-origin',
        },
        body: JSON.stringify({ organizationId: 'org-any' }),
      }),
      auth,
    )
    expect(unauthRes.status).toBe(401)
    expect(unauthRes.headers.get('Cache-Control')).toBe('no-store')
    expect(unauthRes.headers.get('X-Content-Type-Options')).toBe('nosniff')

    // Sign up owner, admin, creator, and editor users
    const signUp = async (name: string, email: string) => {
      const res = await auth.handler(
        new Request(`${TEST_BASE_URL}/api/auth/sign-up/email`, {
          method: 'POST',
          headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL },
          body: JSON.stringify({
            name,
            email,
            password: 'SuperSecureStudioPassword!2026',
          }),
        }),
      )
      expect(res.status).toBe(200)
      const body = (await res.json()) as { user?: { id?: string } }
      return { userId: body.user?.id ?? '', cookie: extractCookieHeader(res) }
    }

    const owner = await signUp('SCIM Owner', 'scim-owner@usedante.app')
    const adminUser = await signUp('SCIM Admin', 'scim-admin@usedante.app')
    const creator = await signUp('SCIM Creator', 'scim-creator@usedante.app')
    const editor = await signUp('SCIM Editor', 'scim-editor@usedante.app')

    // Create organization as owner
    const createOrgRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/organization/create`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          Cookie: owner.cookie,
        },
        body: JSON.stringify({ name: 'SCIM Studio', slug: 'scim-studio' }),
      }),
    )
    expect(createOrgRes.status).toBe(200)
    const orgBody = (await createOrgRes.json()) as { id?: string }
    const orgId = orgBody.id ?? ''
    expect(orgId).toBeTruthy()

    await auth.api.addMember({
      body: { organizationId: orgId, userId: adminUser.userId, role: 'admin' },
    })
    await auth.api.addMember({
      body: { organizationId: orgId, userId: creator.userId, role: 'creator' },
    })
    await auth.api.addMember({
      body: { organizationId: orgId, userId: editor.userId, role: 'editor' },
    })

    // Creator -> 403
    const creatorRes = await handleScimGenerateToken(
      new Request(`${TEST_BASE_URL}/api/auth/scim/generate-token`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          Cookie: creator.cookie,
        },
        body: JSON.stringify({ organizationId: orgId }),
      }),
      auth,
    )
    expect(creatorRes.status).toBe(403)

    // Editor -> 403
    const editorRes = await handleScimGenerateToken(
      new Request(`${TEST_BASE_URL}/api/auth/scim/generate-token`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          Cookie: editor.cookie,
        },
        body: JSON.stringify({ organizationId: orgId }),
      }),
      auth,
    )
    expect(editorRes.status).toBe(403)

    // Owner -> 200 creates managed SCIM connection & returns token
    const ownerRes = await handleScimGenerateToken(
      new Request(`${TEST_BASE_URL}/api/auth/scim/generate-token`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          Cookie: owner.cookie,
        },
        body: JSON.stringify({ organizationId: orgId, providerId: 'okta-scim' }),
      }),
      auth,
    )
    expect(ownerRes.status).toBe(200)
    expect(ownerRes.headers.get('Cache-Control')).toBe('no-store')
    expect(ownerRes.headers.get('X-Content-Type-Options')).toBe('nosniff')
    const ownerPayload = (await ownerRes.json()) as ScimGenerateTokenResponse
    expect(ownerPayload.scimToken).toBeTruthy()
    expect(ownerPayload.connectionId).toBeTruthy()
    expect(ownerPayload.providerId).toBe('okta-scim')
    expect(ownerPayload.organizationId).toBe(orgId)

    // Admin -> 200 rotates credential on the same managed SCIM connection
    const adminRes = await handleScimGenerateToken(
      new Request(`${TEST_BASE_URL}/api/auth/scim/generate-token`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          Cookie: adminUser.cookie,
        },
        body: JSON.stringify({ organizationId: orgId }),
      }),
      auth,
    )
    expect(adminRes.status).toBe(200)
    const adminPayload = (await adminRes.json()) as ScimGenerateTokenResponse
    expect(adminPayload.scimToken).toBeTruthy()
    expect(adminPayload.scimToken).not.toBe(ownerPayload.scimToken)
    expect(adminPayload.connectionId).toBe(ownerPayload.connectionId)
    expect(adminPayload.organizationId).toBe(orgId)
  })

  it('promotes session mfaVerified=true after real RFC 6238 /two-factor/verify-totp and embeds mfa_verified=true in JWT', async () => {
    const decodeBase32 = (raw: string): Buffer => {
      const alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ234567'
      const cleaned = raw.toUpperCase().replace(/=+$/, '').replace(/\s+/g, '')
      let bits = 0
      let value = 0
      const out: number[] = []
      for (const ch of cleaned) {
        const idx = alphabet.indexOf(ch)
        if (idx === -1) continue
        value = (value << 5) | idx
        bits += 5
        if (bits >= 8) {
          out.push((value >>> (bits - 8)) & 0xff)
          bits -= 8
        }
      }
      return Buffer.from(out)
    }

    const generateRfc6238Totp = (base32Secret: string): string => {
      const key = decodeBase32(base32Secret)
      const counter = Math.floor(Date.now() / 1000 / 30)
      const counterBuf = Buffer.alloc(8)
      counterBuf.writeUInt32BE(Math.floor(counter / 0x100000000), 0)
      counterBuf.writeUInt32BE(counter >>> 0, 4)
      const digest = createHmac('sha1', key).update(counterBuf).digest()
      const offset = (digest[digest.length - 1] ?? 0) & 0x0f
      const code =
        (((digest[offset] ?? 0) & 0x7f) << 24) |
        (((digest[offset + 1] ?? 0) & 0xff) << 16) |
        (((digest[offset + 2] ?? 0) & 0xff) << 8) |
        ((digest[offset + 3] ?? 0) & 0xff)
      return String(code % 1_000_000).padStart(6, '0')
    }

    const auth = createTestAuth()
    const signUpRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/sign-up/email`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL },
        body: JSON.stringify({
          name: 'TOTP Creator',
          email: 'totp-creator@usedante.app',
          password: 'SuperSecureStudioPassword!2026',
        }),
      }),
    )
    expect(signUpRes.status).toBe(200)
    const initialCookie = extractCookieHeader(signUpRes)

    // Enable 2FA TOTP
    const enableRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/two-factor/enable`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          Cookie: initialCookie,
        },
        body: JSON.stringify({ password: 'SuperSecureStudioPassword!2026' }),
      }),
    )
    expect(enableRes.status).toBe(200)
    const enableBody = (await enableRes.json()) as { totpURI?: string; backupCodes?: string[] }
    expect(enableBody.totpURI).toBeTruthy()
    const secret = new URL(enableBody.totpURI ?? '').searchParams.get('secret') ?? ''
    expect(secret.length).toBeGreaterThanOrEqual(16)

    // Verify real RFC 6238 TOTP code on initial enrollment
    const totpCode = generateRfc6238Totp(secret)
    const verifyRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/two-factor/verify-totp`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          Cookie: initialCookie,
        },
        body: JSON.stringify({ code: totpCode }),
      }),
    )
    expect(verifyRes.status).toBe(200)
    const postVerifyCookie = extractCookieHeader(verifyRes) || initialCookie

    // Mint JWT and verify mfa_verified is promoted to true
    const tokenRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/token`, {
        method: 'GET',
        headers: { Origin: TEST_BASE_URL, Cookie: postVerifyCookie },
      }),
    )
    expect(tokenRes.status).toBe(200)
    const tokenBody = (await tokenRes.json()) as { token?: string }
    const jwtPayload = JSON.parse(
      Buffer.from((tokenBody.token ?? '').split('.')[1] ?? '', 'base64url').toString('utf8'),
    ) as Record<string, unknown>
    expect(jwtPayload.mfa_verified).toBe(true)

    // Full 2FA sign-in flow: password -> twoFactorRedirect -> verify-totp -> JWT mfa_verified=true
    const signInRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/sign-in/email`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL },
        body: JSON.stringify({
          email: 'totp-creator@usedante.app',
          password: 'SuperSecureStudioPassword!2026',
        }),
      }),
    )
    expect(signInRes.status).toBe(200)
    const signInBody = (await signInRes.json()) as { twoFactorRedirect?: boolean }
    expect(signInBody.twoFactorRedirect).toBe(true)
    const twoFactorCookie = extractCookieHeader(signInRes)
    expect(twoFactorCookie).toBeTruthy()

    const signInVerifyRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/two-factor/verify-totp`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          Cookie: twoFactorCookie,
        },
        body: JSON.stringify({ code: generateRfc6238Totp(secret) }),
      }),
    )
    expect(signInVerifyRes.status).toBe(200)
    const mfaSessionCookie = extractCookieHeader(signInVerifyRes)
    expect(mfaSessionCookie).toContain('better-auth.session_token=')

    const signInTokenRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/token`, {
        method: 'GET',
        headers: { Origin: TEST_BASE_URL, Cookie: mfaSessionCookie },
      }),
    )
    expect(signInTokenRes.status).toBe(200)
    const signInTokenBody = (await signInTokenRes.json()) as { token?: string }
    const signInJwtPayload = JSON.parse(
      Buffer.from((signInTokenBody.token ?? '').split('.')[1] ?? '', 'base64url').toString('utf8'),
    ) as Record<string, unknown>
    expect(signInJwtPayload.mfa_verified).toBe(true)
  })

  it('completes end-to-end password reset flow via request-password-reset and reset-password', async () => {
    const resetDeliveries: PasswordResetEmailPayload[] = []
    const auth = createTestAuth({
      emailTransport: {
        sendPasswordReset: (payload) => {
          resetDeliveries.push(payload)
        },
      },
    })

    const oldPassword = 'InitialStudioPassword!2026'
    const newPassword = 'RotatedStudioPassword#2027'

    const signUpRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/sign-up/email`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL },
        body: JSON.stringify({
          name: 'Reset Creator',
          email: 'reset-creator@usedante.app',
          password: oldPassword,
        }),
      }),
    )
    expect(signUpRes.status).toBe(200)

    const requestResetRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/request-password-reset`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL },
        body: JSON.stringify({
          email: 'reset-creator@usedante.app',
          redirectTo: `${TEST_BASE_URL}/app/reset-password`,
        }),
      }),
    )
    expect(requestResetRes.status).toBe(200)
    expect(resetDeliveries).toHaveLength(1)
    const resetToken = resetDeliveries[0]?.token ?? ''
    expect(resetToken.length).toBeGreaterThan(8)

    const resetRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/reset-password`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL },
        body: JSON.stringify({
          token: resetToken,
          newPassword,
        }),
      }),
    )
    expect(resetRes.status).toBe(200)

    // Old password must now fail
    const oldSignIn = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/sign-in/email`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL },
        body: JSON.stringify({
          email: 'reset-creator@usedante.app',
          password: oldPassword,
        }),
      }),
    )
    expect(oldSignIn.status).toBe(401)

    // New password must succeed
    const newSignIn = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/sign-in/email`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL },
        body: JSON.stringify({
          email: 'reset-creator@usedante.app',
          password: newPassword,
        }),
      }),
    )
    expect(newSignIn.status).toBe(200)
  })

  it('proxies WebSocket upgrades strictly on /api/v1/director/<roomId>/ws with Origin validation and header preservation', async () => {
    const captured: { url: string; headers: Headers | null } = {
      url: '',
      headers: null,
    }
    const fakeWsResponse = {
      status: 101,
      statusText: 'Switching Protocols',
      headers: new Headers({
        Upgrade: 'websocket',
        Connection: 'Upgrade',
        'Sec-WebSocket-Accept': 's3pPLMBiTxaQ9kYGzzhZRbK+xOo=',
      }),
      webSocket: {},
    } as unknown as Response

    const mockFetch = vi.fn(async (input: RequestInfo | URL, init?: RequestInit) => {
      captured.url = String(input)
      captured.headers = new Headers(init?.headers)
      return fakeWsResponse
    }) as unknown as typeof fetch

    // Trusted first-party Origin -> forwarded with WS handshake headers preserved and secrets/cookies stripped
    const wsReq = new Request('https://creators.usedante.app/api/v1/director/room-1/ws', {
      method: 'GET',
      headers: {
        Origin: 'https://creators.usedante.app',
        Upgrade: 'websocket',
        Connection: 'Upgrade',
        'Sec-WebSocket-Key': 'dGhlIHNhbXBsZSBub25jZQ==',
        'Sec-WebSocket-Version': '13',
        'Sec-WebSocket-Protocol': 'dante-director-v1',
        Cookie: 'better-auth.session_token=secret-cookie-value',
        'X-Internal-Service-Secret': 'forged-secret',
        'X-Dante-Auth-Signature': 'forged-sig',
      },
    })

    const resolveWsJwtSpy = vi.fn(async () => 'should-not-be-injected-on-ws')
    const wsRes = await proxyGoApiRequest(wsReq, {
      origin: DEFAULT_GO_API_ORIGIN,
      isProd: true,
      fetchImpl: mockFetch,
      resolveSessionJwt: resolveWsJwtSpy,
    })
    expect(wsRes.status).toBe(101)
    expect(captured.url).toBe('https://api.usedante.app/v1/director/rooms/room-1/ws')
    expect(resolveWsJwtSpy).not.toHaveBeenCalled()
    expect(captured.headers).not.toBeNull()
    expect(captured.headers?.get('authorization')).toBeNull()
    expect(captured.headers?.get('upgrade')).toBe('websocket')
    expect(captured.headers?.get('connection')).toBe('Upgrade')
    expect(captured.headers?.get('sec-websocket-key')).toBe('dGhlIHNhbXBsZSBub25jZQ==')
    expect(captured.headers?.get('sec-websocket-version')).toBe('13')
    expect(captured.headers?.get('sec-websocket-protocol')).toBe('dante-director-v1')
    expect(captured.headers?.get('cookie')).toBeNull()
    expect(captured.headers?.get('x-internal-service-secret')).toBeNull()
    expect(captured.headers?.get('x-dante-auth-signature')).toBeNull()

    // Canonical /api/v1/director/rooms/<roomId>/ws path also accepted and rewritten cleanly
    const canonicalWsRes = await proxyGoApiRequest(
      new Request('https://creators.usedante.app/api/v1/director/rooms/room-2/ws', {
        method: 'GET',
        headers: {
          Origin: 'https://creators.usedante.app',
          Upgrade: 'websocket',
          Connection: 'Upgrade',
          'Sec-WebSocket-Key': 'dGhlIHNhbXBsZSBub25jZQ==',
          'Sec-WebSocket-Version': '13',
          Cookie: 'better-auth.session_token=secret-cookie-value',
        },
      }),
      {
        origin: DEFAULT_GO_API_ORIGIN,
        isProd: true,
        fetchImpl: mockFetch,
        resolveSessionJwt: resolveWsJwtSpy,
      },
    )
    expect(canonicalWsRes.status).toBe(101)
    expect(captured.url).toBe('https://api.usedante.app/v1/director/rooms/room-2/ws')
    expect(resolveWsJwtSpy).not.toHaveBeenCalled()
    expect(captured.headers?.get('authorization')).toBeNull()

    // Untrusted Origin -> 403 CSWSH rejection without hitting upstream
    const evilFetch = vi.fn() as unknown as typeof fetch
    const evilOriginRes = await proxyGoApiRequest(
      new Request('https://creators.usedante.app/api/v1/director/room-1/ws', {
        method: 'GET',
        headers: {
          Origin: 'https://evil.example',
          Upgrade: 'websocket',
          Connection: 'Upgrade',
          'Sec-WebSocket-Key': 'dGhlIHNhbXBsZSBub25jZQ==',
          'Sec-WebSocket-Version': '13',
        },
      }),
      {
        origin: DEFAULT_GO_API_ORIGIN,
        isProd: true,
        fetchImpl: evilFetch,
      },
    )
    expect(evilOriginRes.status).toBe(403)
    expect(evilFetch).not.toHaveBeenCalled()

    // Missing Origin -> 403 rejection
    const missingOriginRes = await proxyGoApiRequest(
      new Request('https://creators.usedante.app/api/v1/director/room-1/ws', {
        method: 'GET',
        headers: {
          Upgrade: 'websocket',
          Connection: 'Upgrade',
          'Sec-WebSocket-Key': 'dGhlIHNhbXBsZSBub25jZQ==',
          'Sec-WebSocket-Version': '13',
        },
      }),
      {
        origin: DEFAULT_GO_API_ORIGIN,
        isProd: true,
        fetchImpl: evilFetch,
      },
    )
    expect(missingOriginRes.status).toBe(403)
    expect(evilFetch).not.toHaveBeenCalled()

    // Non-director path -> 403 rejection
    const nonDirectorWsRes = await proxyGoApiRequest(
      new Request('https://creators.usedante.app/api/v1/sync', {
        method: 'GET',
        headers: {
          Origin: 'https://creators.usedante.app',
          Upgrade: 'websocket',
          Connection: 'Upgrade',
          'Sec-WebSocket-Key': 'dGhlIHNhbXBsZSBub25jZQ==',
          'Sec-WebSocket-Version': '13',
        },
      }),
      {
        origin: DEFAULT_GO_API_ORIGIN,
        isProd: true,
        fetchImpl: evilFetch,
      },
    )
    expect(nonDirectorWsRes.status).toBe(403)
    expect(evilFetch).not.toHaveBeenCalled()
  })

  it('promotes SSO authMethod on 302 redirect callback with newSession and blocks SSO-bypass session elevation (P0-1)', async () => {
    const memoryDb: Record<string, unknown[]> = {}
    const auth = createTestAuth({ memoryDb })

    // 1. Sign up a password user and verify initial session has authMethod='email'
    const signUpRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/sign-up/email`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL },
        body: JSON.stringify({
          name: 'SSO Guard User',
          email: 'sso-guard@usedante.app',
          password: 'SuperSecureStudioPassword!2026',
        }),
      }),
    )
    expect(signUpRes.status).toBe(200)
    const passwordCookie = extractCookieHeader(signUpRes)
    const sessionsTable = (memoryDb.session ?? []) as Array<Record<string, unknown>>
    expect(sessionsTable).toHaveLength(1)
    const passwordSession = sessionsTable[0]
    expect(passwordSession?.authMethod).toBe('email')

    // 2. Attack test (b): Signed-in password user hits GET /api/auth/sso/saml2/sp/acs/okta
    // MUST NOT promote their existing password session to authMethod='sso'
    const acsBypassRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/sso/saml2/sp/acs/okta`, {
        method: 'GET',
        headers: {
          Origin: TEST_BASE_URL,
          Cookie: passwordCookie,
        },
      }),
    )
    expect([302, 400, 404, 405]).toContain(acsBypassRes.status)
    expect(passwordSession?.authMethod).toBe('email')
    expect(passwordSession?.ssoProvider).toBeUndefined()

    const afterBypassTokenRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/token`, {
        method: 'GET',
        headers: { Origin: TEST_BASE_URL, Cookie: passwordCookie },
      }),
    )
    expect(afterBypassTokenRes.status).toBe(200)
    const afterBypassToken = ((await afterBypassTokenRes.json()) as { token?: string }).token ?? ''
    const afterBypassPayload = JSON.parse(
      Buffer.from(afterBypassToken.split('.')[1] ?? '', 'base64url').toString('utf8'),
    ) as Record<string, unknown>
    expect(afterBypassPayload.auth_method).toBe('email')
    expect(afterBypassPayload.sso_provider).toBeUndefined()

    // 3. Invoke hooks.after directly with 302 APIError ('FOUND') on /sso/saml2/sp/acs/:providerId:
    // (b-ii) Carrying ONLY ctx.context.session (no newSession) MUST NOT promote authMethod
    const afterHook = auth.options.hooks?.after
    expect(afterHook).toBeDefined()
    const authCtx = await auth.$context
    const redirectErr = new APIError('FOUND', undefined, new Headers({ location: '/app' }))
    expect(redirectErr.statusCode).toBe(302)

    await afterHook?.({
      path: '/sso/saml2/sp/acs/okta',
      params: { providerId: 'okta' },
      context: {
        returned: redirectErr,
        session: { session: passwordSession },
        newSession: null,
        internalAdapter: authCtx.internalAdapter,
      },
    } as unknown as Parameters<NonNullable<typeof afterHook>>[0])
    expect(passwordSession?.authMethod).toBe('email')
    expect(passwordSession?.ssoProvider).toBeUndefined()

    // (a) Real 302 redirect SSO callback with ctx.context.newSession MUST promote authMethod='sso' & ssoProvider
    await afterHook?.({
      path: '/sso/saml2/sp/acs/okta-enterprise',
      params: { providerId: 'okta-enterprise' },
      context: {
        returned: redirectErr,
        session: null,
        newSession: { session: passwordSession },
        internalAdapter: authCtx.internalAdapter,
      },
    } as unknown as Parameters<NonNullable<typeof afterHook>>[0])
    expect(passwordSession?.authMethod).toBe('sso')
    expect(passwordSession?.ssoProvider).toBe('okta-enterprise')

    const promotedTokenRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/token`, {
        method: 'GET',
        headers: { Origin: TEST_BASE_URL, Cookie: passwordCookie },
      }),
    )
    expect(promotedTokenRes.status).toBe(200)
    const promotedToken = ((await promotedTokenRes.json()) as { token?: string }).token ?? ''
    const promotedPayload = JSON.parse(
      Buffer.from(promotedToken.split('.')[1] ?? '', 'base64url').toString('utf8'),
    ) as Record<string, unknown>
    expect(promotedPayload.auth_method).toBe('sso')
    expect(promotedPayload.sso_provider).toBe('okta-enterprise')
  })

  it('omits URL fragments from RFC 8628 device verification_uri (P0-2) and strips spoofed IP headers while preserving CF-Connecting-IP (P1-3)', async () => {
    const auth = createTestAuth()
    const deviceRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/device/code`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
        },
        body: JSON.stringify({ client_id: 'dante-macos' }),
      }),
    )
    expect(deviceRes.status).toBe(200)
    const deviceBody = (await deviceRes.json()) as {
      verification_uri?: string
      verification_uri_complete?: string
    }
    expect(deviceBody.verification_uri).toBe(`${TEST_BASE_URL}/app/security`)
    expect(deviceBody.verification_uri).not.toContain('#')

    // P1-3: proxyBetterAuthRequest strips spoofed X-Forwarded-For/X-Real-IP/Forwarded and forwards CF-Connecting-IP
    let forwardedHeaders = new Headers()
    const proxyRes = await proxyBetterAuthRequest(
      new Request('https://creators.usedante.app/api/auth/ok', {
        method: 'GET',
        headers: {
          'CF-Connecting-IP': '203.0.113.42',
          'X-Forwarded-For': '198.51.100.99',
          'X-Real-IP': '198.51.100.88',
          Forwarded: 'for=198.51.100.77',
        },
      }),
      {
        origin: 'https://auth.usedante.app',
        fetchImpl: async (_input, init) => {
          forwardedHeaders = new Headers(init?.headers)
          return new Response(JSON.stringify({ ok: true }), { status: 200 })
        },
      },
    )
    expect(proxyRes.status).toBe(200)
    expect(forwardedHeaders.get('cf-connecting-ip')).toBe('203.0.113.42')
    expect(forwardedHeaders.has('x-forwarded-for')).toBe(false)
    expect(forwardedHeaders.has('x-real-ip')).toBe(false)
    expect(forwardedHeaders.has('forwarded')).toBe(false)
  })

  it('enforces CSRF, banned-user, concurrent-creation, and >5 consecutive rotation revocation on handleScimGenerateToken (P1-4)', async () => {
    const memoryDb: Record<string, unknown[]> = {}
    const auth = createTestAuth({ memoryDb })

    const signUpRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/sign-up/email`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL },
        body: JSON.stringify({
          name: 'SCIM Hardened Owner',
          email: 'scim-hardened@usedante.app',
          password: 'SuperSecureStudioPassword!2026',
        }),
      }),
    )
    expect(signUpRes.status).toBe(200)
    const ownerBody = (await signUpRes.json()) as { user?: { id?: string } }
    const ownerId = ownerBody.user?.id ?? ''
    const ownerCookie = extractCookieHeader(signUpRes)

    const createOrgRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/organization/create`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          Cookie: ownerCookie,
        },
        body: JSON.stringify({ name: 'SCIM Hardened Org', slug: 'scim-hardened-org' }),
      }),
    )
    expect(createOrgRes.status).toBe(200)
    const orgId = ((await createOrgRes.json()) as { id?: string }).id ?? ''
    expect(orgId).toBeTruthy()

    // 1. Cross-site Sec-Fetch-Site rejected with 403
    const crossSiteRes = await handleScimGenerateToken(
      new Request(`${TEST_BASE_URL}/api/auth/scim/generate-token`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          'Sec-Fetch-Site': 'cross-site',
          Cookie: ownerCookie,
        },
        body: JSON.stringify({ organizationId: orgId }),
      }),
      auth,
    )
    expect(crossSiteRes.status).toBe(403)

    // 2. Untrusted Origin rejected with 403
    const badOriginRes = await handleScimGenerateToken(
      new Request(`${TEST_BASE_URL}/api/auth/scim/generate-token`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: 'https://evil.example',
          Cookie: ownerCookie,
        },
        body: JSON.stringify({ organizationId: orgId }),
      }),
      auth,
    )
    expect(badOriginRes.status).toBe(403)

    // 3. Missing JSON Content-Type rejected with 415
    const badContentTypeRes = await handleScimGenerateToken(
      new Request(`${TEST_BASE_URL}/api/auth/scim/generate-token`, {
        method: 'POST',
        headers: {
          'Content-Type': 'text/plain',
          Origin: TEST_BASE_URL,
          Cookie: ownerCookie,
        },
        body: JSON.stringify({ organizationId: orgId }),
      }),
      auth,
    )
    expect(badContentTypeRes.status).toBe(415)

    // 4. Banned user rejected with 403 USER_BANNED
    const usersTable = (memoryDb.user ?? []) as Array<Record<string, unknown>>
    const ownerRow = usersTable.find((u) => u.id === ownerId)
    expect(ownerRow).toBeDefined()
    if (ownerRow) ownerRow.banned = true
    const bannedRes = await handleScimGenerateToken(
      new Request(`${TEST_BASE_URL}/api/auth/scim/generate-token`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          Cookie: ownerCookie,
        },
        body: JSON.stringify({ organizationId: orgId }),
      }),
      auth,
    )
    expect(bannedRes.status).toBe(403)
    expect(((await bannedRes.json()) as ScimGenerateTokenResponse).error).toBe('USER_BANNED')
    if (ownerRow) ownerRow.banned = false

    // 5. Concurrent first-time creation + >5 consecutive rotations succeed and immediately revoke prior tokens
    const [race1, race2] = await Promise.all([
      handleScimGenerateToken(
        new Request(`${TEST_BASE_URL}/api/auth/scim/generate-token`, {
          method: 'POST',
          headers: {
            'Content-Type': 'application/json',
            Origin: TEST_BASE_URL,
            Cookie: ownerCookie,
          },
          body: JSON.stringify({ organizationId: orgId }),
        }),
        auth,
      ),
      handleScimGenerateToken(
        new Request(`${TEST_BASE_URL}/api/auth/scim/generate-token`, {
          method: 'POST',
          headers: {
            'Content-Type': 'application/json',
            Origin: TEST_BASE_URL,
            Cookie: ownerCookie,
          },
          body: JSON.stringify({ organizationId: orgId }),
        }),
        auth,
      ),
    ])
    expect(race1.status).toBe(200)
    expect(race2.status).toBe(200)
    const p1 = (await race1.json()) as ScimGenerateTokenResponse
    const p2 = (await race2.json()) as ScimGenerateTokenResponse
    expect(p1.connectionId).toBeTruthy()
    expect(p2.connectionId).toBe(p1.connectionId)

    const seenTokens = new Set<string>([p1.scimToken ?? '', p2.scimToken ?? ''])
    for (let i = 0; i < 6; i += 1) {
      const rotRes = await handleScimGenerateToken(
        new Request(`${TEST_BASE_URL}/api/auth/scim/generate-token`, {
          method: 'POST',
          headers: {
            'Content-Type': 'application/json',
            Origin: TEST_BASE_URL,
            Cookie: ownerCookie,
          },
          body: JSON.stringify({ organizationId: orgId }),
        }),
        auth,
      )
      expect(rotRes.status).toBe(200)
      const payload = (await rotRes.json()) as ScimGenerateTokenResponse
      expect(payload.scimToken).toBeTruthy()
      expect(payload.connectionId).toBe(p1.connectionId)
      seenTokens.add(payload.scimToken ?? '')
    }
    expect(seenTokens.size).toBe(8)

    // Verify ONLY 1 active credential remains and all 7 older credentials were revoked
    const connState = await auth.api.getSCIMManagedConnection({
      body: {
        connectionId: p1.connectionId ?? '',
        provisioningDomainId: orgId,
      },
    })
    const activeCreds = connState.credentials.filter((c) => c.status === 'active')
    const revokedCreds = connState.credentials.filter((c) => c.status === 'revoked')
    expect(activeCreds).toHaveLength(1)
    expect(revokedCreds).toHaveLength(7)
  })

  it('embeds authoritative org membership role in JWT (owner vs editor, fail-closed on missing membership, personal solo creator) (P1-6)', async () => {
    const memoryDb: Record<string, unknown[]> = {}
    const auth = createTestAuth({ memoryDb })

    const signUp = async (name: string, email: string) => {
      const res = await auth.handler(
        new Request(`${TEST_BASE_URL}/api/auth/sign-up/email`, {
          method: 'POST',
          headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL },
          body: JSON.stringify({
            name,
            email,
            password: 'SuperSecureStudioPassword!2026',
          }),
        }),
      )
      expect(res.status).toBe(200)
      const body = (await res.json()) as { user?: { id?: string } }
      return { userId: body.user?.id ?? '', cookie: extractCookieHeader(res) }
    }

    const decodeJwt = async (cookie: string): Promise<Record<string, unknown>> => {
      const res = await auth.handler(
        new Request(`${TEST_BASE_URL}/api/auth/token`, {
          method: 'GET',
          headers: { Origin: TEST_BASE_URL, Cookie: cookie },
        }),
      )
      expect(res.status).toBe(200)
      const token = ((await res.json()) as { token?: string }).token ?? ''
      return JSON.parse(
        Buffer.from(token.split('.')[1] ?? '', 'base64url').toString('utf8'),
      ) as Record<string, unknown>
    }

    const owner = await signUp('Role Owner', 'role-owner@usedante.app')
    const editor = await signUp('Role Editor', 'role-editor@usedante.app')

    // Personal solo workspace (no activeOrganizationId) -> 'creator'
    const soloPayload = await decodeJwt(owner.cookie)
    expect(soloPayload.org_id).toBeNull()
    expect(soloPayload.role).toBe('creator')

    // Create org as owner -> owner JWT receives role: 'owner'
    const createOrgRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/organization/create`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          Cookie: owner.cookie,
        },
        body: JSON.stringify({ name: 'RBAC JWT Org', slug: 'rbac-jwt-org' }),
      }),
    )
    expect(createOrgRes.status).toBe(200)
    const orgId = ((await createOrgRes.json()) as { id?: string }).id ?? ''

    const ownerOrgPayload = await decodeJwt(owner.cookie)
    expect(ownerOrgPayload.org_id).toBe(orgId)
    expect(ownerOrgPayload.role).toBe('owner')

    // Add editor to org, activate org on editor session -> editor JWT receives role: 'editor' (NOT 'creator')
    await auth.api.addMember({
      body: { organizationId: orgId, userId: editor.userId, role: 'editor' },
    })
    const setActiveRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/organization/set-active`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          Cookie: editor.cookie,
        },
        body: JSON.stringify({ organizationId: orgId }),
      }),
    )
    expect(setActiveRes.status).toBe(200)

    const editorOrgPayload = await decodeJwt(editor.cookie)
    expect(editorOrgPayload.org_id).toBe(orgId)
    expect(editorOrgPayload.role).toBe('editor')

    // Stale/unknown activeOrganizationId with no membership row -> clears org_id/team_id to null (P1-3)
    const sessionsTable = (memoryDb.session ?? []) as Array<Record<string, unknown>>
    const editorSession = sessionsTable.find((s) => s.userId === editor.userId)
    expect(editorSession).toBeDefined()
    if (editorSession) {
      editorSession.activeOrganizationId = 'org-nonexistent-membership'
      editorSession.activeTeamId = 'team-nonexistent'
    }
    const failClosedPayload = await decodeJwt(editor.cookie)
    expect(failClosedPayload.org_id).toBeNull()
    expect(failClosedPayload.team_id).toBeNull()
    expect(failClosedPayload.workspace_id).toBe(`personal:${editor.userId}`)
    expect(failClosedPayload.role).toBe('creator')
  })

  it('emits organization.created strictly before member.added and validates Resend action URLs & unconsumed response cancellation (P2-12, #14)', async () => {
    const emitted: BetterAuthLifecycleEvent[] = []
    const auth = createTestAuth({
      lifecycleEventEmitter: async (event) => {
        // Introduce jittered async delay to verify per-org serialization holds strict ordering
        await new Promise((resolve) => setTimeout(resolve, event.type === 'organization.created' ? 15 : 2))
        emitted.push(event)
      },
    })

    const signUpRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/sign-up/email`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL },
        body: JSON.stringify({
          name: 'Order Owner',
          email: 'order-owner@usedante.app',
          password: 'SuperSecureStudioPassword!2026',
        }),
      }),
    )
    const ownerCookie = extractCookieHeader(signUpRes)

    const createOrgRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/organization/create`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          Cookie: ownerCookie,
        },
        body: JSON.stringify({ name: 'Ordered Org', slug: 'ordered-org' }),
      }),
    )
    expect(createOrgRes.status).toBe(200)
    const orgId = ((await createOrgRes.json()) as { id?: string }).id ?? ''

    const orgEvents = emitted.filter((e) => e.org_id === orgId)
    const createdIdx = orgEvents.findIndex((e) => e.type === 'organization.created')
    const memberIdx = orgEvents.findIndex((e) => e.type === 'member.added')
    expect(createdIdx).toBeGreaterThanOrEqual(0)
    expect(memberIdx).toBeGreaterThan(createdIdx)

    // P2-12: Resend transport rejects javascript:/non-loopback http: URLs and cancels unconsumed response bodies
    const cancelSpy = vi.fn(async () => {})
    const transport = createResendEmailTransport({
      apiKey: 're_body_cancel_test_key',
      fetchImpl: vi.fn(async () => {
        const res = new Response('{"id":"ok"}', { status: 200 })
        Object.defineProperty(res, 'body', {
          value: { cancel: cancelSpy },
        })
        return res
      }) as unknown as typeof fetch,
    })

    await expect(
      transport.sendMagicLink({
        email: 'user@usedante.app',
        url: 'javascript:alert(1)',
        token: 'tok',
      }),
    ).rejects.toThrow(/https:/)
    await expect(
      transport.sendPasswordReset({
        email: 'user@usedante.app',
        url: 'http://evil.example/reset?token=abc',
        token: 'abc',
        userId: 'usr_1',
      }),
    ).rejects.toThrow(/https:/)

    await transport.sendMagicLink({
      email: 'user@usedante.app',
      url: 'http://localhost:4173/api/auth/magic-link/verify?token=local',
      token: 'local',
    })
    expect(cancelSpy).toHaveBeenCalledTimes(1)

    // P2-12: proxyGoApiRequest cancels unconsumed tokenRes.body when /api/auth/token returns non-2xx
    const tokenCancelSpy = vi.fn(async () => {})
    const proxyRes = await proxyGoApiRequest(
      new Request('https://creators.usedante.app/api/v1/scripts', {
        method: 'GET',
        headers: { Cookie: 'better-auth.session_token=expired-session' },
      }),
      {
        origin: 'https://api.usedante.app',
        env: { DANTE_AUTH_ORIGIN: 'https://auth.usedante.app' },
        fetchImpl: vi.fn(async (input: RequestInfo | URL) => {
          if (String(input).includes('/api/auth/token')) {
            const errRes = new Response('unauthorized', { status: 401 })
            Object.defineProperty(errRes, 'body', { value: { cancel: tokenCancelSpy } })
            return errRes
          }
          return new Response(JSON.stringify({ scripts: [] }), { status: 200 })
        }) as unknown as typeof fetch,
      },
    )
    expect(proxyRes.status).toBe(200)
    expect(tokenCancelSpy).toHaveBeenCalledTimes(1)
  })

  it('probes database readiness on /readyz and returns 503 when unreachable (P1-5 & P2-13)', async () => {
    let shouldFail = false
    const mockDbAdapter = Object.assign(createTestAuth().options.database, {
      query: async () => {
        if (shouldFail) {
          throw new Error('connection refused')
        }
        return { rows: [{ '?column?': 1 }] }
      },
    })

    const server = startDanteAuthServer(0, {
      baseURL: TEST_BASE_URL,
      secret: TEST_AUTH_SECRET,
      scimCredentialHashSecret: TEST_SCIM_SECRET,
      database: mockDbAdapter,
      enableBreachCheck: false,
      enableRateLimit: false,
    })

    try {
      await new Promise<void>((resolve) => {
        if (server.listening) resolve()
        else server.once('listening', () => resolve())
      })
      const addr = server.address()
      expect(addr && typeof addr === 'object').toBe(true)
      const port = addr && typeof addr === 'object' ? addr.port : 0

      const okReady = await fetch(`http://127.0.0.1:${port}/readyz`)
      expect(okReady.status).toBe(200)
      await okReady.body?.cancel()

      shouldFail = true
      const failReady = await fetch(`http://127.0.0.1:${port}/readyz`)
      expect(failReady.status).toBe(503)
      const failBody = (await failReady.json()) as { status?: string; error?: string }
      expect(failBody.status).toBe('UNAVAILABLE')
      expect(failBody.error).toBe('DATABASE_UNREACHABLE')
    } finally {
      await new Promise<void>((resolve) => server.close(() => resolve()))
    }
  })

  it('delegates all 5 legacy /api/v1/* routes to Go API when DANTE_GO_API_ORIGIN is configured and falls back cleanly when unset', async () => {
    const prevOrigin = process.env.DANTE_GO_API_ORIGIN
    delete process.env.DANTE_GO_API_ORIGIN

    try {
      // 1. resolveGoApiOrigin reads env, Cloudflare context, and process.env, returning null when unset
      expect(resolveGoApiOrigin()).toBeNull()
      expect(resolveGoApiOrigin({ env: { DANTE_GO_API_ORIGIN: 'https://api.usedante.app' } })).toBe(
        'https://api.usedante.app',
      )
      expect(
        resolveGoApiOrigin({
          context: { cloudflare: { env: { DANTE_GO_API_ORIGIN: 'https://api.usedante.app' } } },
        }),
      ).toBe('https://api.usedante.app')

      // 2. When DANTE_GO_API_ORIGIN is unset, all 5 legacy routes fall back cleanly without hitting Go API
      type RouteHandler = (args: {
        request: Request
        params?: Record<string, string>
        context?: unknown
      }) => Promise<Response>
      const reviewsHandlers = (
        ReviewsTokenRoute.options as unknown as {
          server: { handlers: Record<'GET' | 'POST' | 'DELETE', RouteHandler> }
        }
      ).server.handlers
      const directorHandlers = (
        DirectorRoomRoute.options as unknown as {
          server: { handlers: Record<'GET' | 'POST' | 'DELETE', RouteHandler> }
        }
      ).server.handlers
      const aiStatusHandlers = (
        AiStatusRoute.options as unknown as { server: { handlers: { GET: RouteHandler } } }
      ).server.handlers
      const aiGenerateHandlers = (
        AiGenerateRoute.options as unknown as { server: { handlers: { POST: RouteHandler } } }
      ).server.handlers
      const aiImageHandlers = (
        AiImageRoute.options as unknown as { server: { handlers: { POST: RouteHandler } } }
      ).server.handlers

      const fallbackReviewRes = await reviewsHandlers.GET({
        request: new Request('https://creators.usedante.app/api/v1/reviews/short'),
        params: { token: 'short' },
      })
      expect(fallbackReviewRes.status).toBe(400)

      const fallbackAiStatusRes = await aiStatusHandlers.GET({
        request: new Request('https://creators.usedante.app/api/v1/ai/status'),
      })
      expect(fallbackAiStatusRes.status).toBe(503)

      const fallbackDirectorRes = await directorHandlers.GET({
        request: new Request('https://creators.usedante.app/api/v1/director/room_unknown_99'),
        params: { roomId: 'room_unknown_99' },
      })
      expect(fallbackDirectorRes.status).toBe(404)

      // 3. When DANTE_GO_API_ORIGIN is configured, all 5 routes proxy cleanly to Go API
      const capturedCalls: Array<{
        url: string
        method: string
        headers: Headers
        body: string
      }> = []
      const fetchSpy = vi.spyOn(globalThis, 'fetch').mockImplementation(
        (async (input: RequestInfo | URL, init?: RequestInit) => {
          const bodyBytes =
            init?.body instanceof Uint8Array
              ? new TextDecoder().decode(init.body)
              : typeof init?.body === 'string'
                ? init.body
                : ''
          capturedCalls.push({
            url: String(input),
            method: init?.method ?? 'GET',
            headers: new Headers(init?.headers),
            body: bodyBytes,
          })
          return new Response(JSON.stringify({ ok: true, proxied: true }), {
            status: 200,
            headers: { 'Content-Type': 'application/json' },
          })
        }) as typeof fetch,
      )

      try {
        const cfContext = {
          cloudflare: { env: { DANTE_GO_API_ORIGIN: DEFAULT_GO_API_ORIGIN } },
        }

        // 3a. Reviews GET, public POST (no session cookie, with first-party Origin AND without Origin), DELETE
        const revToken = 'tok_abcdefghijklmnopqrstuvwxyz1234'
        const revGetRes = await reviewsHandlers.GET({
          request: new Request(`https://creators.usedante.app/api/v1/reviews/${revToken}`),
          params: { token: revToken },
          context: cfContext,
        })
        expect(revGetRes.status).toBe(200)
        expect(capturedCalls.at(-1)?.url).toBe(`${DEFAULT_GO_API_ORIGIN}/v1/reviews/${revToken}`)

        // Public POST from first-party browser (no session cookie) MUST NOT be blocked by cookie-CSRF
        const revPostFirstPartyRes = await reviewsHandlers.POST({
          request: new Request(`https://creators.usedante.app/api/v1/reviews/${revToken}`, {
            method: 'POST',
            headers: {
              'Content-Type': 'application/json',
              Origin: 'https://creators.usedante.app',
              'Sec-Fetch-Site': 'same-origin',
            },
            body: JSON.stringify({
              action: 'approve_lock',
              author_name: 'Client Approver',
              expected_revision_hash: 'a'.repeat(64),
            }),
          }),
          params: { token: revToken },
          context: cfContext,
        })
        expect(revPostFirstPartyRes.status).toBe(200)
        expect(capturedCalls.at(-1)?.url).toBe(`${DEFAULT_GO_API_ORIGIN}/v1/reviews/${revToken}`)
        expect(capturedCalls.at(-1)?.method).toBe('POST')

        // Public POST with capability token & no session cookie (no Origin header) MUST also pass
        const revPostApiRes = await reviewsHandlers.POST({
          request: new Request(`https://creators.usedante.app/api/v1/reviews/${revToken}`, {
            method: 'POST',
            headers: { 'Content-Type': 'application/json' },
            body: JSON.stringify({
              action: 'comment',
              author_name: 'Client Reviewer',
              author_role: 'client',
              body: 'Approved!',
            }),
          }),
          params: { token: revToken },
          context: cfContext,
        })
        expect(revPostApiRes.status).toBe(200)

        // Cross-site POST MUST still be blocked with 403 CSRF_REJECTED
        const revPostEvilRes = await reviewsHandlers.POST({
          request: new Request(`https://creators.usedante.app/api/v1/reviews/${revToken}`, {
            method: 'POST',
            headers: {
              'Content-Type': 'application/json',
              Origin: 'https://evil.example',
            },
            body: JSON.stringify({ action: 'approve_lock' }),
          }),
          params: { token: revToken },
          context: cfContext,
        })
        expect(revPostEvilRes.status).toBe(403)

        // DELETE review forwards to Go DELETE /v1/reviews/:token
        const revDeleteRes = await reviewsHandlers.DELETE({
          request: new Request(`https://creators.usedante.app/api/v1/reviews/${revToken}`, {
            method: 'DELETE',
            headers: {
              Origin: 'https://creators.usedante.app',
              Authorization: 'Bearer creator-jwt-token',
            },
          }),
          params: { token: revToken },
          context: cfContext,
        })
        expect(revDeleteRes.status).toBe(200)
        expect(capturedCalls.at(-1)?.url).toBe(`${DEFAULT_GO_API_ORIGIN}/v1/reviews/${revToken}`)
        expect(capturedCalls.at(-1)?.method).toBe('DELETE')

        // 3b. AI status, generate, and image forward to Go /v1/ai/*
        const aiStatusRes = await aiStatusHandlers.GET({
          request: new Request('https://creators.usedante.app/api/v1/ai/status', {
            headers: { Authorization: 'Bearer creator-jwt-token' },
          }),
          context: cfContext,
        })
        expect(aiStatusRes.status).toBe(200)
        expect(capturedCalls.at(-1)?.url).toBe(`${DEFAULT_GO_API_ORIGIN}/v1/ai/status`)

        const aiGenRes = await aiGenerateHandlers.POST({
          request: new Request('https://creators.usedante.app/api/v1/ai/generate', {
            method: 'POST',
            headers: {
              'Content-Type': 'application/json',
              Origin: 'https://creators.usedante.app',
              Authorization: 'Bearer creator-jwt-token',
            },
            body: JSON.stringify({ model: 'gemini-4-hydrogen', request: { contents: [] } }),
          }),
          context: cfContext,
        })
        expect(aiGenRes.status).toBe(200)
        expect(capturedCalls.at(-1)?.url).toBe(`${DEFAULT_GO_API_ORIGIN}/v1/ai/generate`)

        const aiImgRes = await aiImageHandlers.POST({
          request: new Request('https://creators.usedante.app/api/v1/ai/image', {
            method: 'POST',
            headers: {
              'Content-Type': 'application/json',
              Origin: 'https://creators.usedante.app',
              Authorization: 'Bearer creator-jwt-token',
            },
            body: JSON.stringify({ model: 'gemini-nano-banana-2.1', request: { contents: [] } }),
          }),
          context: cfContext,
        })
        expect(aiImgRes.status).toBe(200)
        expect(capturedCalls.at(-1)?.url).toBe(`${DEFAULT_GO_API_ORIGIN}/v1/ai/image`)

        // 3c. Director POST /api/v1/director/rooms proxies straight to Go POST /v1/director/rooms
        const createRoomRes = await directorHandlers.POST({
          request: new Request('https://creators.usedante.app/api/v1/director/rooms', {
            method: 'POST',
            headers: {
              'Content-Type': 'application/json',
              Origin: 'https://creators.usedante.app',
              Authorization: 'Bearer host-user-jwt',
            },
            body: JSON.stringify({ scriptId: 's1', scriptTitle: 'Demo', initialText: 'Hello' }),
          }),
          params: { roomId: 'rooms' },
          context: cfContext,
        })
        expect(createRoomRes.status).toBe(200)
        expect(capturedCalls.at(-1)?.url).toBe(`${DEFAULT_GO_API_ORIGIN}/v1/director/rooms`)
        expect(capturedCalls.at(-1)?.headers.get('authorization')).toBe('Bearer host-user-jwt')

        // 3d. Director roomId endpoints translate cleanly and preserve room Bearer token without Better Auth JWT overwrite
        const stateRes = await proxyDirectorRoomRequest(
          new Request('https://creators.usedante.app/api/v1/director/room_live_42', {
            method: 'GET',
            headers: {
              Authorization: 'Bearer room-producer-token',
              Cookie: 'better-auth.session_token=should-not-overwrite',
            },
          }),
          'room_live_42',
          {
            origin: DEFAULT_GO_API_ORIGIN,
            fetchImpl: globalThis.fetch,
          },
        )
        expect(stateRes.status).toBe(200)
        expect(capturedCalls.at(-1)?.url).toBe(
          `${DEFAULT_GO_API_ORIGIN}/v1/director/rooms/room_live_42/state`,
        )
        expect(capturedCalls.at(-1)?.headers.get('authorization')).toBe(
          'Bearer room-producer-token',
        )

        const pairRes = await directorHandlers.POST({
          request: new Request('https://creators.usedante.app/api/v1/director/room_live_42', {
            method: 'POST',
            headers: {
              'Content-Type': 'application/json',
              Origin: 'https://creators.usedante.app',
            },
            body: JSON.stringify({ action: 'pair', pin: '654321', label: 'Stage Producer' }),
          }),
          params: { roomId: 'room_live_42' },
          context: cfContext,
        })
        expect(pairRes.status).toBe(200)
        expect(capturedCalls.at(-1)?.url).toBe(
          `${DEFAULT_GO_API_ORIGIN}/v1/director/rooms/room_live_42/pair`,
        )
        expect(JSON.parse(capturedCalls.at(-1)?.body ?? '{}')).toEqual({
          pin: '654321',
          label: 'Stage Producer',
        })

        const cmdRes = await directorHandlers.POST({
          request: new Request('https://creators.usedante.app/api/v1/director/room_live_42', {
            method: 'POST',
            headers: {
              'Content-Type': 'application/json',
              Origin: 'https://creators.usedante.app',
              Authorization: 'Bearer room-producer-token',
              Cookie: 'better-auth.session_token=should-not-overwrite',
            },
            body: JSON.stringify({
              type: 'stageTextUpdate',
              text: 'Revised hook.',
              label: 'Stage Producer',
              requestID: 'req-abc',
            }),
          }),
          params: { roomId: 'room_live_42' },
          context: cfContext,
        })
        expect(cmdRes.status).toBe(200)
        expect(capturedCalls.at(-1)?.url).toBe(
          `${DEFAULT_GO_API_ORIGIN}/v1/director/rooms/room_live_42/command`,
        )
        expect(capturedCalls.at(-1)?.headers.get('authorization')).toBe(
          'Bearer room-producer-token',
        )
        expect(JSON.parse(capturedCalls.at(-1)?.body ?? '{}')).toEqual({
          type: 'stageTextUpdate',
          text: 'Revised hook.',
          label: 'Stage Producer',
          authorLabel: 'Stage Producer',
          requestId: 'req-abc',
        })

        const delSessionRes = await directorHandlers.DELETE({
          request: new Request('https://creators.usedante.app/api/v1/director/room_live_42', {
            method: 'DELETE',
            headers: {
              Origin: 'https://creators.usedante.app',
              Authorization: 'Bearer room-producer-token',
            },
          }),
          params: { roomId: 'room_live_42' },
          context: cfContext,
        })
        expect(delSessionRes.status).toBe(200)
        expect(capturedCalls.at(-1)?.url).toBe(
          `${DEFAULT_GO_API_ORIGIN}/v1/director/rooms/room_live_42/session`,
        )
        expect(capturedCalls.at(-1)?.method).toBe('DELETE')
        expect(capturedCalls.at(-1)?.headers.get('authorization')).toBe(
          'Bearer room-producer-token',
        )
      } finally {
        fetchSpy.mockRestore()
      }
    } finally {
      if (prevOrigin === undefined) {
        delete process.env.DANTE_GO_API_ORIGIN
      } else {
        process.env.DANTE_GO_API_ORIGIN = prevOrigin
      }
    }
  })

  it('keeps pg strictly isolated to authServerEntry.ts so Cloudflare Worker bundles stay free of Node Postgres drivers', () => {
    const srcRoot = join(__dirname, '..', 'src')
    const pgImportRe = /(?:from\s+['"]pg['"]|import\(\s*['"]pg['"]\s*\)|require\(\s*['"]pg['"]\s*\))/
    const offenders: string[] = []

    const walk = (dir: string) => {
      for (const entry of readdirSync(dir)) {
        const fullPath = join(dir, entry)
        if (statSync(fullPath).isDirectory()) {
          walk(fullPath)
        } else if (fullPath.endsWith('.ts') || fullPath.endsWith('.tsx')) {
          const relPath = relative(srcRoot, fullPath).replaceAll('\\', '/')
          if (relPath === 'server/authServerEntry.ts') continue
          const content = readFileSync(fullPath, 'utf8')
          if (pgImportRe.test(content)) {
            offenders.push(relPath)
          }
        }
      }
    }
    walk(srcRoot)
    expect(offenders).toEqual([])
  })

  it('strips spoofed forwarding headers and forwards validated CF-Connecting-IP on Go API and /api/auth/token subrequests (P1-1 & P1-2)', async () => {
    const auth = createTestAuth()
    const customRules = auth.options.rateLimit?.customRules ?? {}
    expect(customRules['/token']).toEqual({ window: 60, max: 600 })

    const captured: Array<{ url: string; headers: Headers }> = []
    const mockFetch: typeof fetch = async (input, init) => {
      const url = typeof input === 'string' ? input : input instanceof URL ? input.toString() : input.url
      const headers = new Headers(init?.headers)
      captured.push({ url, headers })
      if (url.endsWith('/api/auth/token')) {
        return new Response(JSON.stringify({ token: 'minted-jwt-for-client-ip' }), {
          status: 200,
          headers: { 'Content-Type': 'application/json' },
        })
      }
      return new Response(JSON.stringify({ ok: true }), {
        status: 200,
        headers: { 'Content-Type': 'application/json' },
      })
    }

    const req = new Request('https://creators.usedante.app/api/v1/sync', {
      method: 'GET',
      headers: {
        Cookie: 'better-auth.session_token=edge-session-token-123',
        'CF-Connecting-IP': '198.51.100.42',
        'X-Forwarded-For': '127.0.0.1, 10.0.0.1',
        'X-Real-IP': '10.0.0.2',
        Forwarded: 'for=10.0.0.3',
        'X-Request-ID': 'req-ip-forward-check-1',
      },
    })

    const res = await proxyGoApiRequest(req, {
      origin: 'https://api.usedante.app',
      env: { DANTE_AUTH_ORIGIN: 'https://auth.usedante.app' },
      fetchImpl: mockFetch,
    })
    expect(res.status).toBe(200)
    expect(captured).toHaveLength(2)

    // 1. Token exchange subrequest carries validated CF-Connecting-IP and X-Request-ID
    const tokenCall = captured[0]
    expect(tokenCall?.url).toBe('https://auth.usedante.app/api/auth/token')
    expect(tokenCall?.headers.get('cf-connecting-ip')).toBe('198.51.100.42')
    expect(tokenCall?.headers.get('x-request-id')).toBe('req-ip-forward-check-1')
    expect(tokenCall?.headers.get('x-forwarded-for')).toBeNull()

    // 2. Upstream Go API request strips untrusted IP headers and re-attaches validated CF-Connecting-IP + JWT
    const goCall = captured[1]
    expect(goCall?.url).toBe('https://api.usedante.app/v1/sync')
    expect(goCall?.headers.get('cf-connecting-ip')).toBe('198.51.100.42')
    expect(goCall?.headers.get('x-forwarded-for')).toBeNull()
    expect(goCall?.headers.get('x-real-ip')).toBeNull()
    expect(goCall?.headers.get('forwarded')).toBeNull()
    expect(goCall?.headers.get('cookie')).toBeNull()
    expect(goCall?.headers.get('authorization')).toBe('Bearer minted-jwt-for-client-ip')
    expect(goCall?.headers.get('x-request-id')).toBe('req-ip-forward-check-1')
  })

  it('enforces CSRF, RBAC, and scope allowlist on POST /api/auth/api-key/create-org-scoped and returns authoritative orgId + scopes on internal verify (P0-2 & P1-6)', async () => {
    const memoryDb: Record<string, unknown[]> = {}
    const auth = createTestAuth({ memoryDb })
    const serviceSecret = 'internal-org-apikey-verify-secret-minimum-32-chars'

    const signUp = async (name: string, email: string) => {
      const res = await auth.handler(
        new Request(`${TEST_BASE_URL}/api/auth/sign-up/email`, {
          method: 'POST',
          headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL },
          body: JSON.stringify({ name, email, password: 'SuperSecureStudioPassword!2026' }),
        }),
      )
      expect(res.status).toBe(200)
      const body = (await res.json()) as { user?: { id?: string } }
      return { id: body.user?.id ?? '', cookie: extractCookieHeader(res) }
    }

    const owner = await signUp('Org Owner', 'owner-keys@usedante.app')
    const creator = await signUp('Org Creator', 'creator-keys@usedante.app')
    const editor = await signUp('Org Editor', 'editor-keys@usedante.app')

    const orgRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/organization/create`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          Cookie: owner.cookie,
        },
        body: JSON.stringify({ name: 'API Key Studio', slug: 'api-key-studio' }),
      }),
    )
    expect(orgRes.status).toBe(200)
    const orgId = ((await orgRes.json()) as { id?: string }).id ?? ''
    expect(orgId).toBeTruthy()

    // Seed creator and editor memberships in the organization
    const authCtx = await auth.$context
    await authCtx.adapter.create({
      model: 'member',
      data: {
        organizationId: orgId,
        userId: creator.id,
        role: 'creator',
        createdAt: new Date(),
      },
    })
    await authCtx.adapter.create({
      model: 'member',
      data: {
        organizationId: orgId,
        userId: editor.id,
        role: 'editor',
        createdAt: new Date(),
      },
    })

    // 1. CSRF checks: cross-site Sec-Fetch-Site and untrusted/missing Origin rejected with 403
    const crossSiteRes = await handleCreateOrgScopedApiKey(
      new Request(`${TEST_BASE_URL}${API_KEY_CREATE_ORG_SCOPED_PATH}`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          'Sec-Fetch-Site': 'cross-site',
          Cookie: owner.cookie,
        },
        body: JSON.stringify({ name: 'Cross Site Key', organizationId: orgId, scopes: ['scripts:read'] }),
      }),
      auth,
    )
    expect(crossSiteRes.status).toBe(403)

    const evilOriginRes = await handleCreateOrgScopedApiKey(
      new Request(`${TEST_BASE_URL}${API_KEY_CREATE_ORG_SCOPED_PATH}`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: 'https://evil.example',
          Cookie: owner.cookie,
        },
        body: JSON.stringify({ name: 'Evil Origin Key', organizationId: orgId, scopes: ['scripts:read'] }),
      }),
      auth,
    )
    expect(evilOriginRes.status).toBe(403)

    // 2. Non-JSON content-type rejected with 415
    const wrongContentTypeRes = await handleCreateOrgScopedApiKey(
      new Request(`${TEST_BASE_URL}${API_KEY_CREATE_ORG_SCOPED_PATH}`, {
        method: 'POST',
        headers: {
          'Content-Type': 'text/plain',
          Origin: TEST_BASE_URL,
          Cookie: owner.cookie,
        },
        body: JSON.stringify({ name: 'Text Key', organizationId: orgId, scopes: ['scripts:read'] }),
      }),
      auth,
    )
    expect(wrongContentTypeRes.status).toBe(415)

    // 3. RBAC: creator and editor MUST receive 403 FORBIDDEN
    for (const nonAdmin of [creator, editor]) {
      const forbiddenRes = await handleCreateOrgScopedApiKey(
        new Request(`${TEST_BASE_URL}${API_KEY_CREATE_ORG_SCOPED_PATH}`, {
          method: 'POST',
          headers: {
            'Content-Type': 'application/json',
            Origin: TEST_BASE_URL,
            Cookie: nonAdmin.cookie,
          },
          body: JSON.stringify({
            name: 'Unauthorized Key',
            organizationId: orgId,
            scopes: ['scripts:read'],
          }),
        }),
        auth,
      )
      expect(forbiddenRes.status).toBe(403)
    }

    // 4. Empty or unknown scopes MUST receive 400 INVALID_SCOPES
    for (const badScopes of [[], ['billing:refund'], ['scripts:read', 'admin:all']]) {
      const badScopeRes = await handleCreateOrgScopedApiKey(
        new Request(`${TEST_BASE_URL}${API_KEY_CREATE_ORG_SCOPED_PATH}`, {
          method: 'POST',
          headers: {
            'Content-Type': 'application/json',
            Origin: TEST_BASE_URL,
            Cookie: owner.cookie,
          },
          body: JSON.stringify({
            name: 'Bad Scope Key',
            organizationId: orgId,
            scopes: badScopes,
          }),
        }),
        auth,
      )
      expect(badScopeRes.status).toBe(400)
      const errBody = (await badScopeRes.json()) as OrgScopedApiKeyCreateResponse
      expect(errBody.error).toBe('INVALID_SCOPES')
    }

    // 5. Owner creates valid org-scoped API key -> authoritative verify returns orgId, role, scopes, permissions
    const createRes = await handleCreateOrgScopedApiKey(
      new Request(`${TEST_BASE_URL}${API_KEY_CREATE_ORG_SCOPED_PATH}`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          Cookie: owner.cookie,
        },
        body: JSON.stringify({
          name: 'OBS Studio Rig A',
          organizationId: orgId,
          scopes: ['scripts:read', 'director:control', 'handoff:export'],
        }),
      }),
      auth,
    )
    expect(createRes.status).toBe(200)
    const created = (await createRes.json()) as OrgScopedApiKeyCreateResponse
    expect(created.id).toBeTruthy()
    expect(created.key?.startsWith('dante_')).toBe(true)
    expect(created.organizationId).toBe(orgId)
    expect(created.role).toBe('creator')
    expect(created.scopes).toEqual(['scripts:read', 'director:control', 'handoff:export'])
    expect(created.permissions).toEqual({
      scripts: ['read'],
      director: ['control'],
      handoff: ['export'],
    })

    const verifyRes = await handleInternalApiKeyVerify(
      new Request('http://localhost/internal/api-key/verify', {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          [INTERNAL_SERVICE_SECRET_HEADER]: serviceSecret,
        },
        body: JSON.stringify({ key: created.key }),
      }),
      auth,
      serviceSecret,
    )
    expect(verifyRes.status).toBe(200)
    const verified = (await verifyRes.json()) as InternalApiKeyVerifyResponse
    expect(verified.valid).toBe(true)
    expect(verified.key?.orgId).toBe(orgId)
    expect(verified.key?.role).toBe('creator')
    expect(verified.key?.scopes).toEqual(['scripts:read', 'director:control', 'handoff:export'])
    expect(verified.key?.permissions).toEqual({
      scripts: ['read'],
      director: ['control'],
      handoff: ['export'],
    })
  })

  it('normalizes Go handoff inlineFiles (?file=) and r2Assets cleanly while preserving safety and director WS snapshot guards (P1-4 & P2)', () => {
    const token = 'handoff_tok_abc123'
    const normalized = normalizeHandoff(
      {
        id: 'pack_1',
        scriptTitle: 'Launch Episode',
        inlineFiles: [
          { filename: 'launch-episode.fcpxml', content: '<fcpxml />' },
          { filename: 'captions.srt', content: '1\n00:00:00,000 --> 00:00:01,000\nHi\n' },
          { filename: 'manifest.json', content: '{}' },
        ],
        r2Assets: [
          {
            filename: 'markers.edl',
            downloadUrl: 'https://assets.r2.cloudflarestorage.com/org/markers.edl?X-Amz-Signature=ok',
          },
          {
            filename: 'evil.vtt',
            downloadUrl: 'https://evil.example/steal.vtt',
          },
        ],
      },
      token,
    )

    expect(normalized).not.toBeNull()
    expect(normalized?.scriptTitle).toBe('Launch Episode')
    expect(normalized?.downloads.fcpxml).toBe(
      `/api/v1/handoff/${token}?file=launch-episode.fcpxml`,
    )
    expect(normalized?.downloads.srt).toBe(`/api/v1/handoff/${token}?file=captions.srt`)
    expect(normalized?.downloads.edl).toBe(
      'https://assets.r2.cloudflarestorage.com/org/markers.edl?X-Amz-Signature=ok',
    )
    // Untrusted non-R2 downloadUrl MUST be rejected and absent formats stay undefined
    expect(normalized?.downloads.vtt).toBeUndefined()
    expect(normalized?.downloads.csv).toBeUndefined()

    // Legacy downloads map continues working as fallback
    const legacyNormalized = normalizeHandoff(
      {
        scriptTitle: 'Legacy Pack',
        downloads: {
          csv: '/api/v1/handoff/legacy_tok?file=markers.csv',
        },
      },
      'legacy_tok',
    )
    expect(legacyNormalized?.downloads.csv).toBe('/api/v1/handoff/legacy_tok?file=markers.csv')
    expect(legacyNormalized?.downloads.fcpxml).toBeUndefined()

    // Director WS non-snapshot event frames MUST return null so live snapshot is never wiped
    expect(parseDirectorSnapshot({ type: 'pause', roomId: 'room_1' })).toBeNull()
    expect(parseDirectorSnapshot({ type: 'producer_cue', roomId: 'room_1', text: 'Slow down' })).toBeNull()
    expect(parseDirectorSnapshot({ type: 'error', roomId: 'room_1', message: 'rate limited' })).toBeNull()

    // Valid Go WS snapshot and REST state frames still parse cleanly
    const wsSnap = parseDirectorSnapshot({
      type: 'snapshot',
      state: {
        roomId: 'room_1',
        scriptTitle: 'Ep 1',
        scriptText: 'Hello studio',
        readCharCount: 6,
        isPlaying: true,
      },
    })
    expect(wsSnap?.roomId).toBe('room_1')
    expect(wsSnap?.lastBroadcastState?.scriptTitle).toBe('Ep 1')
    expect(wsSnap?.lastBroadcastState?.isPlaying).toBe(true)

    const restSnap = parseDirectorSnapshot({
      roomId: 'room_2',
      scriptTitle: 'Ep 2',
      scriptText: 'Second take',
      isPlaying: false,
    })
    expect(restSnap?.roomId).toBe('room_2')
    expect(restSnap?.lastBroadcastState?.scriptTitle).toBe('Ep 2')
  })

  it('enforces Postgres advisory lock serialization and tolerates already-revoked prior credentials on SCIM rotation (P1-7)', async () => {
    // 1. Verify serializeScimOrgMutation acquires/releases pg_advisory_lock and serializes work
    const queries: Array<{ sql: string; params?: unknown[] }> = []
    const releaseCalls: Array<Error | boolean | undefined> = []
    let activeWorkers = 0
    let maxConcurrentWorkers = 0

    const mockPool: AdvisoryLockPool = {
      async connect(): Promise<AdvisoryLockClient> {
        return {
          async query(sql: string, params?: unknown[]) {
            queries.push({ sql, params })
            return { rows: [] }
          },
          release(destroy?: Error | boolean) {
            releaseCalls.push(destroy)
          },
        }
      },
    }

    await Promise.all([
      serializeScimOrgMutation(
        'org_lock_1',
        async () => {
          activeWorkers += 1
          maxConcurrentWorkers = Math.max(maxConcurrentWorkers, activeWorkers)
          await new Promise((r) => setTimeout(r, 15))
          activeWorkers -= 1
          return 'first'
        },
        mockPool,
      ),
      serializeScimOrgMutation(
        'org_lock_1',
        async () => {
          activeWorkers += 1
          maxConcurrentWorkers = Math.max(maxConcurrentWorkers, activeWorkers)
          await new Promise((r) => setTimeout(r, 15))
          activeWorkers -= 1
          return 'second'
        },
        mockPool,
      ),
    ])

    expect(maxConcurrentWorkers).toBe(1)
    expect(queries.map((q) => q.sql)).toEqual([
      "SELECT pg_advisory_lock(hashtext('dante:scim:' || $1))",
      "SELECT pg_advisory_unlock(hashtext('dante:scim:' || $1))",
      "SELECT pg_advisory_lock(hashtext('dante:scim:' || $1))",
      "SELECT pg_advisory_unlock(hashtext('dante:scim:' || $1))",
    ])
    expect(queries.every((q) => q.params?.[0] === 'org_lock_1')).toBe(true)
    expect(releaseCalls).toEqual([false, false])

    // 2. Verify client is destroyed (release(true)) if pg_advisory_unlock fails
    const unlockFailReleases: Array<Error | boolean | undefined> = []
    const unlockFailPool: AdvisoryLockPool = {
      async connect(): Promise<AdvisoryLockClient> {
        return {
          async query(sql: string) {
            if (sql.includes('pg_advisory_unlock')) {
              throw new Error('connection terminated during unlock')
            }
            return { rows: [] }
          },
          release(destroy?: Error | boolean) {
            unlockFailReleases.push(destroy)
          },
        }
      },
    }
    const val = await serializeScimOrgMutation('org_lock_unlock_err', async () => 'ok', unlockFailPool)
    expect(val).toBe('ok')
    expect(unlockFailReleases).toEqual([true])

    // 3. Tolerates already-revoked / NOT_FOUND error during prior-credential cleanup in handleScimGenerateToken
    const auth = createDanteAuth({
      baseURL: TEST_BASE_URL,
      secret: TEST_AUTH_SECRET,
      scimCredentialHashSecret: TEST_SCIM_SECRET,
      enableRateLimit: false,
      enableBreachCheck: false,
    })

    const signUpRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/sign-up/email`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL },
        body: JSON.stringify({
          name: 'SCIM Owner',
          email: 'scim-tolerate@usedante.app',
          password: 'SuperSecureStudioPassword!2026',
        }),
      }),
    )
    expect(signUpRes.status).toBe(200)
    const cookie = extractCookieHeader(signUpRes)

    const orgRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/organization/create`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL, Cookie: cookie },
        body: JSON.stringify({ name: 'SCIM Tolerate Studio', slug: 'scim-tolerate-studio' }),
      }),
    )
    expect(orgRes.status).toBe(200)
    const orgId = ((await orgRes.json()) as { id?: string }).id ?? ''
    expect(orgId).toBeTruthy()

    // First call creates the managed SCIM connection
    const firstGen = await handleScimGenerateToken(
      new Request(`${TEST_BASE_URL}${SCIM_GENERATE_TOKEN_PATH}`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL, Cookie: cookie },
        body: JSON.stringify({ organizationId: orgId }),
      }),
      auth,
    )
    expect(firstGen.status).toBe(200)

    // Simulate concurrent replica already having revoked the prior credential -> NOT_FOUND on revoke
    const revokeSpy = vi
      .spyOn(auth.api, 'revokeSCIMManagedCredential')
      .mockRejectedValueOnce(new APIError('NOT_FOUND', { message: 'Managed SCIM connection not found' }))

    const secondGen = await handleScimGenerateToken(
      new Request(`${TEST_BASE_URL}${SCIM_GENERATE_TOKEN_PATH}`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL, Cookie: cookie },
        body: JSON.stringify({ organizationId: orgId }),
      }),
      auth,
    )
    expect(secondGen.status).toBe(200)
    const rotatedBody = (await secondGen.json()) as ScimGenerateTokenResponse
    expect(rotatedBody.scimToken).toBeTruthy()
    expect(revokeSpy).toHaveBeenCalledTimes(1)
    revokeSpy.mockRestore()
  })

  it('persists org-scoped API key bindings across fresh replica instances without RAM map and rolls back orphan keys on metadata failure (P1-8)', async () => {
    const sharedDb: Record<string, Record<string, unknown>[]> = {}
    const replicaA = createDanteAuth({
      baseURL: TEST_BASE_URL,
      secret: TEST_AUTH_SECRET,
      scimCredentialHashSecret: TEST_SCIM_SECRET,
      memoryDb: sharedDb,
      enableRateLimit: false,
      enableBreachCheck: false,
    })
    const replicaB = createDanteAuth({
      baseURL: TEST_BASE_URL,
      secret: TEST_AUTH_SECRET,
      scimCredentialHashSecret: TEST_SCIM_SECRET,
      memoryDb: sharedDb,
      enableRateLimit: false,
      enableBreachCheck: false,
    })

    const signUpRes = await replicaA.handler(
      new Request(`${TEST_BASE_URL}/api/auth/sign-up/email`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL },
        body: JSON.stringify({
          name: 'Replica Owner',
          email: 'replica-owner@usedante.app',
          password: 'SuperSecureStudioPassword!2026',
        }),
      }),
    )
    expect(signUpRes.status).toBe(200)
    const cookie = extractCookieHeader(signUpRes)

    const orgRes = await replicaA.handler(
      new Request(`${TEST_BASE_URL}/api/auth/organization/create`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL, Cookie: cookie },
        body: JSON.stringify({ name: 'Multi Replica Org', slug: 'multi-replica-org' }),
      }),
    )
    expect(orgRes.status).toBe(200)
    const orgId = ((await orgRes.json()) as { id?: string }).id ?? ''
    expect(orgId).toBeTruthy()

    // 1. Mint key on replicaA, verify on brand-new replicaB (reads strictly from DB metadata)
    const createRes = await handleCreateOrgScopedApiKey(
      new Request(`${TEST_BASE_URL}${API_KEY_CREATE_ORG_SCOPED_PATH}`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL, Cookie: cookie },
        body: JSON.stringify({
          name: 'Cross Replica Key',
          organizationId: orgId,
          scopes: ['scripts:read', 'director:control'],
        }),
      }),
      replicaA,
    )
    expect(createRes.status).toBe(200)
    const created = (await createRes.json()) as OrgScopedApiKeyCreateResponse
    expect(created.key).toBeTruthy()

    const serviceSecret = 'internal-verify-secret-minimum-32-characters-long'
    const verifyOnReplicaB = await handleInternalApiKeyVerify(
      new Request('http://localhost/internal/api-key/verify', {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          [INTERNAL_SERVICE_SECRET_HEADER]: serviceSecret,
        },
        body: JSON.stringify({ key: created.key }),
      }),
      replicaB,
      serviceSecret,
    )
    expect(verifyOnReplicaB.status).toBe(200)
    const verifiedBody = (await verifyOnReplicaB.json()) as InternalApiKeyVerifyResponse
    expect(verifiedBody.valid).toBe(true)
    expect(verifiedBody.key?.orgId).toBe(orgId)
    expect(verifiedBody.key?.role).toBe('creator')
    expect(verifiedBody.key?.scopes).toEqual(['scripts:read', 'director:control'])

    // 2. If adapter.update throws while persisting metadata, newly created apikey row is rolled back
    const countBefore = (sharedDb.apikey ?? []).length
    const authCtx = await replicaA.$context
    const updateSpy = vi
      .spyOn(authCtx.adapter, 'update')
      .mockRejectedValueOnce(new Error('DB write failure on metadata'))

    const failedCreateRes = await handleCreateOrgScopedApiKey(
      new Request(`${TEST_BASE_URL}${API_KEY_CREATE_ORG_SCOPED_PATH}`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL, Cookie: cookie },
        body: JSON.stringify({
          name: 'Orphan Rollback Key',
          organizationId: orgId,
          scopes: ['scripts:read'],
        }),
      }),
      replicaA,
    )
    expect(failedCreateRes.status).toBe(500)
    expect((sharedDb.apikey ?? []).length).toBe(countBefore)
    updateSpy.mockRestore()
  })

  it('prevents creatingOrgSlugs refcount corruption from pre-hook 401s and retries/logs webhook delivery failures without leaking secrets (P1-9)', async () => {
    // 1. Pre-hook 401 on /organization/create with same slug must NOT corrupt ordering
    const emitted: BetterAuthLifecycleEvent[] = []
    const auth = createDanteAuth({
      baseURL: TEST_BASE_URL,
      secret: TEST_AUTH_SECRET,
      scimCredentialHashSecret: TEST_SCIM_SECRET,
      enableRateLimit: false,
      enableBreachCheck: false,
      lifecycleEventEmitter: (ev) => {
        emitted.push(ev)
      },
    })

    const signUpRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/sign-up/email`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL },
        body: JSON.stringify({
          name: 'Slug Owner',
          email: 'slug-owner@usedante.app',
          password: 'SuperSecureStudioPassword!2026',
        }),
      }),
    )
    expect(signUpRes.status).toBe(200)
    const cookie = extractCookieHeader(signUpRes)

    // Interleave an unauthenticated 401 /organization/create with the same slug alongside valid create
    const [unauthRes, validOrgRes] = await Promise.all([
      auth.handler(
        new Request(`${TEST_BASE_URL}/api/auth/organization/create`, {
          method: 'POST',
          headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL },
          body: JSON.stringify({ name: 'Race Org', slug: 'race-slug-guard' }),
        }),
      ),
      auth.handler(
        new Request(`${TEST_BASE_URL}/api/auth/organization/create`, {
          method: 'POST',
          headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL, Cookie: cookie },
          body: JSON.stringify({ name: 'Race Org', slug: 'race-slug-guard' }),
        }),
      ),
    ])
    expect(unauthRes.status).toBe(401)
    expect(validOrgRes.status).toBe(200)
    const orgCreatedIdx = emitted.findIndex((e) => e.type === 'organization.created')
    const memberAddedIdx = emitted.findIndex((e) => e.type === 'member.added')
    expect(orgCreatedIdx).toBeGreaterThanOrEqual(0)
    if (memberAddedIdx >= 0) {
      expect(orgCreatedIdx).toBeLessThan(memberAddedIdx)
    }

    // 2. emitBetterAuthLifecycleEvent retries transient 503/network failures and succeeds on 3rd attempt
    const secret = 'super-secret-webhook-signing-key-never-log-this-value'
    const errorSpy = vi.spyOn(console, 'error').mockImplementation(() => {})
    try {
      let attemptCount = 0
      const flakyFetch: typeof fetch = async () => {
        attemptCount += 1
        if (attemptCount === 1) throw new Error('ECONNRESET')
        if (attemptCount === 2) return new Response('rate limited', { status: 429 })
        return new Response(JSON.stringify({ accepted: true }), { status: 202 })
      }
      const recovered = await emitBetterAuthLifecycleEvent(
        {
          type: 'apikey.revoked',
          api_key_id: 'key_retry_ok',
          user_id: 'usr_1',
          email: 'private-email@usedante.app',
        },
        {
          secret,
          origin: 'https://api.usedante.app',
          isProd: true,
          retryDelaysMs: [1, 1],
          fetchImpl: flakyFetch,
        },
      )
      expect(recovered.delivered).toBe(true)
      expect(recovered.status).toBe(202)
      expect(attemptCount).toBe(3)
      expect(errorSpy).not.toHaveBeenCalled()

      // 3. Persistent 503 exhausts 2 retries (3 total attempts) and logs redacted structured error (zero secrets/PII)
      let failAttempts = 0
      const always503Fetch: typeof fetch = async () => {
        failAttempts += 1
        return new Response('unavailable', { status: 503 })
      }
      const failed = await emitBetterAuthLifecycleEvent(
        {
          type: 'apikey.revoked',
          api_key_id: 'key_retry_fail',
          user_id: 'usr_2',
          email: 'secret-email@usedante.app',
        },
        {
          secret,
          origin: 'https://api.usedante.app',
          isProd: true,
          retryDelaysMs: [1, 1],
          fetchImpl: always503Fetch,
        },
      )
      expect(failed.delivered).toBe(false)
      expect(failed.status).toBe(503)
      expect(failAttempts).toBe(3)
      expect(errorSpy).toHaveBeenCalledTimes(1)
      const loggedOutput = errorSpy.mock.calls[0]?.map((arg) => String(arg)).join(' ') ?? ''
      expect(loggedOutput).toContain('apikey.revoked')
      expect(loggedOutput).toContain('"attempts":3')
      expect(loggedOutput).toContain('"status":503')
      expect(loggedOutput).not.toContain(secret)
      expect(loggedOutput).not.toContain('secret-email@usedante.app')

      // 4. Non-retryable 401 fails immediately (1 attempt) and logs structured error
      errorSpy.mockClear()
      let unauthAttempts = 0
      const always401Fetch: typeof fetch = async () => {
        unauthAttempts += 1
        return new Response('invalid signature', { status: 401 })
      }
      const rejected = await emitBetterAuthLifecycleEvent(
        {
          type: 'session.revoked',
          user_id: 'usr_3',
          session_id: 'ses_3',
        },
        {
          secret,
          origin: 'https://api.usedante.app',
          isProd: true,
          retryDelaysMs: [1, 1],
          fetchImpl: always401Fetch,
        },
      )
      expect(rejected.delivered).toBe(false)
      expect(rejected.status).toBe(401)
      expect(unauthAttempts).toBe(1)
      expect(errorSpy).toHaveBeenCalledTimes(1)
    } finally {
      errorSpy.mockRestore()
    }
  })
})

describe('Round 4 Better Auth & Federation Security Fixes', () => {
  it('P0-1: blocks passwordless Magic Link & Email OTP sign-in for 2FA-enabled users and requires mfaVerified for sensitive MFA/passkey mutations', async () => {
    const memoryDb: Record<string, unknown[]> = {}
    const sentMagicLinks: MagicLinkDeliveryPayload[] = []
    const sentOtps: EmailOTPDeliveryPayload[] = []
    const auth = createTestAuth({
      memoryDb,
      emailTransport: {
        sendMagicLink: (payload) => {
          sentMagicLinks.push(payload)
        },
        sendVerificationOTP: (payload) => {
          sentOtps.push(payload)
        },
      },
    })

    // Confirm passkey plugin enforces userVerification: 'required' (P2-1)
    const passkeyPlugin = (auth.options.plugins ?? []).find((p) => p.id === 'passkey') as
      | { options?: { authenticatorSelection?: { residentKey?: string; userVerification?: string } } }
      | undefined
    expect(passkeyPlugin?.options?.authenticatorSelection).toEqual({
      residentKey: 'preferred',
      userVerification: 'required',
    })

    // Create a user and enable 2FA on their account
    const signUpRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/sign-up/email`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL },
        body: JSON.stringify({
          name: 'MFA User',
          email: 'mfa-user@usedante.app',
          password: 'SuperSecureStudioPassword!2026',
        }),
      }),
    )
    expect(signUpRes.status).toBe(200)
    const userId = ((await signUpRes.json()) as { user?: { id?: string } }).user?.id ?? ''
    const userCookie = extractCookieHeader(signUpRes)
    expect(userId).toBeTruthy()

    const usersTable = (memoryDb.user ?? []) as Array<Record<string, unknown>>
    const sessionsTable = (memoryDb.session ?? []) as Array<Record<string, unknown>>
    const userRow = usersTable.find((u) => u.id === userId)
    expect(userRow).toBeDefined()
    if (userRow) {
      userRow.twoFactorEnabled = true
    }
    const initialSessionCount = sessionsTable.filter((s) => s.userId === userId).length

    // (a) Trigger & attempt Magic Link verify -> MUST be blocked with 403 TWO_FACTOR_REQUIRED
    const sendMagicRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/sign-in/magic-link`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL },
        body: JSON.stringify({ email: 'mfa-user@usedante.app', callbackURL: '/app' }),
      }),
    )
    expect(sendMagicRes.status).toBe(200)
    expect(sentMagicLinks).toHaveLength(1)
    const magicToken = sentMagicLinks[0]?.token ?? ''
    expect(magicToken).toBeTruthy()

    const verifyMagicRes = await auth.handler(
      new Request(
        `${TEST_BASE_URL}/api/auth/magic-link/verify?token=${encodeURIComponent(magicToken)}&callbackURL=%2Fapp`,
        {
          method: 'GET',
          headers: { Origin: TEST_BASE_URL },
        },
      ),
    )
    expect(verifyMagicRes.status).toBe(403)
    const magicErr = (await verifyMagicRes.json()) as { code?: string }
    expect(magicErr.code).toBe('TWO_FACTOR_REQUIRED')
    expect(sessionsTable.filter((s) => s.userId === userId).length).toBe(initialSessionCount)

    // (b) Trigger & attempt 6-Digit Email OTP sign-in and verify-email -> MUST be blocked with 403 TWO_FACTOR_REQUIRED
    const sendSignInOtpRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/email-otp/send-verification-otp`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL },
        body: JSON.stringify({ email: 'mfa-user@usedante.app', type: 'sign-in' }),
      }),
    )
    expect(sendSignInOtpRes.status).toBe(200)
    const signInOtp = sentOtps.find((o) => o.type === 'sign-in')?.otp ?? ''
    expect(signInOtp).toBeTruthy()

    const otpSignInRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/sign-in/email-otp`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL },
        body: JSON.stringify({ email: 'mfa-user@usedante.app', otp: signInOtp }),
      }),
    )
    expect(otpSignInRes.status).toBe(403)
    expect(((await otpSignInRes.json()) as { code?: string }).code).toBe('TWO_FACTOR_REQUIRED')

    const sendVerifyOtpRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/email-otp/send-verification-otp`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL },
        body: JSON.stringify({ email: 'mfa-user@usedante.app', type: 'email-verification' }),
      }),
    )
    expect(sendVerifyOtpRes.status).toBe(200)
    const verifyOtp = sentOtps.find((o) => o.type === 'email-verification')?.otp ?? ''
    expect(verifyOtp).toBeTruthy()

    const otpVerifyEmailRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/email-otp/verify-email`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL },
        body: JSON.stringify({ email: 'mfa-user@usedante.app', otp: verifyOtp }),
      }),
    )
    expect(otpVerifyEmailRes.status).toBe(403)
    expect(((await otpVerifyEmailRes.json()) as { code?: string }).code).toBe('TWO_FACTOR_REQUIRED')
    expect(sessionsTable.filter((s) => s.userId === userId).length).toBe(initialSessionCount)

    // (c) Session with mfaVerified !== true MUST be rejected with 403 MFA_REQUIRED on sensitive MFA/passkey/device routes
    const userSessionRow = sessionsTable.find((s) => s.userId === userId)
    expect(userSessionRow).toBeDefined()
    if (userSessionRow) {
      userSessionRow.mfaVerified = false
    }

    const genPasskeyRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/passkey/generate-register-options?name=EscalationKey`, {
        method: 'GET',
        headers: { Origin: TEST_BASE_URL, Cookie: userCookie },
      }),
    )
    expect(genPasskeyRes.status).toBe(403)
    expect(((await genPasskeyRes.json()) as { code?: string }).code).toBe('MFA_REQUIRED')

    const disable2faRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/two-factor/disable`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          Cookie: userCookie,
        },
        body: JSON.stringify({ password: 'SuperSecureStudioPassword!2026' }),
      }),
    )
    expect(disable2faRes.status).toBe(403)
    expect(((await disable2faRes.json()) as { code?: string }).code).toBe('MFA_REQUIRED')

    const approveDeviceRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/device/approve`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          Cookie: userCookie,
        },
        body: JSON.stringify({ userCode: 'ABC123' }),
      }),
    )
    expect(approveDeviceRes.status).toBe(403)
    expect(((await approveDeviceRes.json()) as { code?: string }).code).toBe('MFA_REQUIRED')

    // Once mfaVerified is true, passkey registration options succeed and demand userVerification='required'
    if (userSessionRow) {
      userSessionRow.mfaVerified = true
    }
    const allowedPasskeyRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/passkey/generate-register-options?name=VerifiedKey`, {
        method: 'GET',
        headers: { Origin: TEST_BASE_URL, Cookie: userCookie },
      }),
    )
    expect(allowedPasskeyRes.status).toBe(200)
    const pkOpts = (await allowedPasskeyRes.json()) as {
      authenticatorSelection?: { userVerification?: string }
    }
    expect(pkOpts.authenticatorSelection?.userVerification).toBe('required')
  })

  it('P0-2: blocks unscoped/non-admin /sso/register and rejects cross-domain SSO assertions before creating any user row', async () => {
    const memoryDb: Record<string, unknown[]> = {}
    const auth = createTestAuth({ memoryDb })

    const signUp = async (name: string, email: string) => {
      const res = await auth.handler(
        new Request(`${TEST_BASE_URL}/api/auth/sign-up/email`, {
          method: 'POST',
          headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL },
          body: JSON.stringify({ name, email, password: 'SuperSecureStudioPassword!2026' }),
        }),
      )
      expect(res.status).toBe(200)
      const body = (await res.json()) as { user?: { id?: string } }
      return { userId: body.user?.id ?? '', cookie: extractCookieHeader(res) }
    }

    const owner = await signUp('SSO Owner', 'sso-owner@attacker.com')
    const editor = await signUp('SSO Editor', 'sso-editor@attacker.com')

    const createOrgRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/organization/create`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          Cookie: owner.cookie,
        },
        body: JSON.stringify({ name: 'Attacker Org', slug: 'attacker-org' }),
      }),
    )
    expect(createOrgRes.status).toBe(200)
    const orgId = ((await createOrgRes.json()) as { id?: string }).id ?? ''

    await auth.api.addMember({
      body: { organizationId: orgId, userId: editor.userId, role: 'editor' },
    })

    const baseOidcPayload = {
      providerId: 'attacker-oidc',
      issuer: 'https://idp.attacker.com',
      domain: 'attacker.com',
      oidcConfig: {
        clientId: 'attacker-client',
        clientSecret: 'attacker-secret',
        authorizationEndpoint: 'https://idp.attacker.com/oauth2/authorize',
        tokenEndpoint: 'https://idp.attacker.com/oauth2/token',
        jwksEndpoint: 'https://idp.attacker.com/.well-known/jwks.json',
        discoveryEndpoint: 'https://idp.attacker.com/.well-known/openid-configuration',
        skipDiscovery: true,
      },
    }

    // (a) Personal/unscoped /sso/register without organizationId MUST be rejected (400)
    const unscopedRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/sso/register`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          Cookie: owner.cookie,
        },
        body: JSON.stringify(baseOidcPayload),
      }),
    )
    expect(unscopedRes.status).toBe(400)
    expect(((await unscopedRes.json()) as { code?: string }).code).toBe('ORGANIZATION_REQUIRED')

    // (b) Non-admin org member MUST be rejected (403)
    const editorRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/sso/register`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          Cookie: editor.cookie,
        },
        body: JSON.stringify({ ...baseOidcPayload, organizationId: orgId }),
      }),
    )
    expect(editorRes.status).toBe(403)
    expect(((await editorRes.json()) as { code?: string }).code).toBe('FORBIDDEN')

    // (c) Org owner registers the SSO provider cleanly
    const ownerRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/sso/register`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          Cookie: owner.cookie,
        },
        body: JSON.stringify({ ...baseOidcPayload, organizationId: orgId }),
      }),
    )
    expect(ownerRes.status).toBe(200)

    const ssoProviders = (memoryDb.ssoProvider ?? []) as Array<Record<string, unknown>>
    const attackerProvider = ssoProviders.find((p) => p.providerId === 'attacker-oidc')
    expect(attackerProvider).toBeDefined()
    if (attackerProvider) {
      attackerProvider.domainVerified = true
    }

    // Invoke the configured SSO resolveUser boundary directly with attacker.com asserting victim@corp.com
    const ssoPlugin = (auth.options.plugins ?? []).find((p) => p.id === 'sso') as
      | {
          options?: {
            resolveUser?: (
              input: Record<string, unknown>,
              ctx: { database: unknown },
            ) => Promise<{ action: string; code?: string; message?: string }>
          }
        }
      | undefined
    expect(typeof ssoPlugin?.options?.resolveUser).toBe('function')
    const authCtx = await auth.$context

    const crossDomainDecision = await ssoPlugin?.options?.resolveUser?.(
      {
        protocol: 'oidc',
        providerId: 'attacker-oidc',
        accountKey: { issuer: 'https://idp.attacker.com', accountId: 'sub-victim-1' },
        providerUser: {
          email: 'victim@corp.com',
          emailVerified: true,
          name: 'Victim Corp',
        },
        providerClaims: { email: 'victim@corp.com' },
        verifiedIdTokenClaims: { email: 'victim@corp.com' },
        providerReference: {
          providerId: 'attacker-oidc',
          source: { type: 'persisted', recordId: String(attackerProvider?.id ?? '') },
          authenticationConfigurationFingerprint: 'fp-1',
        },
      },
      { database: authCtx.adapter },
    )
    expect(crossDomainDecision?.action).toBe('reject')
    expect(crossDomainDecision?.code).toBe('SSO_EMAIL_DOMAIN_MISMATCH')

    // Zero user row created for victim@corp.com
    const usersTable = (memoryDb.user ?? []) as Array<Record<string, unknown>>
    expect(usersTable.some((u) => u.email === 'victim@corp.com')).toBe(false)

    // Matching verified domain succeeds
    const sameDomainDecision = await ssoPlugin?.options?.resolveUser?.(
      {
        protocol: 'oidc',
        providerId: 'attacker-oidc',
        accountKey: { issuer: 'https://idp.attacker.com', accountId: 'sub-legit-1' },
        providerUser: {
          email: 'legit@attacker.com',
          emailVerified: true,
          name: 'Legit User',
        },
        providerClaims: { email: 'legit@attacker.com' },
        verifiedIdTokenClaims: { email: 'legit@attacker.com' },
        providerReference: {
          providerId: 'attacker-oidc',
          source: { type: 'persisted', recordId: String(attackerProvider?.id ?? '') },
          authenticationConfigurationFingerprint: 'fp-1',
        },
      },
      { database: authCtx.adapter },
    )
    expect(sameDomainDecision?.action).toBe('continue')

    // Unverified provider domain MUST also be rejected even on matching email domain
    if (attackerProvider) {
      attackerProvider.domainVerified = false
    }
    const unverifiedDecision = await ssoPlugin?.options?.resolveUser?.(
      {
        protocol: 'oidc',
        providerId: 'attacker-oidc',
        accountKey: { issuer: 'https://idp.attacker.com', accountId: 'sub-legit-2' },
        providerUser: {
          email: 'legit@attacker.com',
          emailVerified: true,
          name: 'Legit User',
        },
        providerClaims: { email: 'legit@attacker.com' },
        verifiedIdTokenClaims: { email: 'legit@attacker.com' },
        providerReference: {
          providerId: 'attacker-oidc',
          source: { type: 'persisted', recordId: String(attackerProvider?.id ?? '') },
          authenticationConfigurationFingerprint: 'fp-1',
        },
      },
      { database: authCtx.adapter },
    )
    expect(unverifiedDecision?.action).toBe('reject')
    expect(unverifiedDecision?.code).toBe('SSO_EMAIL_DOMAIN_MISMATCH')
  })

  it('P0-3: binds auth_method="sso" strictly to active org verified SSO provider and downgrades cross-org SSO to "external_sso"', async () => {
    const memoryDb: Record<string, unknown[]> = {}
    const auth = createTestAuth({ memoryDb })

    const signUpRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/sign-up/email`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL },
        body: JSON.stringify({
          name: 'Dual Org User',
          email: 'dual@studio-a.com',
          password: 'SuperSecureStudioPassword!2026',
        }),
      }),
    )
    expect(signUpRes.status).toBe(200)
    const userId = ((await signUpRes.json()) as { user?: { id?: string } }).user?.id ?? ''
    const cookie = extractCookieHeader(signUpRes)

    const createOrg = async (name: string, slug: string) => {
      const res = await auth.handler(
        new Request(`${TEST_BASE_URL}/api/auth/organization/create`, {
          method: 'POST',
          headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL, Cookie: cookie },
          body: JSON.stringify({ name, slug }),
        }),
      )
      expect(res.status).toBe(200)
      return ((await res.json()) as { id?: string }).id ?? ''
    }

    const orgAId = await createOrg('Org A', 'org-a-sso')
    const orgBId = await createOrg('Org B', 'org-b-sso')

    const ssoProviders = (memoryDb.ssoProvider ?? []) as Array<Record<string, unknown>>
    ssoProviders.push(
      {
        id: 'prov-row-a',
        providerId: 'okta-org-a',
        issuer: 'https://a.okta.com',
        domain: 'studio-a.com',
        domainVerified: true,
        organizationId: orgAId,
        userId,
      },
      {
        id: 'prov-row-b',
        providerId: 'okta-org-b',
        issuer: 'https://b.okta.com',
        domain: 'studio-b.com',
        domainVerified: true,
        organizationId: orgBId,
        userId,
      },
    )

    const sessionsTable = (memoryDb.session ?? []) as Array<Record<string, unknown>>
    const sessionRow = sessionsTable.find((s) => s.userId === userId)
    expect(sessionRow).toBeDefined()
    if (sessionRow) {
      sessionRow.authMethod = 'sso'
      sessionRow.ssoProvider = 'okta-org-a'
      sessionRow.activeOrganizationId = orgAId
    }

    const decodeJwt = async () => {
      const res = await auth.handler(
        new Request(`${TEST_BASE_URL}/api/auth/token`, {
          method: 'GET',
          headers: { Origin: TEST_BASE_URL, Cookie: cookie },
        }),
      )
      expect(res.status).toBe(200)
      const token = ((await res.json()) as { token?: string }).token ?? ''
      return JSON.parse(
        Buffer.from(token.split('.')[1] ?? '', 'base64url').toString('utf8'),
      ) as Record<string, unknown>
    }

    // Active Org A with Org A's verified provider -> auth_method: 'sso'
    const orgAPayload = await decodeJwt()
    expect(orgAPayload.org_id).toBe(orgAId)
    expect(orgAPayload.auth_method).toBe('sso')
    expect(orgAPayload.sso_provider).toBe('okta-org-a')

    // Switch active org to Org B while session authenticated via Org A's SSO -> downgraded to 'external_sso'
    const switchRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/organization/set-active`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL, Cookie: cookie },
        body: JSON.stringify({ organizationId: orgBId }),
      }),
    )
    expect(switchRes.status).toBe(200)

    const crossOrgPayload = await decodeJwt()
    expect(crossOrgPayload.org_id).toBe(orgBId)
    expect(crossOrgPayload.auth_method).toBe('external_sso')
    expect(crossOrgPayload.sso_provider).toBeUndefined()

    // Session authenticated via Org B's own verified SSO provider -> auth_method: 'sso'
    if (sessionRow) {
      sessionRow.authMethod = 'sso'
      sessionRow.ssoProvider = 'okta-org-b'
    }
    const orgBPayload = await decodeJwt()
    expect(orgBPayload.org_id).toBe(orgBId)
    expect(orgBPayload.auth_method).toBe('sso')
    expect(orgBPayload.sso_provider).toBe('okta-org-b')
  })

  it('P1-1: POST /api/auth/reset-password revokes all existing sessions and emits user.password_changed for the reset user ID', async () => {
    const emittedEvents: BetterAuthLifecycleEvent[] = []
    const resetPayloads: PasswordResetEmailPayload[] = []
    const auth = createTestAuth({
      lifecycleEventEmitter: (ev) => {
        emittedEvents.push(ev)
      },
      emailTransport: {
        sendPasswordReset: (payload) => {
          resetPayloads.push(payload)
        },
      },
    })

    const victimSignUp = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/sign-up/email`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL },
        body: JSON.stringify({
          name: 'Reset Target',
          email: 'reset-target@usedante.app',
          password: 'OldStudioPassword!2026',
        }),
      }),
    )
    expect(victimSignUp.status).toBe(200)
    const victimUserId = ((await victimSignUp.json()) as { user?: { id?: string } }).user?.id ?? ''
    const victimCookie = extractCookieHeader(victimSignUp)

    // Another user signed in on the same browser (ensuring reset-password never attributes event to wrong user)
    const otherSignUp = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/sign-up/email`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL },
        body: JSON.stringify({
          name: 'Other Browser User',
          email: 'other-browser@usedante.app',
          password: 'OtherStudioPassword!2026',
        }),
      }),
    )
    expect(otherSignUp.status).toBe(200)
    const otherUserId = ((await otherSignUp.json()) as { user?: { id?: string } }).user?.id ?? ''
    const otherCookie = extractCookieHeader(otherSignUp)

    const requestResetRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/request-password-reset`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL },
        body: JSON.stringify({
          email: 'reset-target@usedante.app',
          redirectTo: `${TEST_BASE_URL}/app/reset-password`,
        }),
      }),
    )
    expect(requestResetRes.status).toBe(200)
    expect(resetPayloads).toHaveLength(1)
    const resetToken = resetPayloads[0]?.token ?? ''
    expect(resetToken).toBeTruthy()

    const resetRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/reset-password`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          Cookie: otherCookie,
        },
        body: JSON.stringify({
          token: resetToken,
          newPassword: 'BrandNewStudioPassword!2026',
        }),
      }),
    )
    expect(resetRes.status).toBe(200)

    // Victim's existing session MUST be revoked
    const victimSessionCheck = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/get-session`, {
        method: 'GET',
        headers: { Origin: TEST_BASE_URL, Cookie: victimCookie },
      }),
    )
    expect(victimSessionCheck.status).toBe(200)
    expect(await victimSessionCheck.json()).toBeNull()

    // user.password_changed MUST be emitted for victimUserId and NEVER for otherUserId
    const passwordEvents = emittedEvents.filter((ev) => ev.type === 'user.password_changed')
    expect(passwordEvents.some((ev) => ev.user_id === victimUserId)).toBe(true)
    expect(passwordEvents.some((ev) => ev.user_id === otherUserId)).toBe(false)
  })

  it('P1-2: cleans up SCIM connections and org-scoped API keys on org deletion, and removes org membership + emits scim.user_deprovisioned on SCIM deactivation', async () => {
    const memoryDb: Record<string, unknown[]> = {}
    const emittedEvents: BetterAuthLifecycleEvent[] = []
    const serviceSecret = 'internal-service-secret-minimum-32-characters-long'
    const auth = createTestAuth({
      memoryDb,
      lifecycleEventEmitter: (ev) => {
        emittedEvents.push(ev)
      },
    })

    const signUpRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/sign-up/email`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL },
        body: JSON.stringify({
          name: 'Enterprise Owner',
          email: 'ent-owner@usedante.app',
          password: 'SuperSecureStudioPassword!2026',
        }),
      }),
    )
    expect(signUpRes.status).toBe(200)
    const ownerCookie = extractCookieHeader(signUpRes)

    const createOrg = async (name: string, slug: string) => {
      const res = await auth.handler(
        new Request(`${TEST_BASE_URL}/api/auth/organization/create`, {
          method: 'POST',
          headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL, Cookie: ownerCookie },
          body: JSON.stringify({ name, slug }),
        }),
      )
      expect(res.status).toBe(200)
      return ((await res.json()) as { id?: string }).id ?? ''
    }

    // Part A: Org deletion decommissions SCIM connections and deletes org-scoped API keys
    const doomedOrgId = await createOrg('Doomed Studio', 'doomed-studio')

    const scimGenRes = await handleScimGenerateToken(
      new Request(`${TEST_BASE_URL}${SCIM_GENERATE_TOKEN_PATH}`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          Cookie: ownerCookie,
        },
        body: JSON.stringify({ organizationId: doomedOrgId }),
      }),
      auth,
    )
    expect(scimGenRes.status).toBe(200)
    const doomedScim = (await scimGenRes.json()) as ScimGenerateTokenResponse
    expect(doomedScim.scimToken).toBeTruthy()

    const orgKeyRes = await handleCreateOrgScopedApiKey(
      new Request(`${TEST_BASE_URL}${API_KEY_CREATE_ORG_SCOPED_PATH}`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          Cookie: ownerCookie,
        },
        body: JSON.stringify({
          name: 'Doomed Org Key',
          organizationId: doomedOrgId,
          scopes: ['scripts:read'],
        }),
      }),
      auth,
    )
    expect(orgKeyRes.status).toBe(200)
    const doomedKey = (await orgKeyRes.json()) as OrgScopedApiKeyCreateResponse
    expect(doomedKey.key).toBeTruthy()

    const deleteOrgRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/organization/delete`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          Cookie: ownerCookie,
        },
        body: JSON.stringify({ organizationId: doomedOrgId }),
      }),
    )
    expect(deleteOrgRes.status).toBe(200)

    // Previously valid SCIM token MUST now fail authentication (401)
    const deadScimRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/scim/v2/Users`, {
        method: 'GET',
        headers: { Authorization: `Bearer ${doomedScim.scimToken}` },
      }),
    )
    expect(deadScimRes.status).toBe(401)

    // Org-scoped API key MUST be deleted & rejected on verify
    const deadKeyVerify = await handleInternalApiKeyVerify(
      new Request('http://localhost/internal/api-key/verify', {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          [INTERNAL_SERVICE_SECRET_HEADER]: serviceSecret,
        },
        body: JSON.stringify({ key: doomedKey.key }),
      }),
      auth,
      serviceSecret,
    )
    const deadKeyBody = (await deadKeyVerify.json()) as InternalApiKeyVerifyResponse
    expect(deadKeyBody.valid).toBe(false)
    expect(
      emittedEvents.some(
        (ev) =>
          ev.type === 'apikey.revoked' &&
          ev.api_key_id === doomedKey.id &&
          ev.org_id === doomedOrgId,
      ),
    ).toBe(true)

    // Part B: SCIM user deactivation removes org membership and emits scim.user_deprovisioned
    const activeOrgId = await createOrg('Active SCIM Studio', 'active-scim-studio')
    const scimGen2 = await handleScimGenerateToken(
      new Request(`${TEST_BASE_URL}${SCIM_GENERATE_TOKEN_PATH}`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          Cookie: ownerCookie,
        },
        body: JSON.stringify({ organizationId: activeOrgId }),
      }),
      auth,
    )
    expect(scimGen2.status).toBe(200)
    const activeScim = (await scimGen2.json()) as ScimGenerateTokenResponse

    const createScimUserRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/scim/v2/Users`, {
        method: 'POST',
        headers: {
          Authorization: `Bearer ${activeScim.scimToken}`,
          'Content-Type': 'application/scim+json',
        },
        body: JSON.stringify({
          schemas: ['urn:ietf:params:scim:schemas:core:2.0:User'],
          userName: 'scim-emp@usedante.app',
          displayName: 'SCIM Employee',
          active: true,
          emails: [{ value: 'scim-emp@usedante.app', primary: true }],
        }),
      }),
    )
    expect(createScimUserRes.status).toBe(201)
    const createdScimUser = (await createScimUserRes.json()) as { id?: string }
    const scimUserId = createdScimUser.id ?? ''
    expect(scimUserId).toBeTruthy()

    const usersTable = (memoryDb.user ?? []) as Array<Record<string, unknown>>
    const scimEmpUser = usersTable.find((u) => u.email === 'scim-emp@usedante.app')
    const scimEmpUserId = String(scimEmpUser?.id ?? '')
    expect(scimEmpUserId).toBeTruthy()

    await auth.api.addMember({
      body: { organizationId: activeOrgId, userId: scimEmpUserId, role: 'creator' },
    })

    const patchDeactivateRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/scim/v2/Users/${encodeURIComponent(scimUserId)}`, {
        method: 'PATCH',
        headers: {
          Authorization: `Bearer ${activeScim.scimToken}`,
          'Content-Type': 'application/scim+json',
        },
        body: JSON.stringify({
          schemas: ['urn:ietf:params:scim:api:messages:2.0:PatchOp'],
          Operations: [{ op: 'replace', path: 'active', value: false }],
        }),
      }),
    )
    expect(patchDeactivateRes.status).toBe(200)

    const membersTable = (memoryDb.member ?? []) as Array<Record<string, unknown>>
    expect(
      membersTable.some((m) => m.organizationId === activeOrgId && m.userId === scimEmpUserId),
    ).toBe(false)
    expect(
      emittedEvents.some(
        (ev) =>
          ev.type === 'scim.user_deprovisioned' &&
          ev.user_id === scimEmpUserId &&
          ev.org_id === activeOrgId,
      ),
    ).toBe(true)
  })

  it('P1-3: removed member sessions clear activeOrganizationId/activeTeamId and freshly minted JWTs never contain removed org_id', async () => {
    const memoryDb: Record<string, unknown[]> = {}
    const auth = createTestAuth({ memoryDb })

    const signUp = async (name: string, email: string) => {
      const res = await auth.handler(
        new Request(`${TEST_BASE_URL}/api/auth/sign-up/email`, {
          method: 'POST',
          headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL },
          body: JSON.stringify({ name, email, password: 'SuperSecureStudioPassword!2026' }),
        }),
      )
      expect(res.status).toBe(200)
      const body = (await res.json()) as { user?: { id?: string } }
      return { userId: body.user?.id ?? '', cookie: extractCookieHeader(res) }
    }

    const owner = await signUp('Removal Owner', 'rm-owner@usedante.app')
    const member = await signUp('Removal Member', 'rm-member@usedante.app')

    const createOrgRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/organization/create`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL, Cookie: owner.cookie },
        body: JSON.stringify({ name: 'Removal Studio', slug: 'removal-studio' }),
      }),
    )
    expect(createOrgRes.status).toBe(200)
    const orgId = ((await createOrgRes.json()) as { id?: string }).id ?? ''

    await auth.api.addMember({
      body: { organizationId: orgId, userId: member.userId, role: 'creator' },
    })

    const setActiveRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/organization/set-active`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL, Cookie: member.cookie },
        body: JSON.stringify({ organizationId: orgId }),
      }),
    )
    expect(setActiveRes.status).toBe(200)

    const decodeMemberJwt = async () => {
      const res = await auth.handler(
        new Request(`${TEST_BASE_URL}/api/auth/token`, {
          method: 'GET',
          headers: { Origin: TEST_BASE_URL, Cookie: member.cookie },
        }),
      )
      expect(res.status).toBe(200)
      const token = ((await res.json()) as { token?: string }).token ?? ''
      return JSON.parse(
        Buffer.from(token.split('.')[1] ?? '', 'base64url').toString('utf8'),
      ) as Record<string, unknown>
    }

    const beforeRemoval = await decodeMemberJwt()
    expect(beforeRemoval.org_id).toBe(orgId)
    expect(beforeRemoval.role).toBe('creator')

    const removeRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/organization/remove-member`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL, Cookie: owner.cookie },
        body: JSON.stringify({
          organizationId: orgId,
          memberIdOrEmail: 'rm-member@usedante.app',
        }),
      }),
    )
    expect(removeRes.status).toBe(200)

    // Session columns were cleared by afterRemoveMember
    const sessionsTable = (memoryDb.session ?? []) as Array<Record<string, unknown>>
    const memberSession = sessionsTable.find((s) => s.userId === member.userId)
    expect(memberSession?.activeOrganizationId).toBeNull()
    expect(memberSession?.activeTeamId).toBeNull()

    // Fresh JWT has org_id: null
    const afterRemoval = await decodeMemberJwt()
    expect(afterRemoval.org_id).toBeNull()
    expect(afterRemoval.team_id).toBeNull()
    expect(afterRemoval.workspace_id).toBe(`personal:${member.userId}`)
  })

  it('P1-4: requires email verification before accepting organization invitations', async () => {
    const memoryDb: Record<string, unknown[]> = {}
    const invitations: OrganizationInvitationEmailPayload[] = []
    const auth = createTestAuth({
      memoryDb,
      emailTransport: {
        sendOrganizationInvitation: (payload) => {
          invitations.push(payload)
        },
      },
    })

    const signUp = async (name: string, email: string) => {
      const res = await auth.handler(
        new Request(`${TEST_BASE_URL}/api/auth/sign-up/email`, {
          method: 'POST',
          headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL },
          body: JSON.stringify({ name, email, password: 'SuperSecureStudioPassword!2026' }),
        }),
      )
      expect(res.status).toBe(200)
      const body = (await res.json()) as { user?: { id?: string } }
      return { userId: body.user?.id ?? '', cookie: extractCookieHeader(res) }
    }

    const owner = await signUp('Invite Owner', 'inv-owner@usedante.app')
    const invitee = await signUp('Unverified Invitee', 'inv-unverified@usedante.app')

    const createOrgRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/organization/create`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL, Cookie: owner.cookie },
        body: JSON.stringify({ name: 'Verified Invite Studio', slug: 'verified-invite-studio' }),
      }),
    )
    expect(createOrgRes.status).toBe(200)
    const orgId = ((await createOrgRes.json()) as { id?: string }).id ?? ''

    const inviteRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/organization/invite-member`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL, Cookie: owner.cookie },
        body: JSON.stringify({
          organizationId: orgId,
          email: 'inv-unverified@usedante.app',
          role: 'editor',
        }),
      }),
    )
    expect(inviteRes.status).toBe(200)
    const invitationId = invitations[0]?.id ?? ''
    expect(invitationId).toBeTruthy()

    // Unverified user MUST be rejected when accepting invitation
    const rejectAcceptRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/organization/accept-invitation`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          Cookie: invitee.cookie,
        },
        body: JSON.stringify({ invitationId }),
      }),
    )
    expect(rejectAcceptRes.status).toBe(403)

    // Once invitee verifies email, accepting the invitation succeeds
    const usersTable = (memoryDb.user ?? []) as Array<Record<string, unknown>>
    const inviteeRow = usersTable.find((u) => u.id === invitee.userId)
    if (inviteeRow) {
      inviteeRow.emailVerified = true
    }

    const acceptRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/organization/accept-invitation`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          Cookie: invitee.cookie,
        },
        body: JSON.stringify({ invitationId }),
      }),
    )
    expect(acceptRes.status).toBe(200)
  })

  it('P2: clamps org API key role to live member role, rate-limits custom auth endpoints, validates email headers, and exempts /api/v1/billing/webhooks/* from CSRF/JWT', async () => {
    resetCustomEndpointRateLimiter()
    const memoryDb: Record<string, unknown[]> = {}
    const serviceSecret = 'internal-service-secret-minimum-32-characters-long'
    const auth = createTestAuth({ memoryDb, enableRateLimit: true })

    // 1. Clamped live member role on handleInternalApiKeyVerify
    const signUpRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/sign-up/email`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL },
        body: JSON.stringify({
          name: 'Role Clamp Owner',
          email: 'clamp-owner@usedante.app',
          password: 'SuperSecureStudioPassword!2026',
        }),
      }),
    )
    expect(signUpRes.status).toBe(200)
    const ownerId = ((await signUpRes.json()) as { user?: { id?: string } }).user?.id ?? ''
    const ownerCookie = extractCookieHeader(signUpRes)

    const createOrgRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/organization/create`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL, Cookie: ownerCookie },
        body: JSON.stringify({ name: 'Clamp Studio', slug: 'clamp-studio' }),
      }),
    )
    expect(createOrgRes.status).toBe(200)
    const orgId = ((await createOrgRes.json()) as { id?: string }).id ?? ''

    const keyCreateRes = await handleCreateOrgScopedApiKey(
      new Request(`${TEST_BASE_URL}${API_KEY_CREATE_ORG_SCOPED_PATH}`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          Cookie: ownerCookie,
          'CF-Connecting-IP': '198.51.100.42',
        },
        body: JSON.stringify({
          name: 'Clamped Key',
          organizationId: orgId,
          scopes: ['scripts:read'],
        }),
      }),
      auth,
    )
    expect(keyCreateRes.status).toBe(200)
    const createdKey = (await keyCreateRes.json()) as OrgScopedApiKeyCreateResponse

    // Demote member from owner -> editor in DB; verify returns clamped role: 'editor' (NOT 'creator')
    const membersTable = (memoryDb.member ?? []) as Array<Record<string, unknown>>
    const memberRow = membersTable.find((m) => m.organizationId === orgId && m.userId === ownerId)
    expect(memberRow).toBeDefined()
    if (memberRow) {
      memberRow.role = 'editor'
    }

    const verifyClampedRes = await handleInternalApiKeyVerify(
      new Request('http://localhost/internal/api-key/verify', {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          [INTERNAL_SERVICE_SECRET_HEADER]: serviceSecret,
        },
        body: JSON.stringify({ key: createdKey.key }),
      }),
      auth,
      serviceSecret,
    )
    const clampedBody = (await verifyClampedRes.json()) as InternalApiKeyVerifyResponse
    expect(clampedBody.valid).toBe(true)
    expect(clampedBody.key?.role).toBe('editor')

    // Restore owner role and verify 20 req/min rate limit triggers 429 on custom endpoints
    if (memberRow) {
      memberRow.role = 'owner'
    }
    for (let i = 0; i < 19; i += 1) {
      const res = await handleCreateOrgScopedApiKey(
        new Request(`${TEST_BASE_URL}${API_KEY_CREATE_ORG_SCOPED_PATH}`, {
          method: 'POST',
          headers: {
            'Content-Type': 'application/json',
            Origin: TEST_BASE_URL,
            Cookie: ownerCookie,
            'CF-Connecting-IP': '198.51.100.42',
          },
          body: JSON.stringify({
            name: `Rate Key ${i}`,
            organizationId: orgId,
            scopes: ['scripts:read'],
          }),
        }),
        auth,
      )
      expect(res.status).toBe(200)
    }
    const rateLimitedRes = await handleCreateOrgScopedApiKey(
      new Request(`${TEST_BASE_URL}${API_KEY_CREATE_ORG_SCOPED_PATH}`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          Cookie: ownerCookie,
          'CF-Connecting-IP': '198.51.100.42',
        },
        body: JSON.stringify({
          name: 'Rate Limited Key',
          organizationId: orgId,
          scopes: ['scripts:read'],
        }),
      }),
      auth,
    )
    expect(rateLimitedRes.status).toBe(429)
    expect(rateLimitedRes.headers.get('Retry-After')).toBeTruthy()
    resetCustomEndpointRateLimiter()

    // 2. authEmail rejects CRLF/control chars and invalid email formats on to & from
    expect(() =>
      createResendEmailTransport({
        apiKey: 're_test_header_validation',
        from: 'Evil <sender@usedante.app>\r\nBcc: spy@evil.com',
      }),
    ).toThrow(/control characters|newlines/i)
    expect(() =>
      createResendEmailTransport({
        apiKey: 're_test_header_validation',
        from: 'not-an-email',
      }),
    ).toThrow(/valid email/i)

    const fetchSpy = vi.fn<typeof fetch>()
    const transport = createResendEmailTransport({
      apiKey: 're_test_header_validation',
      fetchImpl: fetchSpy,
    })
    await expect(
      transport.sendMagicLink({
        email: 'victim@usedante.app\r\nBcc: spy@evil.com',
        url: 'https://creators.usedante.app/api/auth/magic-link/verify?token=t1',
        token: 't1',
      }),
    ).rejects.toThrow(/control characters|newlines/i)
    await expect(
      transport.sendMagicLink({
        email: 'not-an-email-address',
        url: 'https://creators.usedante.app/api/auth/magic-link/verify?token=t2',
        token: 't2',
      }),
    ).rejects.toThrow(/valid email/i)
    expect(fetchSpy).not.toHaveBeenCalled()

    // 3. apiProxy exempts /api/v1/billing/webhooks/* from CSRF & cookie-to-JWT exchange
    const jwtResolverSpy = vi.fn(() => 'should-never-be-called-jwt')
    const forwardedWebhookReqs: Array<{ url: string; headers: Headers }> = []
    const webhookRes = await proxyGoApiRequest(
      new Request('https://creators.usedante.app/api/v1/billing/webhooks/stripe', {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          'Sec-Fetch-Site': 'cross-site',
          Origin: 'https://hooks.stripe.com',
          'Stripe-Signature': 't=1700000000,v1=deadbeef',
          Cookie: 'better-auth.session_token=some-session-cookie',
        },
        body: JSON.stringify({ type: 'invoice.paid' }),
      }),
      {
        origin: 'https://api.usedante.app',
        isProd: true,
        resolveSessionJwt: jwtResolverSpy,
        fetchImpl: async (input, init) => {
          forwardedWebhookReqs.push({
            url: String(input),
            headers: new Headers(init?.headers),
          })
          return new Response(JSON.stringify({ received: true }), { status: 200 })
        },
      },
    )
    expect(webhookRes.status).toBe(200)
    expect(jwtResolverSpy).not.toHaveBeenCalled()
    expect(forwardedWebhookReqs).toHaveLength(1)
    expect(forwardedWebhookReqs[0]?.url).toBe('https://api.usedante.app/v1/billing/webhooks/stripe')
    expect(forwardedWebhookReqs[0]?.headers.get('authorization')).toBeNull()
    expect(forwardedWebhookReqs[0]?.headers.get('cookie')).toBeNull()
    expect(forwardedWebhookReqs[0]?.headers.get('stripe-signature')).toBe(
      't=1700000000,v1=deadbeef',
    )

    // 4. WebAuthn client helpers require userVerification: 'required'
    const appSource = readFileSync(join(process.cwd(), 'src/routes/app.tsx'), 'utf8')
    const securitySource = readFileSync(join(process.cwd(), 'src/routes/app.security.tsx'), 'utf8')
    expect(appSource).toContain("userVerification: 'required'")
    expect(securitySource).toContain("userVerification: 'required'")
  })

  it('Round 5 P0-1 & P0-3: propagates approving browser session posture to RFC 8628 device sessions and allows 30 req/min polling on /device/token', async () => {
    const memoryDb: Record<string, unknown[]> = {}
    const auth = createTestAuth({ memoryDb, enableRateLimit: false })

    // 1. Verify /device/token custom rate-limit rule precedes /device/* wildcard rule.
    const customRules = auth.options.rateLimit?.customRules ?? {}
    const ruleKeys = Object.keys(customRules)
    expect(customRules['/device/token']).toEqual({ window: 60, max: 30 })
    expect(customRules['/device/*']).toEqual({ window: 60, max: 10 })
    expect(ruleKeys.indexOf('/device/token')).toBeGreaterThanOrEqual(0)
    expect(ruleKeys.indexOf('/device/token')).toBeLessThan(ruleKeys.indexOf('/device/*'))

    // 2. Sign up a creator, create an organization + team, and elevate browser session posture.
    const signUpRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/sign-up/email`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL },
        body: JSON.stringify({
          name: 'Device Posture Creator',
          email: 'device-posture@usedante.app',
          password: 'SuperSecureStudioPassword!2026',
        }),
      }),
    )
    expect(signUpRes.status).toBe(200)
    const userId = ((await signUpRes.json()) as { user?: { id?: string } }).user?.id ?? ''
    expect(userId).toBeTruthy()
    const browserCookie = extractCookieHeader(signUpRes)

    const createOrgRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/organization/create`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          Cookie: browserCookie,
        },
        body: JSON.stringify({ name: 'Enterprise Device Studio', slug: 'enterprise-device-studio' }),
      }),
    )
    expect(createOrgRes.status).toBe(200)
    const orgBody = (await createOrgRes.json()) as { id?: string }
    const orgId = orgBody.id ?? ''
    expect(orgId).toBeTruthy()

    const ssoProviders = (memoryDb.ssoProvider ?? []) as Array<Record<string, unknown>>
    ssoProviders.push({
      id: 'prov-device-studio',
      providerId: 'okta-device-studio',
      issuer: 'https://device-studio.okta.com',
      domain: 'usedante.app',
      domainVerified: true,
      organizationId: orgId,
      userId,
    })

    const sessionsTable = (memoryDb.session ?? []) as Array<Record<string, unknown>>
    const browserSessionRow = sessionsTable.find((s) => s.userId === userId)
    expect(browserSessionRow).toBeDefined()
    if (browserSessionRow) {
      browserSessionRow.mfaVerified = true
      browserSessionRow.authMethod = 'sso'
      browserSessionRow.ssoProvider = 'okta-device-studio'
      browserSessionRow.activeOrganizationId = orgId
      browserSessionRow.activeTeamId = 'team-broadcast-1'
    }

    // 3. Execute full RFC 8628 flow: request device code -> claim via GET /device -> approve -> redeem token.
    const codeRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/device/code`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL },
        body: JSON.stringify({ client_id: 'dante-macos' }),
      }),
    )
    expect(codeRes.status).toBe(200)
    const codeBody = (await codeRes.json()) as { device_code?: string; user_code?: string }
    expect(codeBody.device_code).toBeTruthy()
    expect(codeBody.user_code).toBeTruthy()

    const verifyRes = await auth.handler(
      new Request(
        `${TEST_BASE_URL}/api/auth/device?user_code=${encodeURIComponent(codeBody.user_code ?? '')}`,
        {
          method: 'GET',
          headers: { Origin: TEST_BASE_URL, Cookie: browserCookie },
        },
      ),
    )
    expect(verifyRes.status).toBe(200)

    const approveRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/device/approve`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          Cookie: browserCookie,
        },
        body: JSON.stringify({ userCode: codeBody.user_code }),
      }),
    )
    expect(approveRes.status).toBe(200)

    const tokenRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/device/token`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL },
        body: JSON.stringify({
          grant_type: 'urn:ietf:params:oauth:grant-type:device_code',
          device_code: codeBody.device_code,
          client_id: 'dante-macos',
        }),
      }),
    )
    expect(tokenRes.status).toBe(200)
    const tokenBody = (await tokenRes.json()) as { access_token?: string }
    const deviceAccessToken = tokenBody.access_token ?? ''
    expect(deviceAccessToken.length).toBeGreaterThan(0)

    // 4. Introspect minted device session via Bearer /api/auth/get-session (exact Go VerifySessionToken path).
    const deviceSessionRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/get-session`, {
        method: 'GET',
        headers: {
          Accept: 'application/json',
          Authorization: `Bearer ${deviceAccessToken}`,
        },
      }),
    )
    expect(deviceSessionRes.status).toBe(200)
    const deviceSessionBody = (await deviceSessionRes.json()) as {
      session?: Record<string, unknown>
      user?: { id?: string }
    }
    expect(deviceSessionBody.user?.id).toBe(userId)
    expect(deviceSessionBody.session?.mfaVerified).toBe(true)
    expect(deviceSessionBody.session?.authMethod).toBe('sso')
    expect(deviceSessionBody.session?.ssoProvider).toBe('okta-device-studio')
    expect(deviceSessionBody.session?.activeOrganizationId).toBe(orgId)
    expect(deviceSessionBody.session?.activeTeamId).toBe('team-broadcast-1')

    // 5. Verify second approval from a downgraded personal email session does NOT inherit stale SSO/MFA/org posture.
    if (browserSessionRow) {
      browserSessionRow.mfaVerified = false
      browserSessionRow.authMethod = 'email'
      browserSessionRow.ssoProvider = null
      browserSessionRow.activeOrganizationId = null
      browserSessionRow.activeTeamId = null
    }
    const codeRes2 = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/device/code`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL },
        body: JSON.stringify({ client_id: 'dante-ios' }),
      }),
    )
    expect(codeRes2.status).toBe(200)
    const codeBody2 = (await codeRes2.json()) as { device_code?: string; user_code?: string }
    await auth.handler(
      new Request(
        `${TEST_BASE_URL}/api/auth/device?user_code=${encodeURIComponent(codeBody2.user_code ?? '')}`,
        { method: 'GET', headers: { Origin: TEST_BASE_URL, Cookie: browserCookie } },
      ),
    )
    const approveRes2 = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/device/approve`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          Cookie: browserCookie,
        },
        body: JSON.stringify({ userCode: codeBody2.user_code }),
      }),
    )
    expect(approveRes2.status).toBe(200)
    const tokenRes2 = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/device/token`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL },
        body: JSON.stringify({
          grant_type: 'urn:ietf:params:oauth:grant-type:device_code',
          device_code: codeBody2.device_code,
          client_id: 'dante-ios',
        }),
      }),
    )
    expect(tokenRes2.status).toBe(200)
    const deviceAccessToken2 = ((await tokenRes2.json()) as { access_token?: string }).access_token ?? ''
    const deviceSessionRes2 = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/get-session`, {
        method: 'GET',
        headers: {
          Accept: 'application/json',
          Authorization: `Bearer ${deviceAccessToken2}`,
        },
      }),
    )
    expect(deviceSessionRes2.status).toBe(200)
    const deviceSessionBody2 = (await deviceSessionRes2.json()) as {
      session?: Record<string, unknown>
    }
    expect(deviceSessionBody2.session?.mfaVerified).toBe(false)
    expect(deviceSessionBody2.session?.authMethod).toBe('email')
    expect(deviceSessionBody2.session?.ssoProvider ?? null).toBeNull()
    expect(deviceSessionBody2.session?.activeOrganizationId ?? null).toBeNull()

    // 6. P0-3: Live sliding rate limit on /device/token allows >10 polls/min (30/min) before 429.
    const rateLimitedAuth = createTestAuth({ enableRateLimit: true })
    const rlCodeRes = await rateLimitedAuth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/device/code`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          'CF-Connecting-IP': '203.0.113.88',
        },
        body: JSON.stringify({ client_id: 'dante-macos' }),
      }),
    )
    expect(rlCodeRes.status).toBe(200)
    const rlDeviceCode = ((await rlCodeRes.json()) as { device_code?: string }).device_code ?? ''
    expect(rlDeviceCode).toBeTruthy()

    for (let i = 0; i < 30; i += 1) {
      const pollRes = await rateLimitedAuth.handler(
        new Request(`${TEST_BASE_URL}/api/auth/device/token`, {
          method: 'POST',
          headers: {
            'Content-Type': 'application/json',
            Origin: TEST_BASE_URL,
            'CF-Connecting-IP': '203.0.113.88',
          },
          body: JSON.stringify({
            grant_type: 'urn:ietf:params:oauth:grant-type:device_code',
            device_code: rlDeviceCode,
            client_id: 'dante-macos',
          }),
        }),
      )
      expect(pollRes.status).not.toBe(429)
    }

    const thirtyFirstPoll = await rateLimitedAuth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/device/token`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          'CF-Connecting-IP': '203.0.113.88',
        },
        body: JSON.stringify({
          grant_type: 'urn:ietf:params:oauth:grant-type:device_code',
          device_code: rlDeviceCode,
          client_id: 'dante-macos',
        }),
      }),
    )
    expect(thirtyFirstPoll.status).toBe(429)
  })

  it('Round 6B P0-1: downgrades cross-org SSO on /organization/set-active, /get-session (opaque Bearer), /token (JWT), and /device/token', async () => {
    const memoryDb: Record<string, unknown[]> = {}
    const auth = createTestAuth({ memoryDb })

    const signUpRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/sign-up/email`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL },
        body: JSON.stringify({
          name: 'Cross Org Attacker',
          email: 'cross-org-sso@studio-a.com',
          password: 'SuperSecureStudioPassword!2026',
        }),
      }),
    )
    expect(signUpRes.status).toBe(200)
    const signUpBody = (await signUpRes.json()) as {
      token?: string
      user?: { id?: string }
    }
    const userId = signUpBody.user?.id ?? ''
    const opaqueSessionToken = signUpBody.token ?? ''
    const cookie = extractCookieHeader(signUpRes)
    expect(userId).toBeTruthy()
    expect(opaqueSessionToken).toBeTruthy()

    const createOrg = async (name: string, slug: string) => {
      const res = await auth.handler(
        new Request(`${TEST_BASE_URL}/api/auth/organization/create`, {
          method: 'POST',
          headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL, Cookie: cookie },
          body: JSON.stringify({ name, slug }),
        }),
      )
      expect(res.status).toBe(200)
      return ((await res.json()) as { id?: string }).id ?? ''
    }

    const orgAId = await createOrg('SSO Org A', 'r6b-org-a')
    const orgBId = await createOrg('SSO Enforced Org B', 'r6b-org-b')

    const ssoProviders = (memoryDb.ssoProvider ?? []) as Array<Record<string, unknown>>
    ssoProviders.push(
      {
        id: 'r6b-prov-a',
        providerId: 'okta-r6b-org-a',
        issuer: 'https://r6b-a.okta.com',
        domain: 'studio-a.com',
        domainVerified: true,
        organizationId: orgAId,
        userId,
      },
      {
        id: 'r6b-prov-b-unverified',
        providerId: 'okta-r6b-org-b-unverified',
        issuer: 'https://r6b-b.okta.com',
        domain: 'studio-b.com',
        domainVerified: false,
        organizationId: orgBId,
        userId,
      },
    )

    const sessionsTable = (memoryDb.session ?? []) as Array<Record<string, unknown>>
    const sessionRow = sessionsTable.find((s) => s.userId === userId)
    expect(sessionRow).toBeDefined()
    if (sessionRow) {
      sessionRow.authMethod = 'sso'
      sessionRow.ssoProvider = 'okta-r6b-org-a'
      sessionRow.activeOrganizationId = orgAId
    }

    const introspectOpaqueBearer = async (bearerToken: string) => {
      const res = await auth.handler(
        new Request(`${TEST_BASE_URL}/api/auth/get-session`, {
          method: 'GET',
          headers: {
            Accept: 'application/json',
            Authorization: `Bearer ${bearerToken}`,
          },
        }),
      )
      expect(res.status).toBe(200)
      return (await res.json()) as { session?: Record<string, unknown>; user?: { id?: string } }
    }

    const decodeJwt = async () => {
      const res = await auth.handler(
        new Request(`${TEST_BASE_URL}/api/auth/token`, {
          method: 'GET',
          headers: { Origin: TEST_BASE_URL, Cookie: cookie },
        }),
      )
      expect(res.status).toBe(200)
      const token = ((await res.json()) as { token?: string }).token ?? ''
      return JSON.parse(
        Buffer.from(token.split('.')[1] ?? '', 'base64url').toString('utf8'),
      ) as Record<string, unknown>
    }

    // 1. While active in Org A with Org A's verified SSO provider, BOTH opaque /get-session and JWT report sso.
    const orgASession = await introspectOpaqueBearer(opaqueSessionToken)
    expect(orgASession.session?.activeOrganizationId).toBe(orgAId)
    expect(orgASession.session?.authMethod).toBe('sso')
    expect(orgASession.session?.ssoProvider).toBe('okta-r6b-org-a')

    const orgAJwt = await decodeJwt()
    expect(orgAJwt.org_id).toBe(orgAId)
    expect(orgAJwt.auth_method).toBe('sso')
    expect(orgAJwt.sso_provider).toBe('okta-r6b-org-a')

    // 2. Attacker switches active organization to Org B -> persisted session is immediately downgraded,
    //    so BOTH opaque Bearer /api/auth/get-session AND /api/auth/token return external_sso + null/undefined ssoProvider!
    const switchRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/organization/set-active`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL, Cookie: cookie },
        body: JSON.stringify({ organizationId: orgBId }),
      }),
    )
    expect(switchRes.status).toBe(200)

    expect(sessionRow?.activeOrganizationId).toBe(orgBId)
    expect(sessionRow?.authMethod).toBe('external_sso')
    expect(sessionRow?.ssoProvider).toBeNull()

    const orgBSession = await introspectOpaqueBearer(opaqueSessionToken)
    expect(orgBSession.session?.activeOrganizationId).toBe(orgBId)
    expect(orgBSession.session?.authMethod).toBe('external_sso')
    expect(orgBSession.session?.ssoProvider).toBeNull()

    const orgBJwt = await decodeJwt()
    expect(orgBJwt.org_id).toBe(orgBId)
    expect(orgBJwt.auth_method).toBe('external_sso')
    expect(orgBJwt.sso_provider).toBeUndefined()

    // 3. Defense-in-depth on /get-session: even if a DB row holds stale cross-org or unverified
    //    SSO posture directly, /get-session MUST downgrade the returned payload.
    if (sessionRow) {
      sessionRow.authMethod = 'sso'
      sessionRow.ssoProvider = 'okta-r6b-org-b-unverified'
      sessionRow.activeOrganizationId = orgBId
    }
    const unverifiedSession = await introspectOpaqueBearer(opaqueSessionToken)
    expect(unverifiedSession.session?.authMethod).toBe('external_sso')
    expect(unverifiedSession.session?.ssoProvider).toBeNull()

    // 4. Defense-in-depth on /device/token: approving from a session whose SSO provider is NOT
    //    verified for the active org MUST downgrade the minted device session to external_sso.
    const devCodeRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/device/code`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL },
        body: JSON.stringify({ client_id: 'dante-cli' }),
      }),
    )
    expect(devCodeRes.status).toBe(200)
    const devCodeBody = (await devCodeRes.json()) as { device_code?: string; user_code?: string }
    await auth.handler(
      new Request(
        `${TEST_BASE_URL}/api/auth/device?user_code=${encodeURIComponent(devCodeBody.user_code ?? '')}`,
        { method: 'GET', headers: { Origin: TEST_BASE_URL, Cookie: cookie } },
      ),
    )
    const devApproveRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/device/approve`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL, Cookie: cookie },
        body: JSON.stringify({ userCode: devCodeBody.user_code }),
      }),
    )
    expect(devApproveRes.status).toBe(200)
    const devTokenRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/device/token`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL },
        body: JSON.stringify({
          grant_type: 'urn:ietf:params:oauth:grant-type:device_code',
          device_code: devCodeBody.device_code,
          client_id: 'dante-cli',
        }),
      }),
    )
    expect(devTokenRes.status).toBe(200)
    const devToken = ((await devTokenRes.json()) as { access_token?: string }).access_token ?? ''
    const devSession = await introspectOpaqueBearer(devToken)
    expect(devSession.session?.activeOrganizationId).toBe(orgBId)
    expect(devSession.session?.authMethod).toBe('external_sso')
    expect(devSession.session?.ssoProvider).toBeNull()
  })

  it('Round 6B P1-1: propagates RFC 8628 device approval posture across independent replicas via DB verification table and consumes atomically', async () => {
    const sharedMemoryDb: Record<string, unknown[]> = {}
    const replicaA = createTestAuth({ memoryDb: sharedMemoryDb })
    const replicaB = createTestAuth({ memoryDb: sharedMemoryDb })

    // 1. User signs up, creates an org, and establishes verified SSO + MFA posture on Replica A.
    const signUpRes = await replicaA.handler(
      new Request(`${TEST_BASE_URL}/api/auth/sign-up/email`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL },
        body: JSON.stringify({
          name: 'Multi Replica Creator',
          email: 'multi-replica@studio-sync.com',
          password: 'SuperSecureStudioPassword!2026',
        }),
      }),
    )
    expect(signUpRes.status).toBe(200)
    const userId = ((await signUpRes.json()) as { user?: { id?: string } }).user?.id ?? ''
    const browserCookie = extractCookieHeader(signUpRes)

    const createOrgRes = await replicaA.handler(
      new Request(`${TEST_BASE_URL}/api/auth/organization/create`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          Cookie: browserCookie,
        },
        body: JSON.stringify({ name: 'Multi Replica Studio', slug: 'multi-replica-studio' }),
      }),
    )
    expect(createOrgRes.status).toBe(200)
    const orgId = ((await createOrgRes.json()) as { id?: string }).id ?? ''

    const ssoProviders = (sharedMemoryDb.ssoProvider ?? []) as Array<Record<string, unknown>>
    ssoProviders.push({
      id: 'prov-multi-replica',
      providerId: 'okta-multi-replica',
      issuer: 'https://sync.okta.com',
      domain: 'studio-sync.com',
      domainVerified: true,
      organizationId: orgId,
      userId,
    })

    const sessionsTable = (sharedMemoryDb.session ?? []) as Array<Record<string, unknown>>
    const browserSessionRow = sessionsTable.find((s) => s.userId === userId)
    expect(browserSessionRow).toBeDefined()
    if (browserSessionRow) {
      browserSessionRow.mfaVerified = true
      browserSessionRow.authMethod = 'sso'
      browserSessionRow.ssoProvider = 'okta-multi-replica'
      browserSessionRow.activeOrganizationId = orgId
      browserSessionRow.activeTeamId = 'team-replica-7'
    }

    // 2. Replica A issues device code and approves it -> persists posture in shared `verification` table.
    const codeRes = await replicaA.handler(
      new Request(`${TEST_BASE_URL}/api/auth/device/code`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL },
        body: JSON.stringify({ client_id: 'dante-macos' }),
      }),
    )
    expect(codeRes.status).toBe(200)
    const codeBody = (await codeRes.json()) as { device_code?: string; user_code?: string }
    expect(codeBody.device_code).toBeTruthy()
    expect(codeBody.user_code).toBeTruthy()

    const verifyRes = await replicaA.handler(
      new Request(
        `${TEST_BASE_URL}/api/auth/device?user_code=${encodeURIComponent(codeBody.user_code ?? '')}`,
        { method: 'GET', headers: { Origin: TEST_BASE_URL, Cookie: browserCookie } },
      ),
    )
    expect(verifyRes.status).toBe(200)

    const approveRes = await replicaA.handler(
      new Request(`${TEST_BASE_URL}/api/auth/device/approve`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: TEST_BASE_URL,
          Cookie: browserCookie,
        },
        body: JSON.stringify({ userCode: codeBody.user_code }),
      }),
    )
    expect(approveRes.status).toBe(200)

    const expectedIdentifier = `device-posture:${codeBody.device_code}`
    const verificationsBefore = (sharedMemoryDb.verification ?? []) as Array<
      Record<string, unknown>
    >
    expect(verificationsBefore.some((row) => row.identifier === expectedIdentifier)).toBe(true)

    // 3. Replica B (completely separate createDanteAuth instance!) redeems `/device/token`
    //    and verifies posture propagated cleanly and verification row was atomically consumed.
    const tokenRes = await replicaB.handler(
      new Request(`${TEST_BASE_URL}/api/auth/device/token`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL },
        body: JSON.stringify({
          grant_type: 'urn:ietf:params:oauth:grant-type:device_code',
          device_code: codeBody.device_code,
          client_id: 'dante-macos',
        }),
      }),
    )
    expect(tokenRes.status).toBe(200)
    const deviceAccessToken =
      ((await tokenRes.json()) as { access_token?: string }).access_token ?? ''
    expect(deviceAccessToken).toBeTruthy()

    const verificationsAfter = (sharedMemoryDb.verification ?? []) as Array<Record<string, unknown>>
    expect(verificationsAfter.some((row) => row.identifier === expectedIdentifier)).toBe(false)

    const deviceSessionRes = await replicaB.handler(
      new Request(`${TEST_BASE_URL}/api/auth/get-session`, {
        method: 'GET',
        headers: {
          Accept: 'application/json',
          Authorization: `Bearer ${deviceAccessToken}`,
        },
      }),
    )
    expect(deviceSessionRes.status).toBe(200)
    const deviceSessionBody = (await deviceSessionRes.json()) as {
      session?: Record<string, unknown>
      user?: { id?: string }
    }
    expect(deviceSessionBody.user?.id).toBe(userId)
    expect(deviceSessionBody.session?.mfaVerified).toBe(true)
    expect(deviceSessionBody.session?.authMethod).toBe('sso')
    expect(deviceSessionBody.session?.ssoProvider).toBe('okta-multi-replica')
    expect(deviceSessionBody.session?.activeOrganizationId).toBe(orgId)
    expect(deviceSessionBody.session?.activeTeamId).toBe('team-replica-7')
  })

  it('Round 6B P0-3: runBetterAuthMigrations acquires/releases PostgreSQL advisory lock and destroys client on unlock failure', async () => {
    const auth = createTestAuth()

    // 1. Happy path: acquires advisory lock, runs migrations, unlocks, and releases client cleanly.
    const queries: string[] = []
    const releaseCalls: Array<Error | boolean | undefined> = []
    const runMigrationsSpy = vi.fn(async () => {})
    const mockClient: AdvisoryLockClient = {
      query: async (sql: string) => {
        queries.push(sql)
      },
      release: (destroy?: Error | boolean) => {
        releaseCalls.push(destroy)
      },
    }
    const mockPool: AdvisoryLockPool = {
      connect: async () => mockClient,
    }

    const summary = await runBetterAuthMigrations(auth, mockPool, async () => ({
      toBeCreated: [
        { table: 'user', fields: { email: { type: 'string' } } },
        { table: 'session', fields: { token: { type: 'string' } } },
      ],
      toBeAdded: [
        { table: 'session', fields: { mfaVerified: { type: 'boolean' }, authMethod: { type: 'string' } } },
      ],
      toBeAddedIndexes: [{ table: 'session', name: 'session_token_idx' }],
      runMigrations: runMigrationsSpy,
    }))

    expect(runMigrationsSpy).toHaveBeenCalledTimes(1)
    expect(summary).toEqual({
      tablesCreated: 2,
      columnsAdded: 2,
      indexesAdded: 1,
      lockAcquired: true,
    })
    expect(queries).toEqual([
      "SELECT pg_advisory_lock(hashtext('dante:better-auth:migrate'))",
      "SELECT pg_advisory_unlock(hashtext('dante:better-auth:migrate'))",
    ])
    expect(releaseCalls).toEqual([false])

    // 2. Unlock failure: forces client.release(true) so Postgres destroys the connection & drops the session lock.
    const unlockFailReleases: Array<Error | boolean | undefined> = []
    const unlockFailPool: AdvisoryLockPool = {
      connect: async () => ({
        query: async (sql: string) => {
          if (sql.includes('pg_advisory_unlock')) {
            throw new Error('connection terminated during unlock')
          }
        },
        release: (destroy?: Error | boolean) => {
          unlockFailReleases.push(destroy)
        },
      }),
    }

    const unlockFailSummary = await runBetterAuthMigrations(auth, unlockFailPool, async () => ({
      toBeCreated: [],
      toBeAdded: [],
      toBeAddedIndexes: [],
      runMigrations: async () => {},
    }))
    expect(unlockFailSummary.lockAcquired).toBe(true)
    expect(unlockFailReleases).toEqual([true])

    // 3. Migration failure: still unlocks and releases client before rethrowing.
    const errorQueries: string[] = []
    const errorReleases: Array<Error | boolean | undefined> = []
    const errorPool: AdvisoryLockPool = {
      connect: async () => ({
        query: async (sql: string) => {
          errorQueries.push(sql)
        },
        release: (destroy?: Error | boolean) => {
          errorReleases.push(destroy)
        },
      }),
    }

    await expect(
      runBetterAuthMigrations(auth, errorPool, async () => ({
        toBeCreated: [],
        toBeAdded: [],
        runMigrations: async () => {
          throw new Error('ddl syntax error')
        },
      })),
    ).rejects.toThrow(/ddl syntax error/)
    expect(errorQueries).toEqual([
      "SELECT pg_advisory_lock(hashtext('dante:better-auth:migrate'))",
      "SELECT pg_advisory_unlock(hashtext('dante:better-auth:migrate'))",
    ])
    expect(errorReleases).toEqual([false])
  })

  it('Round 6B P2: /verify-email verifies email without leaving an active session for a 2FA-enabled user and web/.dockerignore excludes sensitive/build paths', async () => {
    const memoryDb: Record<string, unknown[]> = {}
    const verificationEmails: VerificationEmailPayload[] = []
    const auth = createTestAuth({
      memoryDb,
      sendVerificationOnSignUp: true,
      emailTransport: {
        sendVerificationEmail: (payload) => {
          verificationEmails.push(payload)
        },
      },
    })

    const signUpRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/sign-up/email`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Origin: TEST_BASE_URL },
        body: JSON.stringify({
          name: '2FA Email Verify User',
          email: 'verify-2fa@usedante.app',
          password: 'SuperSecureStudioPassword!2026',
        }),
      }),
    )
    expect(signUpRes.status).toBe(200)
    const userId = ((await signUpRes.json()) as { user?: { id?: string } }).user?.id ?? ''
    expect(userId).toBeTruthy()
    expect(verificationEmails).toHaveLength(1)
    const verifyToken = verificationEmails[0]?.token ?? ''
    expect(verifyToken).toBeTruthy()

    // Enable 2FA on the user and clear all existing sessions before hitting /verify-email.
    const usersTable = (memoryDb.user ?? []) as Array<Record<string, unknown>>
    const userRow = usersTable.find((u) => u.id === userId)
    expect(userRow).toBeDefined()
    if (userRow) {
      userRow.twoFactorEnabled = true
      userRow.emailVerified = false
    }
    const sessionsTable = (memoryDb.session ?? []) as Array<Record<string, unknown>>
    sessionsTable.length = 0

    const verifyRes = await auth.handler(
      new Request(
        `${TEST_BASE_URL}/api/auth/verify-email?token=${encodeURIComponent(verifyToken)}`,
        {
          method: 'GET',
          headers: { Origin: TEST_BASE_URL },
        },
      ),
    )
    expect(verifyRes.status).toBe(200)

    // Email MUST now be verified, while ZERO active sessions exist in the DB!
    expect(userRow?.emailVerified).toBe(true)
    expect(memoryDb.session ?? []).toHaveLength(0)

    // Replaying any Set-Cookie from /verify-email MUST NOT yield an active session.
    const verifyCookies = extractCookieHeader(verifyRes)
    const getSessionRes = await auth.handler(
      new Request(`${TEST_BASE_URL}/api/auth/get-session`, {
        method: 'GET',
        headers: {
          Origin: TEST_BASE_URL,
          ...(verifyCookies ? { Cookie: verifyCookies } : {}),
        },
      }),
    )
    expect(getSessionRes.status).toBe(200)
    const sessionAfterVerify = await getSessionRes.json()
    expect(sessionAfterVerify).toBeNull()

    // Verify web/.dockerignore exists and excludes required build/secret paths.
    const dockerignore = readFileSync(join(process.cwd(), '.dockerignore'), 'utf8')
    for (const pattern of ['.git', 'node_modules', 'dist', '.env*', '.dev.vars', 'tests']) {
      expect(dockerignore.split(/\r?\n/).map((line) => line.trim())).toContain(pattern)
    }
  })
})
