import {
  createFileRoute,
  Link,
  Outlet,
  useRouterState,
} from '@tanstack/react-router'
import { useCallback, useEffect, useMemo, useRef, useState } from 'react'
import {
  type AuthSessionState,
  appUi,
  type OrganizationSummary,
  StudioAppContext,
  type StudioAppContextValue,
} from '../components/studioAppContext'

export type {
  AuthSessionMeta,
  AuthSessionState,
  AuthUser,
  OrganizationSummary,
  StudioAppContextValue,
} from '../components/studioAppContext'
export { appUi, useStudioAppContext } from '../components/studioAppContext'

type SignInMode = 'password' | 'magic' | 'otp' | 'sso'

interface JsonRecord {
  [key: string]: unknown
}

const AUTH_REDIRECT_CTRL_RE = /[\u0000-\u0020\u007f]/

/**
 * Validates auth redirect URLs before `window.location.assign` to block
 * `javascript:`, `data:`, `vbscript:`, protocol-relative `//`, and non-HTTPS schemes.
 */
export function isSafeAuthRedirectUrl(raw: string): boolean {
  const trimmed = raw.trim()
  if (!trimmed || AUTH_REDIRECT_CTRL_RE.test(trimmed) || trimmed.includes('\\')) {
    return false
  }
  if (trimmed.startsWith('/')) {
    if (trimmed.startsWith('//')) {
      return false
    }
    try {
      const resolved = new URL(trimmed, 'https://creators.usedante.app')
      return resolved.origin === 'https://creators.usedante.app'
    } catch {
      return false
    }
  }
  try {
    const parsed = new URL(trimmed)
    return parsed.protocol === 'https:' && !parsed.username && !parsed.password
  } catch {
    return false
  }
}

function asRecord(value: unknown): JsonRecord | null {
  return typeof value === 'object' && value !== null && !Array.isArray(value)
    ? (value as JsonRecord)
    : null
}

function extractMessage(payload: unknown, fallback: string): string {
  const rec = asRecord(payload)
  if (!rec) return fallback
  if (typeof rec.message === 'string' && rec.message.trim()) return rec.message
  const errObj = asRecord(rec.error)
  if (errObj && typeof errObj.message === 'string' && errObj.message.trim()) {
    return errObj.message
  }
  if (typeof rec.error === 'string' && rec.error.trim()) return rec.error
  return fallback
}

function parseSessionPayload(payload: unknown): AuthSessionState | null {
  const rec = asRecord(payload)
  if (!rec) return null
  const userRec = asRecord(rec.user)
  const sessionRec = asRecord(rec.session)
  if (!userRec || typeof userRec.id !== 'string' || typeof userRec.email !== 'string') {
    return null
  }
  return {
    user: {
      id: userRec.id,
      email: userRec.email,
      name: typeof userRec.name === 'string' ? userRec.name : userRec.email,
      image: typeof userRec.image === 'string' ? userRec.image : null,
      emailVerified:
        typeof userRec.emailVerified === 'boolean' ? userRec.emailVerified : undefined,
      twoFactorEnabled: Boolean(userRec.twoFactorEnabled),
    },
    session: {
      id: typeof sessionRec?.id === 'string' ? sessionRec.id : 'active',
      activeOrganizationId:
        typeof sessionRec?.activeOrganizationId === 'string'
          ? sessionRec.activeOrganizationId
          : null,
      activeTeamId:
        typeof sessionRec?.activeTeamId === 'string' ? sessionRec.activeTeamId : null,
      expiresAt: typeof sessionRec?.expiresAt === 'string' ? sessionRec.expiresAt : null,
      ipAddress: typeof sessionRec?.ipAddress === 'string' ? sessionRec.ipAddress : null,
      userAgent: typeof sessionRec?.userAgent === 'string' ? sessionRec.userAgent : null,
    },
  }
}

function parseOrganizations(payload: unknown): OrganizationSummary[] {
  const list = Array.isArray(payload)
    ? payload
    : Array.isArray(asRecord(payload)?.organizations)
      ? (asRecord(payload)?.organizations as unknown[])
      : Array.isArray(asRecord(payload)?.data)
        ? (asRecord(payload)?.data as unknown[])
        : []
  const orgs: OrganizationSummary[] = []
  for (const item of list) {
    const rec = asRecord(item)
    if (!rec || typeof rec.id !== 'string' || typeof rec.name !== 'string') continue
    orgs.push({
      id: rec.id,
      name: rec.name,
      slug: typeof rec.slug === 'string' ? rec.slug : rec.id,
      role: typeof rec.role === 'string' ? rec.role : undefined,
      seatLimit: typeof rec.seatLimit === 'number' ? rec.seatLimit : undefined,
      memberCount: typeof rec.memberCount === 'number' ? rec.memberCount : undefined,
    })
  }
  return orgs
}

function base64UrlToBuffer(value: string): ArrayBuffer {
  const normalized = value.replace(/-/g, '+').replace(/_/g, '/')
  const padded = normalized.padEnd(Math.ceil(normalized.length / 4) * 4, '=')
  const binary = atob(padded)
  const bytes = new Uint8Array(binary.length)
  for (let i = 0; i < binary.length; i += 1) {
    bytes[i] = binary.charCodeAt(i)
  }
  return bytes.buffer
}

function bufferToBase64Url(buffer: ArrayBuffer): string {
  const bytes = new Uint8Array(buffer)
  let binary = ''
  for (const byte of bytes) {
    binary += String.fromCharCode(byte)
  }
  return btoa(binary).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '')
}

export const Route = createFileRoute('/app')({
  head: () => ({
    meta: [
      { title: 'Dante Studio Workspace — Dante for Creators' },
      { name: 'robots', content: 'noindex, nofollow' },
    ],
  }),
  component: StudioAppShell,
})

const NAV_ITEMS: Array<{ to: string; label: string; exact?: boolean }> = [
  { to: '/app', label: 'Overview', exact: true },
  { to: '/app/studio', label: 'Scripts Studio' },
  { to: '/app/org', label: 'Organization & SSO' },
  { to: '/app/security', label: 'Security & NDA' },
  { to: '/app/billing', label: 'Billing & AI Quotas' },
]

function StudioAppShell() {
  const pathname = useRouterState({ select: (s) => s.location.pathname })
  const [loading, setLoading] = useState(true)
  const [session, setSession] = useState<AuthSessionState | null>(null)
  const [organizations, setOrganizations] = useState<OrganizationSummary[]>([])
  const [activeOrgId, setActiveOrgId] = useState<string | null>(null)
  const [newOrgName, setNewOrgName] = useState('')
  const [showNewOrg, setShowNewOrg] = useState(false)
  const [shellStatus, setShellStatus] = useState<string | null>(null)
  const [verificationBusy, setVerificationBusy] = useState(false)
  const [verificationNotice, setVerificationNotice] = useState<string | null>(null)

  // Sign-in & onboarding form state
  const [signInMode, setSignInMode] = useState<SignInMode>('password')
  const [isSignUp, setIsSignUp] = useState(false)
  const [forgotPassword, setForgotPassword] = useState(false)
  const [displayName, setDisplayName] = useState('')
  const [email, setEmail] = useState('')
  const [password, setPassword] = useState('')
  const [totpCode, setTotpCode] = useState('')
  const [needsTotp, setNeedsTotp] = useState(false)
  const [useBackupCode, setUseBackupCode] = useState(false)
  const [trustDevice, setTrustDevice] = useState(false)
  const [otpCode, setOtpCode] = useState('')
  const [otpSent, setOtpSent] = useState(false)
  const [ssoDomain, setSsoDomain] = useState('')
  const [authBusy, setAuthBusy] = useState(false)
  const [authMessage, setAuthMessage] = useState<string | null>(null)
  const [authError, setAuthError] = useState<string | null>(null)

  const sessionEpochRef = useRef(0)

  const refreshSession = useCallback(async () => {
    const epoch = ++sessionEpochRef.current
    try {
      const res = await fetch('/api/auth/get-session', {
        credentials: 'include',
        cache: 'no-store',
      })
      if (epoch !== sessionEpochRef.current) return
      const payload: unknown = await res.json().catch(() => null)
      if (epoch !== sessionEpochRef.current) return
      const parsed = res.ok ? parseSessionPayload(payload) : null
      setSession(parsed)

      if (parsed) {
        const orgRes = await fetch('/api/auth/organization/list', {
          credentials: 'include',
          cache: 'no-store',
        }).catch(() => null)
        if (epoch !== sessionEpochRef.current) return
        if (orgRes?.ok) {
          const orgPayload: unknown = await orgRes.json().catch(() => [])
          if (epoch !== sessionEpochRef.current) return
          const list = parseOrganizations(orgPayload)
          setOrganizations(list)

          let resolvedOrgId: string | null = parsed.session.activeOrganizationId ?? null
          if (resolvedOrgId == null && list.length > 0 && list[0]) {
            const firstOrgId = list[0].id
            const activateRes = await fetch('/api/auth/organization/set-active', {
              method: 'POST',
              credentials: 'include',
              headers: { 'Content-Type': 'application/json' },
              body: JSON.stringify({ organizationId: firstOrgId }),
            }).catch(() => null)
            if (epoch !== sessionEpochRef.current) return
            if (activateRes?.ok) {
              resolvedOrgId = firstOrgId
              setSession((prev) =>
                prev
                  ? {
                      ...prev,
                      session: {
                        ...prev.session,
                        activeOrganizationId: firstOrgId,
                      },
                    }
                  : prev,
              )
            }
          }
          setActiveOrgId(resolvedOrgId)
        }
      } else {
        setOrganizations([])
        setActiveOrgId(null)
      }
    } catch {
      if (epoch !== sessionEpochRef.current) return
      setSession(null)
    } finally {
      if (epoch === sessionEpochRef.current) {
        setLoading(false)
      }
    }
  }, [])

  useEffect(() => {
    void refreshSession()
  }, [refreshSession])

  const switchOrganization = useCallback(async (orgId: string) => {
    setShellStatus(null)
    try {
      const res = await fetch('/api/auth/organization/set-active', {
        method: 'POST',
        credentials: 'include',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ organizationId: orgId }),
      })
      if (res.ok) {
        setShellStatus('Active organization updated.')
        await refreshSession()
      } else {
        const err: unknown = await res.json().catch(() => null)
        setShellStatus(extractMessage(err, 'Could not switch organization.'))
      }
    } catch {
      setShellStatus('Network error while switching organization.')
    }
  }, [refreshSession])

  const handleCreateOrg = async (event: React.FormEvent) => {
    event.preventDefault()
    const trimmed = newOrgName.trim()
    if (!trimmed) return
    const slug = trimmed
      .toLowerCase()
      .replace(/[^a-z0-9]+/g, '-')
      .replace(/^-|-$/g, '')
    try {
      const res = await fetch('/api/auth/organization/create', {
        method: 'POST',
        credentials: 'include',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ name: trimmed, slug: slug || 'studio-org' }),
      })
      if (res.ok) {
        setNewOrgName('')
        setShowNewOrg(false)
        setShellStatus(`Organization "${trimmed}" created.`)
        await refreshSession()
      } else {
        const err: unknown = await res.json().catch(() => null)
        setShellStatus(extractMessage(err, 'Unable to create organization.'))
      }
    } catch {
      setShellStatus('Network error while creating organization.')
    }
  }

  const signOut = useCallback(async () => {
    sessionEpochRef.current += 1
    setSession(null)
    setOrganizations([])
    setActiveOrgId(null)
    setVerificationNotice(null)
    await fetch('/api/auth/sign-out', {
      method: 'POST',
      credentials: 'include',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({}),
    }).catch(() => null)
  }, [])

  const handleResendVerificationEmail = async () => {
    if (!session?.user.email) return
    setVerificationBusy(true)
    setVerificationNotice(null)
    try {
      const res = await fetch('/api/auth/send-verification-email', {
        method: 'POST',
        credentials: 'include',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({
          email: session.user.email,
          callbackURL: '/app',
        }),
      })
      const payload: unknown = await res.json().catch(() => null)
      if (res.ok) {
        setVerificationNotice(`Verification email sent to ${session.user.email}.`)
      } else {
        setVerificationNotice(
          extractMessage(payload, 'Could not resend verification email right now.'),
        )
      }
    } catch {
      setVerificationNotice('Network error while resending verification email.')
    } finally {
      setVerificationBusy(false)
    }
  }

  const handleSocialSignIn = async (provider: 'apple' | 'google' | 'github') => {
    setAuthBusy(true)
    setAuthError(null)
    setAuthMessage(null)
    const label = provider === 'apple' ? 'Apple' : provider === 'google' ? 'Google' : 'GitHub'
    try {
      const res = await fetch('/api/auth/sign-in/social', {
        method: 'POST',
        credentials: 'include',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ provider, callbackURL: '/app' }),
      })
      const payload: unknown = await res.json().catch(() => null)
      const rec = asRecord(payload)
      if (res.ok && typeof rec?.url === 'string') {
        if (!isSafeAuthRedirectUrl(rec.url)) {
          setAuthError(`Received an unsafe redirect URL from Sign in with ${label}.`)
          return
        }
        window.location.assign(rec.url)
        return
      }
      if (!res.ok) {
        setAuthError(extractMessage(payload, `Sign in with ${label} is not configured yet.`))
      } else {
        await refreshSession()
      }
    } catch {
      setAuthError(`Network error while contacting Sign in with ${label}.`)
    } finally {
      setAuthBusy(false)
    }
  }

  const handlePasskeySignIn = async () => {
    setAuthBusy(true)
    setAuthError(null)
    setAuthMessage(null)
    try {
      if (typeof window === 'undefined' || !('PublicKeyCredential' in window)) {
        setAuthError('This browser does not support Passkeys (WebAuthn).')
        return
      }
      const optRes = await fetch('/api/auth/passkey/generate-authenticate-options', {
        method: 'GET',
        credentials: 'include',
        cache: 'no-store',
      })
      const options: unknown = await optRes.json().catch(() => null)
      const optRec = asRecord(options)
      if (!optRes.ok || typeof optRec?.challenge !== 'string') {
        setAuthError(
          extractMessage(options, 'Unable to start Passkey / Touch ID verification.'),
        )
        return
      }
      const allowRaw = Array.isArray(optRec.allowCredentials)
        ? optRec.allowCredentials
        : []
      const allowCredentials: PublicKeyCredentialDescriptor[] = []
      for (const item of allowRaw) {
        const c = asRecord(item)
        if (c && typeof c.id === 'string') {
          allowCredentials.push({
            type: 'public-key',
            id: base64UrlToBuffer(c.id),
          })
        }
      }
      const assertion = await navigator.credentials.get({
        publicKey: {
          challenge: base64UrlToBuffer(optRec.challenge),
          rpId: typeof optRec.rpId === 'string' ? optRec.rpId : undefined,
          allowCredentials: allowCredentials.length > 0 ? allowCredentials : undefined,
          userVerification: 'required',
        },
      })
      if (!(assertion instanceof PublicKeyCredential)) {
        setAuthError('Passkey prompt was cancelled.')
        return
      }
      const response = assertion.response as AuthenticatorAssertionResponse
      const verifyRes = await fetch('/api/auth/passkey/verify-authentication', {
        method: 'POST',
        credentials: 'include',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({
          response: {
            id: assertion.id,
            rawId: bufferToBase64Url(assertion.rawId),
            type: assertion.type,
            response: {
              authenticatorData: bufferToBase64Url(response.authenticatorData),
              clientDataJSON: bufferToBase64Url(response.clientDataJSON),
              signature: bufferToBase64Url(response.signature),
              userHandle: response.userHandle
                ? bufferToBase64Url(response.userHandle)
                : null,
            },
          },
        }),
      })
      if (!verifyRes.ok) {
        const err: unknown = await verifyRes.json().catch(() => null)
        setAuthError(extractMessage(err, 'Passkey verification failed.'))
        return
      }
      setAuthMessage('Signed in with Passkey.')
      await refreshSession()
    } catch (err: unknown) {
      setAuthError(
        err instanceof Error ? err.message : 'Passkey authentication cancelled.',
      )
    } finally {
      setAuthBusy(false)
    }
  }

  const handlePasswordSubmit = async (event: React.FormEvent) => {
    event.preventDefault()
    setAuthBusy(true)
    setAuthError(null)
    setAuthMessage(null)
    try {
      if (needsTotp) {
        const verifyEndpoint = useBackupCode
          ? '/api/auth/two-factor/verify-backup-code'
          : '/api/auth/two-factor/verify-totp'
        const res = await fetch(verifyEndpoint, {
          method: 'POST',
          credentials: 'include',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ code: totpCode.trim(), trustDevice }),
        })
        const payload: unknown = await res.json().catch(() => null)
        if (!res.ok) {
          setAuthError(
            extractMessage(
              payload,
              useBackupCode ? 'Invalid 2FA backup code.' : 'Invalid 2FA TOTP code.',
            ),
          )
          return
        }
        setNeedsTotp(false)
        setUseBackupCode(false)
        setTrustDevice(false)
        setTotpCode('')
        await refreshSession()
        return
      }

      if (forgotPassword) {
        const redirectTo =
          typeof window !== 'undefined'
            ? `${window.location.origin}/app/reset-password`
            : '/app/reset-password'
        const res = await fetch('/api/auth/request-password-reset', {
          method: 'POST',
          credentials: 'include',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({
            email: email.trim(),
            redirectTo,
          }),
        })
        const payload: unknown = await res.json().catch(() => null)
        if (!res.ok) {
          setAuthError(extractMessage(payload, 'Could not send password reset email.'))
          return
        }
        setAuthMessage(
          `If an account exists for ${email.trim()}, a password reset link has been sent.`,
        )
        return
      }

      if (isSignUp) {
        const res = await fetch('/api/auth/sign-up/email', {
          method: 'POST',
          credentials: 'include',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({
            name: displayName.trim() || email.trim().split('@')[0] || 'Creator',
            email: email.trim(),
            password,
          }),
        })
        const payload: unknown = await res.json().catch(() => null)
        if (!res.ok) {
          setAuthError(extractMessage(payload, 'Unable to create account.'))
          return
        }
        setAuthMessage('Account created — welcome to Dante Studio.')
        await refreshSession()
        return
      }

      const res = await fetch('/api/auth/sign-in/email', {
        method: 'POST',
        credentials: 'include',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ email: email.trim(), password }),
      })
      const payload: unknown = await res.json().catch(() => null)
      const rec = asRecord(payload)
      if (!res.ok) {
        setAuthError(extractMessage(payload, 'Invalid email or password.'))
        return
      }
      if (rec?.twoFactorRedirect === true) {
        setNeedsTotp(true)
        setAuthMessage('Enter the 6-digit authenticator code to finish signing in.')
        return
      }
      await refreshSession()
    } catch {
      setAuthError('Network error while signing in. Please try again.')
    } finally {
      setAuthBusy(false)
    }
  }

  const handleMagicLinkSubmit = async (event: React.FormEvent) => {
    event.preventDefault()
    setAuthBusy(true)
    setAuthError(null)
    setAuthMessage(null)
    try {
      const res = await fetch('/api/auth/sign-in/magic-link', {
        method: 'POST',
        credentials: 'include',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ email: email.trim(), callbackURL: '/app' }),
      })
      const payload: unknown = await res.json().catch(() => null)
      if (!res.ok) {
        setAuthError(extractMessage(payload, 'Could not send magic link.'))
        return
      }
      setAuthMessage(`Magic sign-in link sent to ${email.trim()}.`)
    } catch {
      setAuthError('Network error while sending magic link.')
    } finally {
      setAuthBusy(false)
    }
  }

  const handleOtpSubmit = async (event: React.FormEvent) => {
    event.preventDefault()
    setAuthBusy(true)
    setAuthError(null)
    setAuthMessage(null)
    try {
      if (!otpSent) {
        const res = await fetch('/api/auth/email-otp/send-verification-otp', {
          method: 'POST',
          credentials: 'include',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ email: email.trim(), type: 'sign-in' }),
        })
        const payload: unknown = await res.json().catch(() => null)
        if (!res.ok) {
          setAuthError(extractMessage(payload, 'Could not send 6-digit OTP code.'))
          return
        }
        setOtpSent(true)
        setAuthMessage(`6-digit verification code sent to ${email.trim()}.`)
      } else {
        const res = await fetch('/api/auth/sign-in/email-otp', {
          method: 'POST',
          credentials: 'include',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ email: email.trim(), otp: otpCode.trim() }),
        })
        const payload: unknown = await res.json().catch(() => null)
        if (!res.ok) {
          setAuthError(extractMessage(payload, 'Invalid or expired 6-digit OTP code.'))
          return
        }
        setOtpSent(false)
        setOtpCode('')
        await refreshSession()
      }
    } catch {
      setAuthError('Network error while verifying 6-digit OTP.')
    } finally {
      setAuthBusy(false)
    }
  }

  const handleSsoSubmit = async (event: React.FormEvent) => {
    event.preventDefault()
    setAuthBusy(true)
    setAuthError(null)
    setAuthMessage(null)
    try {
      const workEmail = email.trim()
      const inferredDomain =
        ssoDomain.trim() ||
        (workEmail.includes('@') ? (workEmail.split('@')[1] ?? '') : '')
      const res = await fetch('/api/auth/sign-in/sso', {
        method: 'POST',
        credentials: 'include',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({
          email: workEmail || undefined,
          domain: inferredDomain || undefined,
          callbackURL: '/app',
        }),
      })
      const payload: unknown = await res.json().catch(() => null)
      const rec = asRecord(payload)
      if (res.ok && typeof rec?.url === 'string') {
        if (!isSafeAuthRedirectUrl(rec.url)) {
          setAuthError('Received an unsafe redirect URL from the Enterprise SSO provider.')
          return
        }
        window.location.assign(rec.url)
        return
      }
      if (!res.ok) {
        setAuthError(
          extractMessage(payload, 'No Enterprise SAML/OIDC provider found for that domain.'),
        )
        return
      }
      setAuthMessage('Enterprise SSO handoff initiated.')
    } catch {
      setAuthError('Network error while contacting Enterprise SSO.')
    } finally {
      setAuthBusy(false)
    }
  }

  const activeOrg = useMemo(
    () => organizations.find((o) => o.id === activeOrgId) ?? null,
    [organizations, activeOrgId],
  )

  const ctxValue = useMemo<StudioAppContextValue>(
    () => ({
      session,
      organizations,
      activeOrg,
      switchOrganization,
      refreshSession,
      signOut,
    }),
    [session, organizations, activeOrg, switchOrganization, refreshSession, signOut],
  )

  if (loading) {
    return (
      <section style={{ maxWidth: 520, margin: '64px auto', padding: '0 20px' }}>
        <div style={appUi.card}>
          <p className="eyebrow" style={{ margin: 0 }}>
            Dante Studio
          </p>
          <p className="text-secondary">Checking your authenticated workspace…</p>
        </div>
      </section>
    )
  }

  if (!session && (pathname === '/app/reset-password' || pathname === '/app/reset-password/')) {
    return <Outlet />
  }

  if (!session) {
    return (
      <section style={{ maxWidth: 480, margin: '48px auto 72px', padding: '0 20px' }}>
        <div style={appUi.card}>
          <header style={{ display: 'grid', gap: 6 }}>
            <p className="eyebrow" style={{ margin: 0 }}>
              Dante for Creators · Studio Workspace
            </p>
            <h1 style={{ fontSize: 'var(--text-xl)' }}>Sign in to Dante Studio</h1>
            <p className="text-secondary">
              Sync Scripts, manage Brand Kits, configure Enterprise SSO &amp; NDA controls, and approve native Mac or iOS devices.
            </p>
          </header>

          <div style={{ display: 'grid', gap: 8 }}>
            <button
              type="button"
              className="btn btn-ink btn-block"
              style={{ height: 38 }}
              disabled={authBusy}
              onClick={() => void handleSocialSignIn('apple')}
            >
              Sign in with Apple
            </button>
            <div style={{ display: 'grid', gridTemplateColumns: '1fr 1fr', gap: 8 }}>
              <button
                type="button"
                className="btn btn-raised btn-block"
                style={{ height: 36 }}
                disabled={authBusy}
                onClick={() => void handleSocialSignIn('google')}
              >
                Google
              </button>
              <button
                type="button"
                className="btn btn-raised btn-block"
                style={{ height: 36 }}
                disabled={authBusy}
                onClick={() => void handleSocialSignIn('github')}
              >
                GitHub
              </button>
            </div>
            <button
              type="button"
              className="btn btn-raised btn-block"
              style={{ height: 38 }}
              disabled={authBusy}
              onClick={() => void handlePasskeySignIn()}
            >
              Continue with Passkey / Touch ID / YubiKey
            </button>
          </div>

          <hr />

          <div
            className="segmented"
            role="tablist"
            aria-label="Sign-in method"
            style={{ width: '100%', justifyContent: 'space-between' }}
          >
            {(
              [
                ['password', 'Password + 2FA'],
                ['magic', 'Magic Link'],
                ['otp', '6-Digit OTP'],
                ['sso', 'SAML / OIDC'],
              ] as const
            ).map(([key, label]) => (
              <button
                key={key}
                type="button"
                role="tab"
                aria-selected={signInMode === key}
                style={{ flex: 1, fontSize: 'var(--text-xs)' }}
                onClick={() => {
                  setSignInMode(key)
                  setForgotPassword(false)
                  setAuthError(null)
                  setAuthMessage(null)
                }}
              >
                {label}
              </button>
            ))}
          </div>

          {signInMode === 'password' && (
            <form onSubmit={handlePasswordSubmit} style={{ display: 'grid', gap: 12 }}>
              {isSignUp && !needsTotp && !forgotPassword && (
                <div style={appUi.field}>
                  <label htmlFor="auth-name" style={appUi.label}>
                    Full name
                  </label>
                  <input
                    id="auth-name"
                    type="text"
                    required
                    autoComplete="name"
                    placeholder="Ada Lovelace"
                    style={appUi.input}
                    value={displayName}
                    onChange={(e) => setDisplayName(e.target.value)}
                  />
                </div>
              )}
              <div style={appUi.field}>
                <label htmlFor="auth-email" style={appUi.label}>
                  Work or personal email
                </label>
                <input
                  id="auth-email"
                  type="email"
                  required
                  autoComplete="username"
                  placeholder="creator@studio.tv"
                  style={appUi.input}
                  value={email}
                  onChange={(e) => setEmail(e.target.value)}
                />
              </div>
              {!forgotPassword &&
                (!needsTotp ? (
                  <div style={appUi.field}>
                    <label htmlFor="auth-password" style={appUi.label}>
                      Password
                    </label>
                    <input
                      id="auth-password"
                      type="password"
                      required
                      autoComplete={isSignUp ? 'new-password' : 'current-password'}
                      placeholder="••••••••••••"
                      style={appUi.input}
                      value={password}
                      onChange={(e) => setPassword(e.target.value)}
                    />
                  </div>
                ) : (
                  <div style={{ display: 'grid', gap: 10 }}>
                    <div style={appUi.field}>
                      <label htmlFor="auth-totp" style={appUi.label}>
                        {useBackupCode
                          ? '10-Character Recovery Backup Code'
                          : '6-Digit Authenticator Code (2FA TOTP)'}
                      </label>
                      <input
                        id="auth-totp"
                        type="text"
                        inputMode={useBackupCode ? 'text' : 'numeric'}
                        maxLength={12}
                        required
                        placeholder={useBackupCode ? 'XXXXX-XXXXX' : '123456'}
                        className="mono"
                        style={appUi.input}
                        value={totpCode}
                        onChange={(e) => setTotpCode(e.target.value)}
                      />
                    </div>
                    <label style={{ ...appUi.row, fontSize: 'var(--text-xs)', cursor: 'pointer' }}>
                      <input
                        type="checkbox"
                        checked={trustDevice}
                        onChange={(e) => setTrustDevice(e.target.checked)}
                      />
                      <span>Trust this device for 30 days</span>
                    </label>
                    <button
                      type="button"
                      className="btn btn-muted btn-block"
                      style={{ height: 32, fontSize: 'var(--text-xs)' }}
                      onClick={() => {
                        setUseBackupCode((v) => !v)
                        setTotpCode('')
                        setAuthError(null)
                      }}
                    >
                      {useBackupCode
                        ? 'Use 6-digit authenticator code instead'
                        : 'Use a 10-character backup code instead'}
                    </button>
                  </div>
                ))}
              <button
                type="submit"
                className="btn btn-ink btn-block"
                style={{ height: 36 }}
                disabled={authBusy}
              >
                {needsTotp
                  ? 'Verify 2FA Code'
                  : forgotPassword
                    ? 'Send Password Reset Link'
                    : isSignUp
                      ? 'Create Account'
                      : 'Sign In'}
              </button>
              {!needsTotp && (
                <div style={{ display: 'grid', gap: 6 }}>
                  {!isSignUp && (
                    <button
                      type="button"
                      className="btn btn-muted btn-block"
                      style={{ height: 32, fontSize: 'var(--text-xs)' }}
                      onClick={() => {
                        setForgotPassword((v) => !v)
                        setAuthError(null)
                        setAuthMessage(null)
                      }}
                    >
                      {forgotPassword ? 'Back to Sign In' : 'Forgot password?'}
                    </button>
                  )}
                  {!forgotPassword && (
                    <button
                      type="button"
                      className="btn btn-muted btn-block"
                      style={{ height: 32, fontSize: 'var(--text-xs)' }}
                      onClick={() => {
                        setIsSignUp((v) => !v)
                        setForgotPassword(false)
                        setAuthError(null)
                        setAuthMessage(null)
                      }}
                    >
                      {isSignUp
                        ? 'Already have an account? Sign In'
                        : 'New to Dante Studio? Create Account'}
                    </button>
                  )}
                </div>
              )}
            </form>
          )}

          {signInMode === 'magic' && (
            <form onSubmit={handleMagicLinkSubmit} style={{ display: 'grid', gap: 12 }}>
              <div style={appUi.field}>
                <label htmlFor="magic-email" style={appUi.label}>
                  Email for one-click Magic Link
                </label>
                <input
                  id="magic-email"
                  type="email"
                  required
                  placeholder="producer@studio.tv"
                  style={appUi.input}
                  value={email}
                  onChange={(e) => setEmail(e.target.value)}
                />
              </div>
              <button
                type="submit"
                className="btn btn-ink btn-block"
                style={{ height: 36 }}
                disabled={authBusy}
              >
                Send Email Magic Link
              </button>
            </form>
          )}

          {signInMode === 'otp' && (
            <form onSubmit={handleOtpSubmit} style={{ display: 'grid', gap: 12 }}>
              <div style={appUi.field}>
                <label htmlFor="otp-email" style={appUi.label}>
                  Email address
                </label>
                <input
                  id="otp-email"
                  type="email"
                  required
                  placeholder="host@studio.tv"
                  style={appUi.input}
                  value={email}
                  onChange={(e) => setEmail(e.target.value)}
                />
              </div>
              {otpSent && (
                <div style={appUi.field}>
                  <label htmlFor="otp-code" style={appUi.label}>
                    6-Digit Verification Code
                  </label>
                  <input
                    id="otp-code"
                    type="text"
                    inputMode="numeric"
                    maxLength={6}
                    required
                    placeholder="000000"
                    className="mono"
                    style={appUi.input}
                    value={otpCode}
                    onChange={(e) => setOtpCode(e.target.value)}
                  />
                </div>
              )}
              <button
                type="submit"
                className="btn btn-ink btn-block"
                style={{ height: 36 }}
                disabled={authBusy}
              >
                {otpSent ? 'Verify 6-Digit OTP' : 'Send 6-Digit Email OTP'}
              </button>
            </form>
          )}

          {signInMode === 'sso' && (
            <form onSubmit={handleSsoSubmit} style={{ display: 'grid', gap: 12 }}>
              <div style={appUi.field}>
                <label htmlFor="sso-email" style={appUi.label}>
                  Work email (SAML 2.0 / OIDC domain lookup)
                </label>
                <input
                  id="sso-email"
                  type="email"
                  placeholder="alex@acmemedia.com"
                  style={appUi.input}
                  value={email}
                  onChange={(e) => setEmail(e.target.value)}
                />
              </div>
              <div style={appUi.field}>
                <label htmlFor="sso-domain" style={appUi.label}>
                  Or Enterprise SSO domain
                </label>
                <input
                  id="sso-domain"
                  type="text"
                  placeholder="acmemedia.com"
                  style={appUi.input}
                  value={ssoDomain}
                  onChange={(e) => setSsoDomain(e.target.value)}
                />
              </div>
              <button
                type="submit"
                className="btn btn-ink btn-block"
                style={{ height: 36 }}
                disabled={authBusy}
              >
                Continue with Enterprise SSO
              </button>
            </form>
          )}

          {authMessage && (
            <p role="status" style={appUi.statusBanner}>
              {authMessage}
            </p>
          )}
          {authError && (
            <p role="alert" style={appUi.errorBanner}>
              {authError}
            </p>
          )}

          <div className="well" style={{ display: 'grid', gap: 6 }}>
            <strong style={{ fontSize: 'var(--text-xs)' }}>
              Native Mac &amp; iOS Studio Remote Device Code
            </strong>
            <p className="text-secondary" style={{ fontSize: 'var(--text-xs)' }}>
              Have a 6-character authorization code from Dante on macOS or iOS?
              Sign in above, then approve your device in{' '}
              <Link
                to="/app/security"
                hash="device-auth"
                style={{ textDecoration: 'underline' }}
              >
                Security &amp; NDA → Device Authorization
              </Link>
              .
            </p>
          </div>
        </div>
      </section>
    )
  }

  return (
    <StudioAppContext.Provider value={ctxValue}>
      <div style={appUi.shell}>
        <aside style={appUi.sidebar} aria-label="Studio workspace navigation">
          <div style={appUi.card}>
            <div style={appUi.rowBetween}>
              <p className="eyebrow" style={{ margin: 0 }}>
                Organization
              </p>
              <button
                type="button"
                className="btn btn-xs btn-muted"
                onClick={() => setShowNewOrg((v) => !v)}
              >
                {showNewOrg ? 'Cancel' : '+ New'}
              </button>
            </div>

            {organizations.length > 0 ? (
              <div style={appUi.field}>
                <label htmlFor="org-switcher" style={appUi.label}>
                  Active Workspace
                </label>
                <select
                  id="org-switcher"
                  style={appUi.input}
                  value={activeOrg?.id ?? ''}
                  onChange={(e) => void switchOrganization(e.target.value)}
                >
                  {organizations.map((org) => (
                    <option key={org.id} value={org.id}>
                      {org.name} ({org.slug})
                    </option>
                  ))}
                </select>
              </div>
            ) : (
              <p className="text-secondary" style={{ fontSize: 'var(--text-xs)' }}>
                Personal Workspace · {session.user.email}
              </p>
            )}

            {showNewOrg && (
              <form onSubmit={handleCreateOrg} style={{ display: 'grid', gap: 8 }}>
                <input
                  type="text"
                  required
                  placeholder="Studio or Channel Name"
                  aria-label="New organization name"
                  style={appUi.input}
                  value={newOrgName}
                  onChange={(e) => setNewOrgName(e.target.value)}
                />
                <button type="submit" className="btn btn-sm btn-ink">
                  Create Organization
                </button>
              </form>
            )}

            <nav aria-label="Studio sections" style={{ display: 'grid', gap: 4 }}>
              {NAV_ITEMS.map((item) => {
                const isActive = item.exact
                  ? pathname === '/app' || pathname === '/app/'
                  : pathname.startsWith(item.to)
                return (
                  <Link
                    key={item.to}
                    to={item.to as '/'}
                    className="menu-item"
                    aria-current={isActive ? 'page' : undefined}
                    style={{
                      background: isActive ? 'var(--fill-hover)' : undefined,
                      fontWeight: isActive ? 500 : 400,
                    }}
                  >
                    {item.label}
                  </Link>
                )
              })}
            </nav>

            <hr />

            <div style={{ display: 'grid', gap: 8 }}>
              <div>
                <div className="text-medium">{session.user.name}</div>
                <div
                  className="text-secondary mono"
                  style={{ fontSize: 'var(--text-2xs)', wordBreak: 'break-all' }}
                >
                  {session.user.email}
                </div>
              </div>
              <button
                type="button"
                className="btn btn-sm btn-raised btn-block"
                onClick={() => void signOut()}
              >
                Sign Out
              </button>
              {shellStatus && (
                <p role="status" className="text-secondary" style={{ fontSize: 'var(--text-2xs)' }}>
                  {shellStatus}
                </p>
              )}
            </div>
          </div>
        </aside>

        <div style={appUi.stack}>
          {session.user.emailVerified === false && (
            <div role="status" style={{ ...appUi.card, padding: '12px 16px', gap: 8 }}>
              <div style={appUi.rowBetween}>
                <span style={{ fontSize: 'var(--text-xs)' }}>
                  Verify your email address (<strong>{session.user.email}</strong>) to unlock full workspace sync and security features.
                </span>
                <button
                  type="button"
                  className="btn btn-xs btn-ink"
                  disabled={verificationBusy}
                  onClick={() => void handleResendVerificationEmail()}
                >
                  {verificationBusy ? 'Sending…' : 'Resend verification email'}
                </button>
              </div>
              {verificationNotice && (
                <p style={{ margin: 0, fontSize: 'var(--text-xs)', color: 'var(--text-secondary)' }}>
                  {verificationNotice}
                </p>
              )}
            </div>
          )}
          <Outlet />
        </div>
      </div>
    </StudioAppContext.Provider>
  )
}
