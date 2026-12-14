import { apiKeyClient } from '@better-auth/api-key/client'
import { passkeyClient } from '@better-auth/passkey/client'
import { ssoClient } from '@better-auth/sso/client'
import {
  adminClient,
  deviceAuthorizationClient,
  emailOTPClient,
  jwtClient,
  lastLoginMethodClient,
  magicLinkClient,
  multiSessionClient,
  oneTimeTokenClient,
  organizationClient,
  twoFactorClient,
} from 'better-auth/client/plugins'
import { createAuthClient } from 'better-auth/react'
import { danteAccessControl, danteRoles } from './authPermissions'

export const AUTH_CLIENT_PLUGIN_IDS = [
  'magic-link',
  'email-otp',
  'two-factor',
  'passkey',
  'organization',
  'sso-client',
  'api-key',
  'device-authorization-client',
  'multi-session',
  'admin-client',
  'one-time-token',
  'last-login-method',
  'jwt-client',
] as const

export interface DanteAuthClientOptions {
  baseURL?: string
  twoFactorPage?: string
}

function resolveDefaultClientBaseUrl(): string {
  if (typeof window !== 'undefined' && window.location?.origin) {
    return window.location.origin
  }
  return 'https://creators.usedante.app'
}

/**
 * Browser-safe Better Auth React client with all Dante Studio & Enterprise
 * client plugins enabled. Strictly decoupled from `src/server/` per ADR-003.
 */
export function createDanteAuthClient(options?: DanteAuthClientOptions) {
  const baseURL = options?.baseURL ?? resolveDefaultClientBaseUrl()
  const twoFactorPage = options?.twoFactorPage ?? '/app/security#two-factor'

  return createAuthClient({
    baseURL,
    basePath: '/api/auth',
    plugins: [
      magicLinkClient(),
      emailOTPClient(),
      twoFactorClient({
        onTwoFactorRedirect: () => {
          if (typeof window !== 'undefined') {
            window.location.assign(twoFactorPage)
          }
        },
      }),
      passkeyClient(),
      organizationClient({
        ac: danteAccessControl,
        roles: danteRoles,
        teams: { enabled: true },
      }),
      ssoClient({
        domainVerification: { enabled: true },
      }),
      apiKeyClient(),
      deviceAuthorizationClient(),
      multiSessionClient(),
      adminClient(),
      oneTimeTokenClient(),
      lastLoginMethodClient({
        cookieName: 'dante.last_login_method',
      }),
      jwtClient(),
    ],
  })
}

export type DanteAuthClient = ReturnType<typeof createDanteAuthClient>

export const authClient = createDanteAuthClient()

export const { useSession, signIn, signUp, signOut } = authClient
