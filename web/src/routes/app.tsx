import { createFileRoute, Link, Outlet, useRouterState } from '@tanstack/react-router'
import { type FormEvent, type InputHTMLAttributes, type ReactNode, useCallback, useEffect, useMemo, useRef, useState } from 'react'
import {
  AppleIcon,
  AuthCardFrame,
  arr,
  asObj,
  b64UrlToBuffer,
  bool,
  bufferToB64Url,
  CloseIcon,
  DanteMark,
  GitHubIcon,
  GoogleIcon,
  getJson,
  MenuIcon,
  NoticeBanner,
  num,
  PasskeyIcon,
  postJson,
  SkeletonRows,
  StatusPill,
  str,
} from '../components/app'
import {
  isSettingsRoute,
  resolveStudioSectionTitle,
  type SidebarScriptPreview,
  StudioPrimaryRail,
  StudioSidebarContent,
} from '../components/app/StudioSidebar'
import { ThemeToggle } from '../components/layout/ThemeToggle'
import {
  type AuthSessionState,
  type OrganizationSummary,
  StudioAppContext,
  type StudioAppContextValue,
} from '../components/studioAppContext'
import { getInitialStudioSession } from '../server/appSession'
import appShellCssUrl from '../styles/app-shell.css?url'

export type {
  AuthSessionMeta,
  AuthSessionState,
  AuthUser,
  OrganizationSummary,
  StudioAppContextValue,
} from '../components/studioAppContext'
export { appUi, useStudioAppContext } from '../components/studioAppContext'

type SignInMode = 'password' | 'magic' | 'otp' | 'sso'
const CTRL_RE = /[\u0000-\u0020\u007f]/

/** Validates auth redirect URLs before `window.location.assign`. */
export function isSafeAuthRedirectUrl(raw: string): boolean {
  const s = raw.trim()
  if (!s || CTRL_RE.test(s) || s.includes('\\')) return false
  if (s.startsWith('/')) {
    if (s.startsWith('//')) return false
    try { return new URL(s, 'https://creators.usedante.app').origin === 'https://creators.usedante.app' }
    catch { return false }
  }
  try {
    const u = new URL(s)
    return u.protocol === 'https:' && !u.username && !u.password
  } catch { return false }
}

function parseSession(payload: unknown): AuthSessionState | null {
  const rec = asObj(payload)
  const u = asObj(rec?.user)
  const s = asObj(rec?.session)
  const id = str(u, 'id')
  const email = str(u, 'email')
  if (!id || !email) return null
  return {
    user: { id, email, name: str(u, 'name') ?? email, image: str(u, 'image') ?? null, emailVerified: bool(u, 'emailVerified'), twoFactorEnabled: Boolean(u?.twoFactorEnabled) },
    session: { id: str(s, 'id') ?? 'active', activeOrganizationId: str(s, 'activeOrganizationId') ?? null, activeTeamId: str(s, 'activeTeamId') ?? null, expiresAt: str(s, 'expiresAt') ?? null, ipAddress: str(s, 'ipAddress') ?? null, userAgent: str(s, 'userAgent') ?? null },
  }
}

function parseOrgs(payload: unknown): OrganizationSummary[] {
  const list = Array.isArray(payload) ? payload : arr(asObj(payload), 'organizations', 'data')
  const out: OrganizationSummary[] = []
  for (const item of list) {
    const r = asObj(item)
    const id = str(r, 'id')
    const name = str(r, 'name')
    if (id && name) out.push({ id, name, slug: str(r, 'slug') ?? id, role: str(r, 'role'), seatLimit: num(r, 'seatLimit'), memberCount: num(r, 'memberCount') })
  }
  return out
}

const SOCIALS: ReadonlyArray<['apple' | 'google' | 'github', string, ReactNode]> = [
  ['apple', 'Apple', <AppleIcon key="a" />],
  ['google', 'Google', <GoogleIcon key="g" />],
  ['github', 'GitHub', <GitHubIcon key="h" />],
]

const ALT_MODES: ReadonlyArray<[SignInMode, string]> = [
  ['magic', 'Magic link'],
  ['otp', '6-digit code'],
  ['sso', 'Enterprise SSO'],
]

function Field({ id, label, mono, onVal, ...rest }: { id: string; label: string; mono?: boolean; onVal: (v: string) => void } & Omit<InputHTMLAttributes<HTMLInputElement>, 'id' | 'className' | 'onChange'>) {
  return (
    <div className="dapp-field">
      <label htmlFor={id} className="dapp-label">{label}</label>
      <input id={id} className={mono ? 'dapp-input mono' : 'dapp-input'} onChange={(e) => onVal(e.target.value)} {...rest} />
    </div>
  )
}

export const Route = createFileRoute('/app')({
  validateSearch: (search: Record<string, unknown>): { mode?: 'signin' | 'signup' } => {
    const m = search.mode
    return m === 'signup' || m === 'signin' ? { mode: m } : {}
  },
  staleTime: 0,
  loader: () => getInitialStudioSession(),
  head: () => ({
    meta: [
      { title: 'Dante Studio Workspace — Dante for Creators' },
      { name: 'robots', content: 'noindex, nofollow' },
    ],
    links: [{ rel: 'stylesheet', href: appShellCssUrl }],
  }),
  component: StudioAppShell,
})

function StudioAppShell() {
  const initial = Route.useLoaderData()
  const { mode: authQueryMode } = Route.useSearch()
  const pathname = useRouterState({ select: (s) => s.location.pathname })
  const activeScriptId = useRouterState({
    select: (s) => (s.location.pathname.startsWith('/app/studio') ? new URLSearchParams(s.location.searchStr).get('script') : null),
  })
  const [loading, setLoading] = useState(!initial.hydrated)
  const [session, setSession] = useState<AuthSessionState | null>(initial.session)
  const [orgs, setOrgs] = useState<OrganizationSummary[]>(initial.organizations)
  const [activeOrgId, setActiveOrgId] = useState<string | null>(initial.activeOrgId)
  const [newOrgName, setNewOrgName] = useState('')
  const [showNewOrg, setShowNewOrg] = useState(false)
  const [shellStatus, setShellStatus] = useState<string | null>(null)
  const [verifyBusy, setVerifyBusy] = useState(false)
  const [verifyNotice, setVerifyNotice] = useState<string | null>(null)
  const [verifyDismissed, setVerifyDismissed] = useState(false)
  const [collapsed, setCollapsed] = useState(false)
  const [orgMenuOpen, setOrgMenuOpen] = useState(false)
  const [mobileNavOpen, setMobileNavOpen] = useState(false)
  const [recentScripts, setRecentScripts] = useState<SidebarScriptPreview[]>(initial.recentScripts)
  const [scriptCount, setScriptCount] = useState(initial.scriptCount)

  const [mode, setMode] = useState<SignInMode>('password')
  const [isSignUp, setIsSignUp] = useState(authQueryMode === 'signup')
  const [forgot, setForgot] = useState(false)

  useEffect(() => {
    if (authQueryMode === 'signup') {
      setMode('password'); setIsSignUp(true); setForgot(false); setNeedsTotp(false)
    } else if (authQueryMode === 'signin') {
      setMode('password'); setIsSignUp(false); setForgot(false); setNeedsTotp(false)
    }
  }, [authQueryMode])
  const [displayName, setDisplayName] = useState('')
  const [email, setEmail] = useState('')
  const [password, setPassword] = useState('')
  const [totpCode, setTotpCode] = useState('')
  const [needsTotp, setNeedsTotp] = useState(false)
  const [useBackup, setUseBackup] = useState(false)
  const [trustDevice, setTrustDevice] = useState(false)
  const [otpCode, setOtpCode] = useState('')
  const [otpSent, setOtpSent] = useState(false)
  const [ssoDomain, setSsoDomain] = useState('')
  const [authBusy, setAuthBusy] = useState(false)
  const [authMsg, setAuthMsg] = useState<string | null>(null)
  const [authErr, setAuthErr] = useState<string | null>(null)
  const epochRef = useRef(0)
  const scriptsAbortRef = useRef<AbortController | null>(null)
  const scriptsHydratedKeyRef = useRef<string | null>(
    initial.scriptsHydrated ? `${initial.session?.user.id ?? ''}:${initial.activeOrgId ?? ''}` : null,
  )

  const refreshSession = useCallback(async () => {
    const epoch = ++epochRef.current
    try {
      const res = await getJson('/api/auth/get-session')
      if (epoch !== epochRef.current) return
      const parsed = res.ok ? parseSession(res.data) : null
      setSession(parsed)
      if (!parsed) { setOrgs([]); setActiveOrgId(null); return }
      const orgRes = await getJson('/api/auth/organization/list')
      if (epoch !== epochRef.current || !orgRes.ok) return
      const list = parseOrgs(orgRes.data)
      setOrgs(list)
      let orgId = parsed.session.activeOrganizationId ?? null
      if (orgId === null && list[0]) {
        const firstId = list[0].id
        const act = await postJson('/api/auth/organization/set-active', { organizationId: firstId })
        if (epoch !== epochRef.current) return
        if (act.ok) {
          orgId = firstId
          setSession((p) => (p ? { ...p, session: { ...p.session, activeOrganizationId: firstId } } : p))
        }
      }
      setActiveOrgId(orgId)
    } finally { if (epoch === epochRef.current) setLoading(false) }
  }, [])

  const initialRef = useRef(initial)
  useEffect(() => {
    const snap = initialRef.current
    if (!snap.hydrated) {
      void refreshSession()
      return
    }
    if (snap.session && snap.session.session.activeOrganizationId === null && snap.organizations[0]) {
      const firstId = snap.organizations[0].id
      void postJson('/api/auth/organization/set-active', { organizationId: firstId }).then((act) => {
        if (act.ok) {
          setSession((p) => (p ? { ...p, session: { ...p.session, activeOrganizationId: firstId } } : p))
        }
      })
    }
  }, [refreshSession])

  const refreshScripts = useCallback(async () => {
    scriptsAbortRef.current?.abort()
    if (!session) { setRecentScripts([]); setScriptCount(0); return }
    const ctrl = new AbortController()
    scriptsAbortRef.current = ctrl
    const res = await getJson(`/api/v1/sync${activeOrgId ? `?orgId=${encodeURIComponent(activeOrgId)}` : ''}`, { signal: ctrl.signal })
    if (ctrl.signal.aborted || !res.ok) return
    const items: SidebarScriptPreview[] = []
    for (const entry of arr(asObj(res.data), 'records', 'scripts')) {
      const e = asObj(entry)
      if (!e || (e.kind && e.kind !== 'script')) continue
      const p = asObj(e.payload) ?? e
      const body = typeof p.body === 'string' ? p.body.replace(/\s+/g, ' ').trim() : ''
      items.push({ id: str(p, 'id') ?? str(e, 'id') ?? String(items.length), title: str(p, 'title') ?? 'Untitled Script', project: str(p, 'project') ?? 'Studio', excerpt: body || 'Ready for Smart Follow', wpm: num(p, 'targetWpm', 'targetWPM', 'target_wpm') ?? 145 })
    }
    setScriptCount(items.length)
    setRecentScripts(items.slice(0, 3))
  }, [session, activeOrgId])

  useEffect(() => {
    const key = `${session?.user.id ?? ''}:${activeOrgId ?? ''}`
    if (scriptsHydratedKeyRef.current === key) return
    scriptsHydratedKeyRef.current = null
    void refreshScripts()
    return () => { scriptsAbortRef.current?.abort() }
  }, [refreshScripts, session?.user.id, activeOrgId])

  useEffect(() => {
    if (!mobileNavOpen || orgMenuOpen) return
    const onKey = (e: KeyboardEvent) => { if (e.key === 'Escape') setMobileNavOpen(false) }
    window.addEventListener('keydown', onKey)
    return () => window.removeEventListener('keydown', onKey)
  }, [mobileNavOpen, orgMenuOpen])

  const switchOrganization = useCallback(async (orgId: string) => {
    setShellStatus(null)
    const res = await postJson('/api/auth/organization/set-active', { organizationId: orgId }, { fallbackError: 'Could not switch organization.' })
    if (res.ok) { setShellStatus('Active organization updated.'); await refreshSession() }
    else setShellStatus(res.error)
  }, [refreshSession])

  const handleCreateOrg = async (e: FormEvent) => {
    e.preventDefault()
    const name = newOrgName.trim()
    if (!name) return
    const slug = name.toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/^-|-$/g, '') || 'studio-org'
    const res = await postJson('/api/auth/organization/create', { name, slug }, { fallbackError: 'Unable to create organization.' })
    if (res.ok) { setNewOrgName(''); setShowNewOrg(false); setShellStatus(`Organization "${name}" created.`); await refreshSession() }
    else setShellStatus(res.error)
  }

  const signOut = useCallback(async () => {
    epochRef.current += 1
    setSession(null); setOrgs([]); setActiveOrgId(null); setVerifyNotice(null)
    setVerifyDismissed(false); setOrgMenuOpen(false); setMobileNavOpen(false)
    await postJson('/api/auth/sign-out', {})
  }, [])

  const resendVerify = async () => {
    if (!session?.user.email) return
    setVerifyBusy(true); setVerifyNotice(null)
    const res = await postJson('/api/auth/send-verification-email', { email: session.user.email, callbackURL: '/app' }, { fallbackError: 'Could not resend verification email.' })
    setVerifyNotice(res.ok ? `Verification email sent to ${session.user.email}.` : res.error)
    setVerifyBusy(false)
  }

  const runAuth = async (fn: () => Promise<void>) => {
    setAuthBusy(true); setAuthErr(null); setAuthMsg(null)
    try { await fn() } finally { setAuthBusy(false) }
  }

  const redirectIfSafe = (url: string, label: string) => {
    if (!isSafeAuthRedirectUrl(url)) { setAuthErr(`Unsafe redirect URL from ${label}.`); return }
    window.location.assign(url)
  }

  const handleSocial = (provider: 'apple' | 'google' | 'github', label: string) =>
    void runAuth(async () => {
      const res = await postJson('/api/auth/sign-in/social', { provider, callbackURL: '/app' }, { fallbackError: `Sign in with ${label} is not configured yet.` })
      const url = str(asObj(res.data), 'url')
      if (res.ok && url) return redirectIfSafe(url, label)
      if (!res.ok) setAuthErr(res.error)
      else await refreshSession()
    })

  const handlePasskey = () =>
    void runAuth(async () => {
      try {
        if (typeof window === 'undefined' || !('PublicKeyCredential' in window)) return setAuthErr('This browser does not support Passkeys.')
        const optRes = await getJson('/api/auth/passkey/generate-authenticate-options', { fallbackError: 'Unable to start Passkey verification.' })
        const opt = asObj(optRes.data)
        const challenge = str(opt, 'challenge')
        if (!optRes.ok || !challenge) return setAuthErr(optRes.error ?? 'Unable to start Passkey verification.')
        const allow: PublicKeyCredentialDescriptor[] = arr(opt, 'allowCredentials')
          .map((i) => str(asObj(i), 'id')).filter((id): id is string => Boolean(id))
          .map((id) => ({ type: 'public-key' as const, id: b64UrlToBuffer(id) }))
        const assertion = await navigator.credentials.get({
          publicKey: {
            challenge: b64UrlToBuffer(challenge),
            rpId: str(opt, 'rpId'),
            allowCredentials: allow.length ? allow : undefined,
            userVerification: 'required',
          },
        })
        if (!(assertion instanceof PublicKeyCredential)) return setAuthErr('Passkey prompt cancelled.')
        const r = assertion.response as AuthenticatorAssertionResponse
        const vRes = await postJson('/api/auth/passkey/verify-authentication', {
          response: {
            id: assertion.id, rawId: bufferToB64Url(assertion.rawId), type: assertion.type,
            response: { authenticatorData: bufferToB64Url(r.authenticatorData), clientDataJSON: bufferToB64Url(r.clientDataJSON), signature: bufferToB64Url(r.signature), userHandle: r.userHandle ? bufferToB64Url(r.userHandle) : null },
          },
        }, { fallbackError: 'Passkey verification failed.' })
        if (!vRes.ok) return setAuthErr(vRes.error)
        setAuthMsg('Signed in with Passkey.')
        await refreshSession()
      } catch (err: unknown) { setAuthErr(err instanceof Error ? err.message : 'Passkey authentication cancelled.') }
    })

  const handlePassword = (e: FormEvent) => {
    e.preventDefault()
    void runAuth(async () => {
      if (needsTotp) {
        const res = await postJson(useBackup ? '/api/auth/two-factor/verify-backup-code' : '/api/auth/two-factor/verify-totp', { code: totpCode.trim(), trustDevice }, { fallbackError: 'Invalid 2FA code.' })
        if (!res.ok) return setAuthErr(res.error)
        setNeedsTotp(false); setUseBackup(false); setTrustDevice(false); setTotpCode('')
        return await refreshSession()
      }
      if (forgot) {
        const redirectTo = typeof window !== 'undefined' ? `${window.location.origin}/app/reset-password` : '/app/reset-password'
        const res = await postJson('/api/auth/request-password-reset', { email: email.trim(), redirectTo }, { fallbackError: 'Could not send reset email.' })
        if (!res.ok) return setAuthErr(res.error)
        return setAuthMsg(`If an account exists for ${email.trim()}, a reset link has been sent.`)
      }
      if (isSignUp) {
        const res = await postJson('/api/auth/sign-up/email', { name: displayName.trim() || email.trim().split('@')[0] || 'Creator', email: email.trim(), password }, { fallbackError: 'Unable to create account.' })
        if (!res.ok) return setAuthErr(res.error)
        setAuthMsg('Account created — welcome to Dante Studio.')
        return await refreshSession()
      }
      const res = await postJson('/api/auth/sign-in/email', { email: email.trim(), password }, { fallbackError: 'Invalid email or password.' })
      if (!res.ok) return setAuthErr(res.error)
      if (asObj(res.data)?.twoFactorRedirect === true) { setNeedsTotp(true); return setAuthMsg('Enter your 6-digit authenticator code.') }
      await refreshSession()
    })
  }

  const handleMagic = (e: FormEvent) => {
    e.preventDefault()
    void runAuth(async () => {
      const res = await postJson('/api/auth/sign-in/magic-link', { email: email.trim(), callbackURL: '/app' }, { fallbackError: 'Could not send magic link.' })
      if (res.ok) setAuthMsg(`Magic link sent to ${email.trim()}.`); else setAuthErr(res.error)
    })
  }

  const handleOtp = (e: FormEvent) => {
    e.preventDefault()
    void runAuth(async () => {
      if (!otpSent) {
        const res = await postJson('/api/auth/email-otp/send-verification-otp', { email: email.trim(), type: 'sign-in' }, { fallbackError: 'Could not send 6-digit code.' })
        if (res.ok) { setOtpSent(true); setAuthMsg(`6-digit code sent to ${email.trim()}.`) } else setAuthErr(res.error)
      } else {
        const res = await postJson('/api/auth/sign-in/email-otp', { email: email.trim(), otp: otpCode.trim() }, { fallbackError: 'Invalid or expired code.' })
        if (res.ok) { setOtpSent(false); setOtpCode(''); await refreshSession() } else setAuthErr(res.error)
      }
    })
  }

  const handleSso = (e: FormEvent) => {
    e.preventDefault()
    void runAuth(async () => {
      const workEmail = email.trim()
      const domain = ssoDomain.trim() || (workEmail.includes('@') ? (workEmail.split('@')[1] ?? '') : '')
      const res = await postJson('/api/auth/sign-in/sso', { email: workEmail || undefined, domain: domain || undefined, callbackURL: '/app' }, { fallbackError: 'No SAML/OIDC provider found for that domain.' })
      const url = str(asObj(res.data), 'url')
      if (res.ok && url) return redirectIfSafe(url, 'Enterprise SSO')
      if (!res.ok) setAuthErr(res.error); else setAuthMsg('Enterprise SSO handoff initiated.')
    })
  }

  const activeOrg = useMemo(() => orgs.find((o) => o.id === activeOrgId) ?? null, [orgs, activeOrgId])
  const ctxValue = useMemo<StudioAppContextValue>(
    () => ({ session, organizations: orgs, activeOrg, switchOrganization, refreshSession, refreshScripts, signOut }),
    [session, orgs, activeOrg, switchOrganization, refreshSession, refreshScripts, signOut],
  )

  if (loading) {
    return (
      <div className="dapp-shell" data-dante-app-shell="workspace" role="status" aria-busy="true" aria-label="Loading Dante Studio workspace">
        <aside className="cs-rail" aria-hidden="true">
          <span className="cs-rk cs-g"><DanteMark /></span>
        </aside>
        <aside className="dapp-sidebar" aria-hidden="true">
          <div className="cs-top"><span className="cs-brand">Dante <span className="cs-tg">Studio</span></span></div>
          <div className="cs-body"><SkeletonRows rows={5} /></div>
        </aside>
        <div className="s-pw">
          <div className="s-pn">
            <div className="s-sc">
              <div className="s-ct"><SkeletonRows rows={6} /></div>
            </div>
          </div>
        </div>
      </div>
    )
  }

  if (!session && (pathname === '/app/reset-password' || pathname === '/app/reset-password/')) return <Outlet />

  if (!session) {
    const isPrimary = mode === 'password' && !needsTotp && !forgot
    const switchMode = (next: SignInMode, opts?: { signUp?: boolean; forgot?: boolean }) => {
      setMode(next); setIsSignUp(Boolean(opts?.signUp)); setForgot(Boolean(opts?.forgot))
      setNeedsTotp(false); setAuthErr(null); setAuthMsg(null)
    }
    const title = needsTotp ? 'Verify two-factor code' : forgot ? 'Reset your password' : mode === 'magic' ? 'Sign in with a magic link' : mode === 'otp' ? 'Sign in with a 6-digit code' : mode === 'sso' ? 'Enterprise SSO' : isSignUp ? 'Create your Dante account' : 'Sign in to Dante'

    return (
      <AuthCardFrame title={title} footer={null}>
        {isPrimary && (
          <>
            <div className="dapp-stack-sm">
              {SOCIALS.map(([id, label, icon]) => (
                <button key={id} type="button" className="dapp-btn dapp-btn-secondary dapp-btn-lg dapp-btn-block" disabled={authBusy} onClick={() => handleSocial(id, label)}>
                  {icon}<span>Continue with {label}</span>
                </button>
              ))}
              <button type="button" className="dapp-btn dapp-btn-secondary dapp-btn-lg dapp-btn-block" disabled={authBusy} onClick={handlePasskey}>
                <PasskeyIcon /><span>Continue with a passkey</span>
              </button>
            </div>
            <hr className="dapp-divider" />
          </>
        )}

        {mode === 'password' && (
          <form onSubmit={handlePassword} className="dapp-stack-sm">
            {isSignUp && !needsTotp && !forgot && <Field id="auth-name" label="Full name" required autoComplete="name" placeholder="Alex Mercer" value={displayName} onVal={setDisplayName} />}
            <Field id="auth-email" label="Email" type="email" required autoComplete="username" placeholder="creator@studio.tv" value={email} onVal={setEmail} />
            {!forgot && (!needsTotp ? (
              <Field id="auth-password" label="Password" type="password" required autoComplete={isSignUp ? 'new-password' : 'current-password'} placeholder="••••••••••••" value={password} onVal={setPassword} />
            ) : (
              <div className="dapp-stack-sm">
                <Field id="auth-totp" label={useBackup ? '10-character backup code' : '6-digit authenticator code (2FA)'} required inputMode={useBackup ? 'text' : 'numeric'} maxLength={12} placeholder={useBackup ? 'XXXXX-XXXXX' : '123456'} mono value={totpCode} onVal={setTotpCode} />
                <label className="dapp-row dapp-muted"><input type="checkbox" checked={trustDevice} onChange={(e) => setTrustDevice(e.target.checked)} /><span>Trust this device for 30 days</span></label>
                <button type="button" className="dapp-link dapp-muted" onClick={() => { setUseBackup((v) => !v); setTotpCode(''); setAuthErr(null) }}>
                  {useBackup ? 'Use 6-digit authenticator code' : 'Use a 10-character backup code'}
                </button>
              </div>
            ))}
            <button type="submit" className="dapp-btn-cobalt" disabled={authBusy}>
              {needsTotp ? 'Verify 2FA code' : forgot ? 'Send password reset link' : isSignUp ? 'Create account' : 'Continue'}
            </button>
          </form>
        )}

        {mode === 'magic' && (
          <form onSubmit={handleMagic} className="dapp-stack-sm">
            <Field id="magic-email" label="Email" type="email" required placeholder="producer@studio.tv" value={email} onVal={setEmail} />
            <button type="submit" className="dapp-btn-cobalt" disabled={authBusy}>Send email magic link</button>
          </form>
        )}

        {mode === 'otp' && (
          <form onSubmit={handleOtp} className="dapp-stack-sm">
            <Field id="otp-email" label="Email" type="email" required placeholder="host@studio.tv" value={email} onVal={setEmail} />
            {otpSent && <Field id="otp-code" label="6-digit verification code" required inputMode="numeric" maxLength={6} placeholder="000000" mono value={otpCode} onVal={setOtpCode} />}
            <button type="submit" className="dapp-btn-cobalt" disabled={authBusy}>{otpSent ? 'Verify 6-digit code' : 'Send 6-digit code'}</button>
          </form>
        )}

        {mode === 'sso' && (
          <form onSubmit={handleSso} className="dapp-stack-sm">
            <Field id="sso-email" label="Work email (SAML 2.0 / OIDC)" type="email" placeholder="alex@acmemedia.com" value={email} onVal={setEmail} />
            <Field id="sso-domain" label="Or SSO domain" placeholder="acmemedia.com" value={ssoDomain} onVal={setSsoDomain} />
            <button type="submit" className="dapp-btn-cobalt" disabled={authBusy}>Continue with Enterprise SSO</button>
          </form>
        )}

        {authMsg ? <NoticeBanner tone="info" role="status">{authMsg}</NoticeBanner> : null}
        {authErr ? <NoticeBanner tone="error" role="alert">{authErr}</NoticeBanner> : null}

        <div className="da-hd">
          {isPrimary ? (
            <>
              <p className="dapp-muted">
                {isSignUp ? 'Already have an account?' : "Don't have an account?"}{' '}
                <button type="button" className="da-sw" onClick={() => switchMode('password', { signUp: !isSignUp })}>{isSignUp ? 'Sign in' : 'Sign up'}</button>
              </p>
              <div className="dapp-wrap dapp-gap-2 dapp-muted" style={{ justifyContent: 'center', fontSize: 11.5 }}>
                {ALT_MODES.map(([m, lbl], i) => (
                  <span key={m} className="dapp-flex dapp-gap-2">
                    {i > 0 ? <span aria-hidden="true">·</span> : null}
                    <button type="button" className="dapp-link" onClick={() => switchMode(m)}>{lbl}</button>
                  </span>
                ))}
                {!isSignUp && (<><span aria-hidden="true">·</span><button type="button" className="dapp-link" onClick={() => switchMode('password', { forgot: true })}>Forgot password?</button></>)}
              </div>
              <p className="dapp-muted" style={{ fontSize: 11.5 }}>
                Pairing Mac or iOS Studio Remote? Sign in, then open <Link to="/app/security" hash="device-auth" className="dapp-link">Device Authorization</Link>.
              </p>
            </>
          ) : (
            <button type="button" className="da-sw" onClick={() => switchMode('password')}>← Back to sign in</button>
          )}
        </div>
      </AuthCardFrame>
    )
  }

  const isStudio = pathname === '/app/studio' || pathname === '/app/studio/'
  const sidebarProps = {
    pathname, user: session.user, organizations: orgs, activeOrg, recentScripts, scriptCount, activeScriptId,
    orgMenuOpen, showNewOrg, newOrgName, shellStatus,
    onOrgMenuOpenChange: setOrgMenuOpen,
    onSwitchOrg: (id: string) => void switchOrganization(id),
    onToggleNewOrg: () => setShowNewOrg((v) => !v),
    onNewOrgNameChange: setNewOrgName,
    onCreateOrg: handleCreateOrg,
    onSignOut: () => void signOut(),
  }

  return (
    <StudioAppContext.Provider value={ctxValue}>
      <div className="dapp-shell" data-dante-app-shell="workspace">
        <header className="s-mb">
          <div className="dapp-flex dapp-gap-2">
            <button type="button" className="cs-i cs-g" aria-label="Open navigation menu" aria-expanded={mobileNavOpen} onClick={() => setMobileNavOpen(true)}><MenuIcon /></button>
            <Link to="/app" className="cs-brand">
              <span className="cs-rk cs-g" style={{ width: 26, borderRadius: 8 }} aria-hidden="true"><DanteMark style={{ width: 14, height: 14 }} /></span>
              <span>Dante</span>
              <span className="cs-badge">Studio</span>
            </Link>
          </div>
          <ThemeToggle />
        </header>

        <StudioPrimaryRail
          pathname={pathname} user={session.user} organizations={orgs} activeOrg={activeOrg} collapsed={collapsed}
          onToggleCollapse={() => setCollapsed((v) => !v)}
          onSwitchOrg={(id) => void switchOrganization(id)}
          onQuickCreateOrg={() => { setCollapsed(false); setOrgMenuOpen(true); setShowNewOrg(true) }}
          onSignOut={() => void signOut()}
        />

        <aside className="dapp-sidebar" data-collapsed={collapsed ? 'true' : undefined} aria-label="Studio workspace navigation">
          <StudioSidebarContent {...sidebarProps} orgSelectId="org-switcher" />
        </aside>

        {mobileNavOpen ? (
          <>
            <button type="button" className="s-db" aria-label="Close navigation menu" onClick={() => setMobileNavOpen(false)} />
            <aside className="s-dr" role="dialog" aria-modal="true" aria-label="Mobile studio workspace navigation">
              <StudioSidebarContent {...sidebarProps} isDrawer orgSelectId="mobile-org-switcher" onCloseDrawer={() => setMobileNavOpen(false)} />
            </aside>
          </>
        ) : null}

        <div className="s-pw">
          <div className="s-pn">
            {!isStudio ? (
              <div className="s-tb dapp-between">
                <nav className="dapp-flex dapp-gap-2" aria-label="Breadcrumb">
                  <Link to="/app" className="dapp-muted">Dante Studio</Link>
                  <span className="dapp-muted" aria-hidden="true">/</span>
                  {isSettingsRoute(pathname) ? (
                    <>
                      <Link to="/app/org" className="dapp-muted">Settings</Link>
                      <span className="dapp-muted" aria-hidden="true">/</span>
                    </>
                  ) : null}
                  <strong className="cs-ell cs-st">{resolveStudioSectionTitle(pathname)}</strong>
                </nav>
                <StatusPill tone="neutral" dot={Boolean(activeOrg)}>
                  {activeOrg ? `${activeOrg.name}${activeOrg.role ? ` · ${activeOrg.role}` : ''}` : 'Personal Workspace'}
                </StatusPill>
              </div>
            ) : null}
            <div className={isStudio ? 's-sc is-studio' : 's-sc'}>
              <div className="s-ct">
                {session.user.emailVerified === false && !verifyDismissed && (
                  <div role="status" className="dapp-verify-strip">
                    <span className="dapp-grow">
                      {verifyNotice ?? (<>Verify <strong>{session.user.email}</strong> to unlock full sync &amp; security.</>)}
                    </span>
                    <div className="dapp-flex dapp-gap-2">
                      <button type="button" className="dapp-btn dapp-btn-secondary dapp-btn-sm" disabled={verifyBusy} onClick={() => void resendVerify()}>
                        {verifyBusy ? 'Sending…' : 'Resend verification'}
                      </button>
                      <button type="button" className="cs-is cs-g" aria-label="Dismiss email verification reminder" onClick={() => setVerifyDismissed(true)}><CloseIcon /></button>
                    </div>
                  </div>
                )}
                <Outlet />
              </div>
            </div>
          </div>
        </div>
      </div>
    </StudioAppContext.Provider>
  )
}
