import { createFileRoute } from '@tanstack/react-router'
import { useCallback, useEffect, useRef, useState } from 'react'
import { appUi, useStudioAppContext } from '../components/studioAppContext'

interface PasskeyItem {
  id: string
  name: string
  deviceType?: string
  createdAt?: string
}

interface ActiveSignInItem {
  token: string
  id: string
  userEmail?: string
  userAgent?: string
  ipAddress?: string
  current?: boolean
}

function asObj(v: unknown): Record<string, unknown> | null {
  return typeof v === 'object' && v !== null && !Array.isArray(v)
    ? (v as Record<string, unknown>)
    : null
}

function postJson(url: string, body: Record<string, unknown>) {
  return fetch(url, {
    method: 'POST',
    credentials: 'include',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify(body),
  })
}

function b64UrlToBuffer(value: string): ArrayBuffer {
  const normalized = value.replace(/-/g, '+').replace(/_/g, '/')
  const padded = normalized.padEnd(Math.ceil(normalized.length / 4) * 4, '=')
  const binary = atob(padded)
  const bytes = new Uint8Array(binary.length)
  for (let i = 0; i < binary.length; i += 1) {
    bytes[i] = binary.charCodeAt(i)
  }
  return bytes.buffer
}

function bufferToB64Url(buffer: ArrayBuffer): string {
  const bytes = new Uint8Array(buffer)
  let binary = ''
  for (const b of bytes) binary += String.fromCharCode(b)
  return btoa(binary).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '')
}

export const Route = createFileRoute('/app/security')({
  head: () => ({
    meta: [
      { title: 'Security, Passkeys & NDA Shield — Dante for Creators' },
      { name: 'robots', content: 'noindex, nofollow' },
    ],
  }),
  component: SecurityAndNdaPage,
})

function SecurityAndNdaPage() {
  const { activeOrg, session, refreshSession, signOut } = useStudioAppContext()
  const orgId = activeOrg?.id ?? null

  // Enterprise NDA Local-Only Policy
  const [enforceLocalOnlyMedia, setEnforceLocalOnlyMedia] = useState(true)
  const [allowHostedAi, setAllowHostedAi] = useState(true)
  const [ndaSaving, setNdaSaving] = useState(false)

  // RFC 8628 Native Device Code Approval
  const [deviceCode, setDeviceCode] = useState('')
  const [deviceBusy, setDeviceBusy] = useState(false)

  // Passkeys
  const [passkeys, setPasskeys] = useState<PasskeyItem[]>([])
  const [passkeyLabel, setPasskeyLabel] = useState('MacBook Touch ID')

  // 2FA TOTP
  const [totpEnabled, setTotpEnabled] = useState(Boolean(session?.user.twoFactorEnabled))
  const [totpPassword, setTotpPassword] = useState('')
  const [totpUri, setTotpUri] = useState<string | null>(null)
  const [backupCodes, setBackupCodes] = useState<string[]>([])
  const [totpVerifyCode, setTotpVerifyCode] = useState('')

  // Active sign-ins & multi-session accounts
  const [activeSignIns, setActiveSignIns] = useState<ActiveSignInItem[]>([])
  const [deletePassword, setDeletePassword] = useState('')
  const [deleteConfirm, setDeleteConfirm] = useState('')
  const [deleteBusy, setDeleteBusy] = useState(false)
  const [statusMsg, setStatusMsg] = useState<string | null>(null)

  const loadEpochRef = useRef(0)
  const loadAbortRef = useRef<AbortController | null>(null)
  const lastOrgIdRef = useRef<string | null>(orgId)

  useEffect(() => {
    setTotpEnabled(Boolean(session?.user.twoFactorEnabled))
  }, [session?.user.twoFactorEnabled])

  useEffect(() => {
    if (lastOrgIdRef.current === orgId) return
    lastOrgIdRef.current = orgId
    setEnforceLocalOnlyMedia(true)
    setAllowHostedAi(true)
    setStatusMsg(null)
  }, [orgId])

  const loadSecurityState = useCallback(async () => {
    const epoch = ++loadEpochRef.current
    loadAbortRef.current?.abort()
    const controller = new AbortController()
    loadAbortRef.current = controller

    const ndaPromise = orgId
      ? fetch(`/api/v1/orgs/${encodeURIComponent(orgId)}/security`, {
          credentials: 'include',
          cache: 'no-store',
          signal: controller.signal,
        })
          .then((r) => (r.ok ? r.json() : null))
          .catch(() => null)
      : Promise.resolve(null)

    const [ndaRes, pkRes, sessionsRes, multiRes] = await Promise.all([
      ndaPromise,
      fetch('/api/auth/passkey/list-user-passkeys', {
        credentials: 'include',
        cache: 'no-store',
        signal: controller.signal,
      })
        .then((r) => (r.ok ? r.json() : null))
        .catch(() => null),
      fetch('/api/auth/list-sessions', {
        credentials: 'include',
        cache: 'no-store',
        signal: controller.signal,
      })
        .then((r) => (r.ok ? r.json() : null))
        .catch(() => null),
      fetch('/api/auth/multi-session/list-device-sessions', {
        credentials: 'include',
        cache: 'no-store',
        signal: controller.signal,
      })
        .then((r) => (r.ok ? r.json() : null))
        .catch(() => null),
    ])

    if (epoch !== loadEpochRef.current || controller.signal.aborted) {
      return
    }

    const ndaObj = asObj(ndaRes)
    if (ndaObj) {
      if (typeof ndaObj.enforce_local_only_media === 'boolean') {
        setEnforceLocalOnlyMedia(ndaObj.enforce_local_only_media)
      }
      if (typeof ndaObj.allow_hosted_ai === 'boolean') {
        setAllowHostedAi(ndaObj.allow_hosted_ai)
      }
    } else {
      setEnforceLocalOnlyMedia(true)
      setAllowHostedAi(true)
    }

    const pkArr = Array.isArray(pkRes) ? pkRes : []
    setPasskeys(
      pkArr
        .map((p) => asObj(p))
        .filter((p): p is Record<string, unknown> => p !== null && typeof p.id === 'string')
        .map((p) => ({
          id: String(p.id),
          name: typeof p.name === 'string' ? p.name : 'Passkey',
          deviceType: typeof p.deviceType === 'string' ? p.deviceType : undefined,
          createdAt: typeof p.createdAt === 'string' ? p.createdAt : undefined,
        })),
    )

    const merged: ActiveSignInItem[] = []
    const multiArr = Array.isArray(multiRes) ? multiRes : []
    for (const item of multiArr) {
      const rec = asObj(item)
      const sess = asObj(rec?.session)
      const usr = asObj(rec?.user)
      if (!sess || typeof sess.token !== 'string') continue
      merged.push({
        id: String(sess.id ?? sess.token),
        token: sess.token,
        userEmail: typeof usr?.email === 'string' ? usr.email : undefined,
        userAgent: typeof sess.userAgent === 'string' ? sess.userAgent : undefined,
        ipAddress: typeof sess.ipAddress === 'string' ? sess.ipAddress : undefined,
        current: sess.id === session?.session.id,
      })
    }
    if (merged.length === 0 && Array.isArray(sessionsRes)) {
      for (const item of sessionsRes) {
        const rec = asObj(item)
        if (!rec || typeof rec.token !== 'string') continue
        merged.push({
          id: String(rec.id ?? rec.token),
          token: rec.token,
          userAgent: typeof rec.userAgent === 'string' ? rec.userAgent : undefined,
          ipAddress: typeof rec.ipAddress === 'string' ? rec.ipAddress : undefined,
          current: rec.id === session?.session.id,
        })
      }
    }
    setActiveSignIns(merged)
  }, [orgId, session?.session.id])

  useEffect(() => {
    void loadSecurityState()
    return () => {
      loadEpochRef.current += 1
      loadAbortRef.current?.abort()
    }
  }, [loadSecurityState])

  const saveNdaPolicy = async (nextLocalOnly: boolean, nextHostedAi: boolean) => {
    if (!orgId) {
      setStatusMsg('Select or create an organization before updating Enterprise NDA policy.')
      return
    }
    const prevLocalOnly = enforceLocalOnlyMedia
    const prevHostedAi = allowHostedAi
    setNdaSaving(true)
    setStatusMsg(null)
    setEnforceLocalOnlyMedia(nextLocalOnly)
    setAllowHostedAi(nextHostedAi)
    try {
      const res = await fetch(`/api/v1/orgs/${encodeURIComponent(orgId)}/security`, {
        method: 'PATCH',
        credentials: 'include',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({
          enforce_local_only_media: nextLocalOnly,
          allow_hosted_ai: nextHostedAi,
        }),
      })
      if (res.ok) {
        setStatusMsg('Enterprise NDA Local-Only Policy saved and synced to Mac & iOS apps.')
      } else {
        setEnforceLocalOnlyMedia(prevLocalOnly)
        setAllowHostedAi(prevHostedAi)
        setStatusMsg('Could not update NDA policy. Organization admin role required.')
      }
    } catch {
      setEnforceLocalOnlyMedia(prevLocalOnly)
      setAllowHostedAi(prevHostedAi)
      setStatusMsg('Network error while saving Enterprise NDA policy.')
    } finally {
      setNdaSaving(false)
    }
  }

  const handleDeviceDecision = async (action: 'approve' | 'deny') => {
    const clean = deviceCode.trim().toUpperCase().replace(/[^A-Z0-9-]/g, '')
    if (clean.length < 6) {
      setStatusMsg('Enter the 6-character code displayed on Dante Mac or iOS Studio Remote.')
      return
    }
    setDeviceBusy(true)
    setStatusMsg(null)
    try {
      const claimRes = await fetch(
        `/api/auth/device?user_code=${encodeURIComponent(clean)}`,
        {
          method: 'GET',
          credentials: 'include',
          cache: 'no-store',
        },
      )
      if (!claimRes.ok) {
        setStatusMsg(`Device code ${clean} was not found or has expired.`)
        return
      }
      const res = await fetch(`/api/auth/device/${action}`, {
        method: 'POST',
        credentials: 'include',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ userCode: clean }),
      })
      if (res.ok) {
        setDeviceCode('')
        setStatusMsg(
          action === 'approve'
            ? `Device code ${clean} approved. Your Dante Mac/iOS app is now signed in.`
            : `Device code ${clean} denied.`,
        )
      } else {
        setStatusMsg(`Could not ${action} device code ${clean}. Confirm it has not expired.`)
      }
    } catch {
      setStatusMsg(`Network error while trying to ${action} device code ${clean}.`)
    } finally {
      setDeviceBusy(false)
    }
  }

  const handleRegisterPasskey = async (event: React.FormEvent) => {
    event.preventDefault()
    setStatusMsg(null)
    if (typeof window === 'undefined' || !('PublicKeyCredential' in window)) {
      setStatusMsg('This browser does not support WebAuthn Passkeys.')
      return
    }
    try {
      const label = passkeyLabel.trim() || 'Passkey'
      const optRes = await fetch(
        `/api/auth/passkey/generate-register-options?name=${encodeURIComponent(label)}`,
        {
          method: 'GET',
          credentials: 'include',
          cache: 'no-store',
        },
      )
      const opts: unknown = await optRes.json().catch(() => null)
      const rec = asObj(opts)
      const userObj = asObj(rec?.user)
      if (!optRes.ok || typeof rec?.challenge !== 'string' || typeof userObj?.id !== 'string') {
        setStatusMsg('Could not initialize Passkey registration.')
        return
      }
      const credential = await navigator.credentials.create({
        publicKey: {
          challenge: b64UrlToBuffer(rec.challenge),
          rp: {
            name: typeof asObj(rec.rp)?.name === 'string' ? String(asObj(rec.rp)?.name) : 'Dante for Creators',
            id: typeof asObj(rec.rp)?.id === 'string' ? String(asObj(rec.rp)?.id) : undefined,
          },
          user: {
            id: b64UrlToBuffer(userObj.id),
            name: String(userObj.name ?? session?.user.email ?? 'creator'),
            displayName: String(userObj.displayName ?? session?.user.name ?? 'Creator'),
          },
          pubKeyCredParams: [
            { type: 'public-key', alg: -7 },
            { type: 'public-key', alg: -257 },
          ],
          authenticatorSelection: { residentKey: 'preferred', userVerification: 'required' },
        },
      })
      if (!(credential instanceof PublicKeyCredential)) {
        setStatusMsg('Passkey registration was cancelled.')
        return
      }
      const resp = credential.response as AuthenticatorAttestationResponse
      const verifyRes = await fetch('/api/auth/passkey/verify-registration', {
        method: 'POST',
        credentials: 'include',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({
          name: label,
          response: {
            id: credential.id,
            rawId: bufferToB64Url(credential.rawId),
            type: credential.type,
            response: {
              attestationObject: bufferToB64Url(resp.attestationObject),
              clientDataJSON: bufferToB64Url(resp.clientDataJSON),
            },
          },
        }),
      })
      if (verifyRes.ok) {
        setStatusMsg('Passkey registered for Touch ID / Face ID / YubiKey sign-in.')
        await loadSecurityState()
      } else {
        setStatusMsg('Passkey verification failed.')
      }
    } catch (err: unknown) {
      setStatusMsg(err instanceof Error ? err.message : 'Passkey registration cancelled.')
    }
  }

  const handleDeletePasskey = async (id: string) => {
    try {
      const res = await fetch('/api/auth/passkey/delete-passkey', {
        method: 'POST',
        credentials: 'include',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ id }),
      })
      if (res.ok) {
        setPasskeys((prev) => prev.filter((p) => p.id !== id))
        setStatusMsg('Passkey removed.')
      } else {
        setStatusMsg('Could not remove Passkey.')
      }
    } catch {
      setStatusMsg('Network error while removing Passkey.')
    }
  }

  const handleEnableTotp = async (event: React.FormEvent) => {
    event.preventDefault()
    setStatusMsg(null)
    try {
      const res = await fetch('/api/auth/two-factor/enable', {
        method: 'POST',
        credentials: 'include',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ password: totpPassword }),
      })
      const payload: unknown = await res.json().catch(() => null)
      const rec = asObj(payload)
      if (res.ok && typeof rec?.totpURI === 'string') {
        setTotpUri(rec.totpURI)
        setBackupCodes(Array.isArray(rec.backupCodes) ? rec.backupCodes.map(String) : [])
        setTotpPassword('')
        setStatusMsg('Add the TOTP URI to your authenticator app, then confirm a 6-digit code below.')
      } else {
        setStatusMsg('Could not enable 2FA TOTP. Verify your current password.')
      }
    } catch {
      setStatusMsg('Network error while setting up 2FA TOTP.')
    }
  }

  const handleVerifyTotp = async (event: React.FormEvent) => {
    event.preventDefault()
    try {
      const res = await fetch('/api/auth/two-factor/verify-totp', {
        method: 'POST',
        credentials: 'include',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ code: totpVerifyCode.trim() }),
      })
      if (res.ok) {
        setTotpEnabled(true)
        setTotpUri(null)
        setTotpVerifyCode('')
        setStatusMsg('Two-Factor Authentication (TOTP) is now active.')
        await refreshSession()
      } else {
        setStatusMsg('Invalid 6-digit TOTP code.')
      }
    } catch {
      setStatusMsg('Network error while verifying 2FA TOTP code.')
    }
  }

  const handleSwitchAccount = async (sessionToken: string) => {
    try {
      const res = await fetch('/api/auth/multi-session/set-active', {
        method: 'POST',
        credentials: 'include',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ sessionToken }),
      })
      if (res.ok) {
        setStatusMsg('Switched active account.')
        await refreshSession()
        await loadSecurityState()
      } else {
        setStatusMsg('Could not switch active account.')
      }
    } catch {
      setStatusMsg('Network error while switching active account.')
    }
  }

  const handleRevokeSignIn = async (token: string) => {
    try {
      const res = await postJson('/api/auth/revoke-session', { token })
      if (res.ok) {
        setActiveSignIns((prev) => prev.filter((s) => s.token !== token))
        setStatusMsg('Device sign-in revoked.')
      } else {
        setStatusMsg('Could not revoke device sign-in.')
      }
    } catch {
      setStatusMsg('Network error revoking device sign-in.')
    }
  }

  const handleRevokeAllDevices = async () => {
    setStatusMsg(null)
    try {
      const res = await postJson('/api/auth/revoke-sessions', {})
      if (res.ok) {
        await signOut()
        await refreshSession()
      } else {
        setStatusMsg('Could not sign out all devices.')
      }
    } catch {
      setStatusMsg('Network error signing out all devices.')
    }
  }

  const handleDeleteAccount = async (event: React.FormEvent) => {
    event.preventDefault()
    if (deleteConfirm !== 'DELETE') return
    setDeleteBusy(true)
    setStatusMsg(null)
    try {
      const res = await postJson('/api/auth/delete-user', {
        password: deletePassword || undefined,
        callbackURL: '/app',
      })
      if (res.ok) {
        setDeletePassword('')
        setDeleteConfirm('')
        await refreshSession()
      } else {
        setStatusMsg('Could not delete cloud account. Verify password or sign in again.')
      }
    } catch {
      setStatusMsg('Network error deleting cloud account.')
    } finally {
      setDeleteBusy(false)
    }
  }

  return (
    <div style={appUi.stack}>
      <header style={appUi.card}>
        <div style={appUi.rowBetween}>
          <div>
            <p className="eyebrow" style={{ margin: 0 }}>
              Security, Device Auth &amp; Enterprise NDA Shield
            </p>
            <h1 style={{ fontSize: 'var(--text-xl)', marginTop: 4 }}>
              Account &amp; Workspace Protection
            </h1>
          </div>
          <span className={enforceLocalOnlyMedia ? 'badge badge-green' : 'badge'}>
            {enforceLocalOnlyMedia ? 'NDA Local-Only Media Enforced' : 'Cloud Media Allowed'}
          </span>
        </div>
        {statusMsg && (
          <p role="status" style={appUi.statusBanner}>
            {statusMsg}
          </p>
        )}
      </header>

      <section style={appUi.card}>
        <h2 style={{ fontSize: 'var(--text-lg)' }}>Enterprise NDA Local-Only Policy</h2>
        <p className="text-secondary">
          Enforced authoritatively across macOS, iOS Studio Remote, and web portals for {activeOrg?.name ?? 'your workspace'}.
        </p>

        <label className="well" style={{ ...appUi.rowBetween, cursor: 'pointer' }}>
          <div>
            <strong>Enforce Local-Only Media (<code>enforce_local_only_media</code>)</strong>
            <p className="text-secondary" style={{ fontSize: 'var(--text-xs)' }}>
              Keeps all filmed Takes, audio recordings, and video buffers strictly on local Mac/iOS storage.
            </p>
          </div>
          <input
            type="checkbox"
            disabled={ndaSaving || !orgId}
            checked={enforceLocalOnlyMedia}
            onChange={(e) => void saveNdaPolicy(e.target.checked, allowHostedAi)}
          />
        </label>

        <label className="well" style={{ ...appUi.rowBetween, cursor: 'pointer' }}>
          <div>
            <strong>Allow Hosted AI (<code>allow_hosted_ai</code>)</strong>
            <p className="text-secondary" style={{ fontSize: 'var(--text-xs)' }}>
              Disable to require strict on-device workflows or BYOK keys with zero Dante hosted AI transit.
            </p>
          </div>
          <input
            type="checkbox"
            disabled={ndaSaving || !orgId}
            checked={allowHostedAi}
            onChange={(e) => void saveNdaPolicy(enforceLocalOnlyMedia, e.target.checked)}
          />
        </label>
      </section>

      <section id="device-auth" style={appUi.card}>
        <h2 style={{ fontSize: 'var(--text-lg)' }}>
          Mac &amp; iOS Native App Device Authorization (RFC 8628)
        </h2>
        <p className="text-secondary">
          Enter the 6-character authorization code shown inside Dante on macOS or iOS Studio Remote to approve native sign-in.
        </p>
        <div style={appUi.row}>
          <input
            type="text"
            maxLength={9}
            placeholder="e.g. K7M-4PX"
            aria-label="6-character native app device code"
            className="mono"
            style={{ ...appUi.input, maxWidth: 220, textTransform: 'uppercase', letterSpacing: '0.12em' }}
            value={deviceCode}
            onChange={(e) => setDeviceCode(e.target.value.toUpperCase())}
          />
          <button
            type="button"
            className="btn btn-ink"
            disabled={deviceBusy}
            onClick={() => void handleDeviceDecision('approve')}
          >
            Approve Device
          </button>
          <button
            type="button"
            className="btn btn-muted"
            disabled={deviceBusy}
            onClick={() => void handleDeviceDecision('deny')}
          >
            Deny
          </button>
        </div>
      </section>

      <div className="grid grid-2">
        <section style={appUi.card}>
          <h2 style={{ fontSize: 'var(--text-lg)' }}>
            Passkeys (Touch ID / Face ID / YubiKey)
          </h2>
          <form onSubmit={handleRegisterPasskey} style={appUi.row}>
            <input
              type="text"
              required
              placeholder="Passkey label"
              aria-label="Passkey label"
              style={{ ...appUi.input, flex: 1 }}
              value={passkeyLabel}
              onChange={(e) => setPasskeyLabel(e.target.value)}
            />
            <button type="submit" className="btn btn-ink">
              Register Passkey
            </button>
          </form>
          {passkeys.length === 0 ? (
            <p className="text-secondary" style={{ fontSize: 'var(--text-xs)' }}>
              No Passkeys registered yet. Add Touch ID, Face ID, or a hardware YubiKey for phishing-resistant sign-in.
            </p>
          ) : (
            <div style={{ display: 'grid', gap: 8 }}>
              {passkeys.map((pk) => (
                <div key={pk.id} className="well" style={appUi.rowBetween}>
                  <div>
                    <strong>{pk.name}</strong>
                    {pk.deviceType && (
                      <div className="text-secondary" style={{ fontSize: 'var(--text-2xs)' }}>
                        {pk.deviceType}
                      </div>
                    )}
                  </div>
                  <button
                    type="button"
                    className="btn btn-xs btn-muted"
                    onClick={() => void handleDeletePasskey(pk.id)}
                  >
                    Remove
                  </button>
                </div>
              ))}
            </div>
          )}
        </section>

        <section id="two-factor" style={appUi.card}>
          <div style={appUi.rowBetween}>
            <h2 style={{ fontSize: 'var(--text-lg)' }}>
              Two-Factor Authentication (TOTP)
            </h2>
            <span className={totpEnabled ? 'badge badge-green' : 'badge'}>
              {totpEnabled ? '2FA Enabled' : 'Not Enabled'}
            </span>
          </div>
          {!totpUri ? (
            <form onSubmit={handleEnableTotp} style={{ display: 'grid', gap: 10 }}>
              <input
                type="password"
                required
                placeholder="Confirm account password"
                aria-label="Account password for 2FA setup"
                style={appUi.input}
                value={totpPassword}
                onChange={(e) => setTotpPassword(e.target.value)}
              />
              <button type="submit" className="btn btn-raised">
                {totpEnabled ? 'Rotate TOTP Secret & Backup Codes' : 'Set Up 2FA Authenticator'}
              </button>
            </form>
          ) : (
            <form onSubmit={handleVerifyTotp} style={{ display: 'grid', gap: 10 }}>
              <div className="well" style={{ display: 'grid', gap: 6 }}>
                <span style={appUi.label}>Authenticator Setup URI</span>
                <code className="mono" style={{ wordBreak: 'break-all', fontSize: 'var(--text-2xs)' }}>
                  {totpUri}
                </code>
                {backupCodes.length > 0 && (
                  <p className="mono" style={{ fontSize: 'var(--text-2xs)' }}>
                    Backup codes: {backupCodes.join(' · ')}
                  </p>
                )}
              </div>
              <div style={appUi.row}>
                <input
                  type="text"
                  inputMode="numeric"
                  maxLength={6}
                  required
                  placeholder="6-digit code"
                  aria-label="Verify TOTP code"
                  className="mono"
                  style={{ ...appUi.input, flex: 1 }}
                  value={totpVerifyCode}
                  onChange={(e) => setTotpVerifyCode(e.target.value)}
                />
                <button type="submit" className="btn btn-ink">
                  Verify &amp; Activate
                </button>
              </div>
            </form>
          )}
        </section>
      </div>

      <section style={appUi.card}>
        <div style={appUi.rowBetween}>
          <h2 style={{ fontSize: 'var(--text-lg)' }}>
            Active Sign-Ins &amp; Multi-Account Switcher
          </h2>
          <div style={appUi.row}>
            <button
              type="button"
              className="btn btn-xs btn-muted"
              onClick={async () => {
                try {
                  const res = await postJson('/api/auth/revoke-other-sessions', {})
                  if (res.ok) {
                    setStatusMsg('Signed out all other devices.')
                    await loadSecurityState()
                  } else {
                    setStatusMsg('Could not sign out other devices.')
                  }
                } catch {
                  setStatusMsg('Network error signing out other devices.')
                }
              }}
            >
              Sign Out Other Devices
            </button>
            <button
              type="button"
              className="btn btn-xs btn-muted"
              onClick={() => void handleRevokeAllDevices()}
            >
              Sign Out All Devices
            </button>
          </div>
        </div>
        {activeSignIns.length === 0 ? (
          <p className="text-secondary" style={{ fontSize: 'var(--text-xs)' }}>
            Current browser sign-in is active ({session?.user.email}).
          </p>
        ) : (
          <div style={{ display: 'grid', gap: 8 }}>
            {activeSignIns.map((item) => (
              <div key={item.id} className="well" style={appUi.rowBetween}>
                <div>
                  <strong>{item.userEmail ?? session?.user.email}</strong>{' '}
                  {item.current && <span className="badge badge-green">Current</span>}
                  <div className="text-secondary mono" style={{ fontSize: 'var(--text-2xs)' }}>
                    {item.ipAddress ?? 'Local'} · {(item.userAgent ?? 'Browser').slice(0, 64)}
                  </div>
                </div>
                <div style={appUi.row}>
                  {!item.current && (
                    <button
                      type="button"
                      className="btn btn-xs btn-raised"
                      onClick={() => void handleSwitchAccount(item.token)}
                    >
                      Switch
                    </button>
                  )}
                  <button
                    type="button"
                    className="btn btn-xs btn-muted"
                    onClick={() => void handleRevokeSignIn(item.token)}
                  >
                    Revoke
                  </button>
                </div>
              </div>
            ))}
          </div>
        )}
      </section>

      <section style={appUi.card}>
        <h2 style={{ fontSize: 'var(--text-lg)', color: 'var(--red-ink)' }}>
          Danger Zone · Delete Cloud Account
        </h2>
        <p className="text-secondary">
          Permanently deletes your Dante cloud account and active sign-ins. Local Mac and iOS Scripts stored on disk are never deleted.
        </p>
        <form onSubmit={handleDeleteAccount} style={{ display: 'grid', gap: 10 }}>
          <div style={appUi.row}>
            <input
              type="password"
              placeholder="Account password (if set)"
              aria-label="Password to delete cloud account"
              style={{ ...appUi.input, flex: 1, minWidth: 180 }}
              value={deletePassword}
              onChange={(e) => setDeletePassword(e.target.value)}
            />
            <input
              type="text"
              required
              placeholder="Type DELETE to confirm"
              aria-label="Type DELETE to confirm account deletion"
              style={{ ...appUi.input, flex: 1, minWidth: 180 }}
              value={deleteConfirm}
              onChange={(e) => setDeleteConfirm(e.target.value)}
            />
            <button
              type="submit"
              className="btn btn-muted"
              style={{ color: 'var(--red-ink)' }}
              disabled={deleteBusy || deleteConfirm !== 'DELETE'}
            >
              Delete Cloud Account
            </button>
          </div>
        </form>
      </section>
    </div>
  )
}
