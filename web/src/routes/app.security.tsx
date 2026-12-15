import { createFileRoute } from '@tanstack/react-router'
import {
  type ButtonHTMLAttributes,
  Fragment,
  type InputHTMLAttributes,
  type ReactNode,
  useCallback,
  useEffect,
  useRef,
  useState,
} from 'react'
import { Badge, Button, Input, Label } from '@/components/ui'
import {
  asObj,
  b64UrlToBuffer,
  bool,
  bufferToB64Url,
  CheckIcon,
  ClockIcon,
  ConfirmDialog,
  CopyButton,
  DeviceIcon,
  Disclosure,
  DownloadIcon,
  EmptyState,
  formatUserAgent,
  formatUtcShort,
  getJson,
  NoticeBanner,
  PageHeader,
  PasskeyIcon,
  patchJson,
  postJson,
  SectionBlock,
  SectionRow,
  SettingsGroup,
  ShieldLockIcon,
  SkeletonRows,
  StatusPill,
  SurfaceCard,
  str,
  ToggleSwitch,
  TrashIcon,
} from '../components/app'
import { useStudioAppContext } from '../components/studioAppContext'
import { getSecurityPageData } from '../server/appSession'

interface PasskeyItem {
  id: string
  name: string
  deviceType?: string
  createdAt?: string
}

interface SignInItem {
  token: string
  id: string
  userEmail?: string
  userAgent?: string
  ipAddress?: string
  stamp?: string
  current?: boolean
}

type Banner = { tone: 'info' | 'success' | 'error'; text: string }
type ConfirmKind = { kind: 'pk'; id: string; name: string } | { kind: 'other' | 'all' } | null
type BtnProps = ButtonHTMLAttributes<HTMLButtonElement> & {
  v?: 'primary' | 'secondary' | 'danger' | 'ghost'
  sm?: boolean
}
type InpProps = Omit<InputHTMLAttributes<HTMLInputElement>, 'onChange'> & {
  onVal: (v: string) => void
  cls?: string
}

const OTP_IDX = [0, 1, 2, 3, 4, 5] as const
const EMPTY_OTP = ['', '', '', '', '', '']
const AUTH = '/api/auth'

const BTN_V = { primary: 'default', secondary: 'secondary', danger: 'destructive-outline', ghost: 'ghost' } as const
const Btn = ({ v = 'secondary', sm, ...p }: BtnProps) => (
  <Button variant={BTN_V[v]} size={sm ? 'sm' : 'default'} {...p} />
)
const Inp = ({ onVal, cls = '', ...p }: InpProps) => (
  <Input
    aria-label={p['aria-label'] ?? p.placeholder}
    {...p}
    className={cls}
    onChange={(e) => onVal(e.target.value)}
  />
)
const Flex = ({ children, title }: { children: ReactNode; title?: string }) => (
  <span className="dapp-flex dapp-gap-2" title={title}>{children}</span>
)
const Stack = ({ children }: { children: ReactNode }) => <div className="dapp-stack-sm">{children}</div>
const Row = (p: Omit<Parameters<typeof SectionRow>[0], 'layout'>) => <SectionRow layout="inline" {...p} />
const post = (p: string, b: unknown, fallbackError: string) => postJson(`${AUTH}${p}`, b, { fallbackError })

function parseSignIns(multi: unknown, sessions: unknown, curId?: string): SignInItem[] {
  const out: SignInItem[] = []
  const add = (r: Record<string, unknown> | null, email?: string) => {
    const token = str(r, 'token')
    if (!r || !token) return
    out.push({
      id: str(r, 'id') ?? token,
      token,
      userEmail: email,
      userAgent: str(r, 'userAgent'),
      ipAddress: str(r, 'ipAddress'),
      stamp: str(r, 'updatedAt', 'updated_at', 'createdAt', 'created_at'),
      current: Boolean(curId && r.id === curId),
    })
  }
  if (Array.isArray(multi)) for (const raw of multi) add(asObj(asObj(raw)?.session), str(asObj(asObj(raw)?.user), 'email'))
  if (!out.length && Array.isArray(sessions)) for (const raw of sessions) add(asObj(raw))
  return out.sort((a, b) => Number(Boolean(b.current)) - Number(Boolean(a.current)))
}

function parsePasskeys(rawList: unknown): PasskeyItem[] {
  return Array.isArray(rawList)
    ? rawList.flatMap((raw) => {
        const r = asObj(raw)
        const id = str(r, 'id')
        return id
          ? [{ id, name: str(r, 'name') ?? 'Passkey', deviceType: str(r, 'deviceType'), createdAt: str(r, 'createdAt') }]
          : []
      })
    : []
}

export const Route = createFileRoute('/app/security')({
  staleTime: 0,
  loader: () => getSecurityPageData(),
  head: () => ({
    meta: [
      { title: 'Security, Passkeys & NDA Shield — Dante for Creators' },
      { name: 'robots', content: 'noindex, nofollow' },
    ],
  }),
  component: SecurityAndNdaPage,
})

function SecurityAndNdaPage() {
  const initial = Route.useLoaderData()
  const { activeOrg, session, refreshSession, signOut } = useStudioAppContext()
  const orgId = activeOrg?.id ?? null

  const [loading, setLoading] = useState(!initial.hydrated)
  const [busy, setBusy] = useState('')
  const [status, setStatus] = useState<Banner | null>(null)
  const notify = (tone: Banner['tone'], text: string) => setStatus({ tone, text })
  const fail = (err: string | null) => notify('error', err ?? 'Request failed.')
  const run = async (tag: string, fn: () => Promise<void>) => {
    setBusy(tag)
    setStatus(null)
    try {
      await fn()
    } finally {
      setBusy('')
    }
  }

  const [localOnly, setLocalOnly] = useState(() =>
    initial.hydrated ? (bool(asObj(initial.ndaData), 'enforce_local_only_media') ?? true) : true,
  )
  const [hostedAi, setHostedAi] = useState(() =>
    initial.hydrated ? (bool(asObj(initial.ndaData), 'allow_hosted_ai') ?? true) : true,
  )
  const [ndaSynced, setNdaSynced] = useState(false)
  const [otp, setOtp] = useState<string[]>(EMPTY_OTP)
  const [passkeys, setPasskeys] = useState<PasskeyItem[]>(() =>
    initial.hydrated ? parsePasskeys(initial.passkeysData) : [],
  )
  const [pkLabel, setPkLabel] = useState('MacBook Touch ID')
  const [totpOn, setTotpOn] = useState(Boolean(session?.user.twoFactorEnabled))
  const [totpPw, setTotpPw] = useState('')
  const [totpUri, setTotpUri] = useState<string | null>(null)
  const [backups, setBackups] = useState<string[]>([])
  const [totpCode, setTotpCode] = useState('')
  const [signIns, setSignIns] = useState<SignInItem[]>(() =>
    initial.hydrated
      ? parseSignIns(initial.multiSessionsData, initial.sessionsData, session?.session.id)
      : [],
  )
  const [confirm, setConfirm] = useState<ConfirmKind>(null)
  const [delPw, setDelPw] = useState('')
  const [delConfirm, setDelConfirm] = useState('')

  const userId = session?.user.id ?? null
  const otpRefs = useRef<Array<HTMLInputElement | null>>([])
  const epochRef = useRef(0)
  const abortRef = useRef<AbortController | null>(null)
  const lastOrgRef = useRef<string | null>(orgId)
  const lastUserRef = useRef<string | null>(userId)
  const hydratedOrgRef = useRef<string | null | undefined>(
    initial.hydrated ? initial.orgId : undefined,
  )

  useEffect(() => setTotpOn(Boolean(session?.user.twoFactorEnabled)), [session?.user.twoFactorEnabled])

  useEffect(() => {
    if (lastUserRef.current === userId) return
    lastUserRef.current = userId
    setTotpUri(null)
    setBackups([])
    setTotpPw('')
    setTotpCode('')
    setDelPw('')
    setDelConfirm('')
  }, [userId])

  useEffect(() => {
    if (typeof window === 'undefined') return
    const p = new URLSearchParams(window.location.search)
    const c = (p.get('user_code') ?? p.get('code') ?? '').toUpperCase().replace(/[^A-Z0-9]/g, '').slice(0, 6)
    if (c) setOtp(OTP_IDX.map((i) => c[i] ?? ''))
  }, [])

  useEffect(() => {
    if (lastOrgRef.current === orgId) return
    lastOrgRef.current = orgId
    setLocalOnly(true)
    setHostedAi(true)
    setNdaSynced(false)
    setStatus(null)
  }, [orgId])

  const loadState = useCallback(async () => {
    const epoch = ++epochRef.current
    abortRef.current?.abort()
    const ac = new AbortController()
    abortRef.current = ac
    const o = { signal: ac.signal }
    const [ndaRes, pkRes, sessRes, multiRes] = await Promise.all([
      orgId ? getJson(`/api/v1/orgs/${encodeURIComponent(orgId)}/security`, o) : Promise.resolve(null),
      getJson(`${AUTH}/passkey/list-user-passkeys`, o),
      getJson(`${AUTH}/list-sessions`, o),
      getJson(`${AUTH}/multi-session/list-device-sessions`, o),
    ])
    if (epoch !== epochRef.current || ac.signal.aborted) return
    const nda = ndaRes?.ok ? asObj(ndaRes.data) : null
    setLocalOnly(bool(nda, 'enforce_local_only_media') ?? true)
    setHostedAi(bool(nda, 'allow_hosted_ai') ?? true)
    setPasskeys(pkRes.ok ? parsePasskeys(pkRes.data) : [])
    setSignIns(parseSignIns(multiRes.ok ? multiRes.data : null, sessRes.ok ? sessRes.data : null, session?.session.id))
    setLoading(false)
  }, [orgId, session?.session.id])

  useEffect(() => {
    if (hydratedOrgRef.current !== undefined && hydratedOrgRef.current === orgId) return
    hydratedOrgRef.current = undefined
    setLoading(true)
    void loadState()
    return () => {
      epochRef.current += 1
      abortRef.current?.abort()
    }
  }, [loadState, orgId])

  const saveNda = (nextLocal: boolean, nextAi: boolean) => {
    if (!orgId) return notify('info', 'Select a workspace first.')
    const ep = epochRef.current
    const prev = [localOnly, hostedAi] as const
    setNdaSynced(false)
    setLocalOnly(nextLocal)
    setHostedAi(nextAi)
    void run('nda', async () => {
      const res = await patchJson(
        `/api/v1/orgs/${encodeURIComponent(orgId)}/security`,
        { enforce_local_only_media: nextLocal, allow_hosted_ai: nextAi },
        { fallbackError: 'Admin role required to update NDA policy.' },
      )
      if (epochRef.current !== ep) return
      if (res.ok) {
        setNdaSynced(true)
        notify('success', 'NDA policy synced to Mac & iOS apps.')
      } else {
        setLocalOnly(prev[0])
        setHostedAi(prev[1])
        fail(res.error)
      }
    })
  }

  const patchOtp = (fn: (c: string, i: number) => string) => setOtp((p) => p.map(fn))

  const applyCode = (idx: number, raw: string, paste = false) => {
    if (!paste && raw === '') return patchOtp((c, i) => (i === idx ? '' : c))
    const clean = raw.toUpperCase().replace(/[^A-Z0-9]/g, '')
    if (!clean) return
    if (!paste && clean.length <= 2) {
      if (raw.length === 2 && clean.length === 1 && otp[idx] === clean) return
      const ch = clean.length === 2 && otp[idx] && clean.startsWith(otp[idx]) ? (clean[1] ?? '') : (clean[0] ?? '')
      patchOtp((c, i) => (i === idx ? ch : c))
      if (idx < 5) otpRefs.current[idx + 1]?.focus()
      return
    }
    const start = clean.length >= 6 ? 0 : idx
    patchOtp((c, i) => (i >= start && i - start < clean.length ? (clean[i - start] ?? '') : c))
    otpRefs.current[Math.min(5, start + clean.length)]?.focus()
  }

  const onOtpKey = (i: number, e: React.KeyboardEvent<HTMLInputElement>) => {
    const k = e.key
    const move = k === 'ArrowLeft' ? -1 : k === 'ArrowRight' ? 1 : 0
    if (move && i + move >= 0 && i + move < 6) {
      e.preventDefault()
      otpRefs.current[i + move]?.focus()
    } else if (k === 'Backspace') {
      e.preventDefault()
      const t = otp[i] ? i : i - 1
      if (t >= 0) {
        patchOtp((c, j) => (j === t ? '' : c))
        if (!otp[i]) otpRefs.current[t]?.focus()
      }
    } else if (k === 'Enter' && !busy && otp.join('').length === 6) {
      e.preventDefault()
      decideDevice('approve')
    }
  }

  const decideDevice = (action: 'approve' | 'deny') => {
    const clean = otp.join('').trim().toUpperCase().replace(/[^A-Z0-9-]/g, '')
    if (clean.length < 6) return notify('error', 'Enter the 6-character code from Dante Mac or iOS Studio Remote.')
    void run('dev', async () => {
      const claim = await getJson(`${AUTH}/device?user_code=${encodeURIComponent(clean)}`, { fallbackError: `Code ${clean} not found or expired.` })
      if (!claim.ok) return fail(claim.error)
      const res = await post(`/device/${action}`, { userCode: clean }, `Could not ${action} ${clean}.`)
      if (!res.ok) return fail(res.error)
      setOtp(EMPTY_OTP)
      notify(action === 'approve' ? 'success' : 'info', `Device ${clean} ${action === 'approve' ? 'approved' : 'denied'}.`)
    })
  }

  const registerPasskey = (e: React.FormEvent) => {
    e.preventDefault()
    if (typeof window === 'undefined' || !('PublicKeyCredential' in window)) return notify('error', 'Passkeys unsupported in this browser.')
    void run('pk', async () => {
      try {
        const name = pkLabel.trim() || 'Passkey'
        const opt = await getJson(`${AUTH}/passkey/generate-register-options?name=${encodeURIComponent(name)}`, { fallbackError: 'Could not start Passkey setup.' })
        const rec = asObj(opt.data)
        const usr = asObj(rec?.user)
        const ch = str(rec, 'challenge')
        const uid = str(usr, 'id')
        if (!opt.ok || !ch || !uid) return fail(opt.error)
        const rp = asObj(rec?.rp)
        const cred = await navigator.credentials.create({
          publicKey: {
            challenge: b64UrlToBuffer(ch),
            rp: { name: str(rp, 'name') ?? 'Dante for Creators', id: str(rp, 'id') },
            user: {
              id: b64UrlToBuffer(uid),
              name: str(usr, 'name') ?? session?.user.email ?? 'creator',
              displayName: str(usr, 'displayName') ?? session?.user.name ?? 'Creator',
            },
            pubKeyCredParams: [{ type: 'public-key', alg: -7 }, { type: 'public-key', alg: -257 }],
            authenticatorSelection: { residentKey: 'preferred', userVerification: 'required' },
          },
        })
        if (!(cred instanceof PublicKeyCredential)) return notify('info', 'Passkey setup cancelled.')
        const r = cred.response as AuthenticatorAttestationResponse
        const vr = await post(
          '/passkey/verify-registration',
          {
            name,
            response: {
              id: cred.id,
              rawId: bufferToB64Url(cred.rawId),
              type: cred.type,
              response: { attestationObject: bufferToB64Url(r.attestationObject), clientDataJSON: bufferToB64Url(r.clientDataJSON) },
            },
          },
          'Passkey verification failed.',
        )
        if (!vr.ok) return fail(vr.error)
        notify('success', 'Passkey registered.')
        await loadState()
      } catch (err: unknown) {
        notify('error', err instanceof Error ? err.message : 'Passkey setup cancelled.')
      }
    })
  }

  const clearTotp = () => {
    setTotpUri(null)
    setBackups([])
    setTotpCode('')
  }

  const totpSubmit = (path: string, body: unknown, fb: string, onOk: (d: unknown) => Promise<void> | void) => (e: React.FormEvent) => {
    e.preventDefault()
    void run('totp', async () => {
      const res = await post(path, body, fb)
      if (!res.ok) return fail(res.error)
      await onOk(res.data)
    })
  }

  const enableTotp = totpSubmit('/two-factor/enable', { password: totpPw }, 'Verify your password.', (d) => {
    const rec = asObj(d)
    const uri = str(rec, 'totpURI')
    if (!uri) return fail('Could not start 2FA.')
    setTotpUri(uri)
    setBackups(Array.isArray(rec?.backupCodes) ? rec.backupCodes.map(String) : [])
    setTotpPw('')
    notify('info', 'Save the URI & backup codes, then verify a 6-digit code.')
  })

  const verifyTotp = totpSubmit('/two-factor/verify-totp', { code: totpCode.trim() }, 'Invalid 6-digit code.', async () => {
    setTotpOn(true)
    clearTotp()
    notify('success', 'TOTP 2FA enabled.')
    await refreshSession()
  })

  const disableTotp = totpSubmit('/two-factor/disable', { password: totpPw }, 'Verify your password.', async () => {
    setTotpOn(false)
    setTotpPw('')
    clearTotp()
    notify('info', 'TOTP 2FA disabled.')
    await refreshSession()
  })

  const downloadBackups = () => {
    if (typeof window === 'undefined' || !backups.length) return
    const url = URL.createObjectURL(new Blob([[`Dante 2FA Backup Codes (${session?.user.email ?? 'Creator'})`, '', ...backups].join('\n')], { type: 'text/plain;charset=utf-8' }))
    Object.assign(document.createElement('a'), { href: url, download: 'dante-2fa-backup-codes.txt' }).click()
    window.setTimeout(() => URL.revokeObjectURL(url), 1000)
  }

  const runConfirm = async () => {
    if (!confirm) return
    const [path, body, fb] =
      confirm.kind === 'pk'
        ? ['/passkey/delete-passkey', { id: confirm.id }, 'Could not remove Passkey.']
        : confirm.kind === 'other'
          ? ['/revoke-other-sessions', {}, 'Could not sign out other devices.']
          : ['/revoke-sessions', {}, 'Could not sign out all devices.']
    const res = await post(path, body, fb)
    if (!res.ok) throw new Error(res.error ?? fb)
    setConfirm(null)
    if (confirm.kind === 'pk') {
      setPasskeys((p) => p.filter((k) => k.id !== confirm.id))
      notify('success', `Passkey "${confirm.name}" removed.`)
    } else if (confirm.kind === 'other') {
      notify('success', 'Signed out other devices.')
      await loadState()
    } else {
      await signOut()
      await refreshSession()
    }
  }

  const deleteAccount = (e: React.FormEvent) => {
    e.preventDefault()
    if (delConfirm !== 'DELETE') return
    void run('del', async () => {
      const res = await post('/delete-user', { password: delPw || undefined, callbackURL: '/app' }, 'Verify password or sign in again.')
      if (!res.ok) return fail(res.error)
      setDelPw('')
      setDelConfirm('')
      await refreshSession()
    })
  }

  const posture: ReadonlyArray<[string, boolean, string, string, string?]> = [
    ['Email Verified', Boolean(session?.user.emailVerified), 'Verified', 'Pending'],
    ['Enterprise NDA Shield', localOnly, 'Local-Only Active', 'Review', '#nda-policy'],
    ['Passkeys', passkeys.length > 0, `${passkeys.length} registered`, 'Add Passkey', '#passkeys'],
    ['TOTP 2FA', totpOn, 'Enabled', 'Set up 2FA', '#two-factor'],
  ]
  const activeCount = posture.filter(([, ok]) => ok).length

  const ndaRows = [
    [
      'nda-local-only',
      'Enforce Local-Only Media',
      'Keep filmed Takes and media buffers strictly on local Mac & iOS storage.',
      ['macOS & iOS Studio Remote · Zero Cloud Media Upload', 'Logged to Immutable Audit Stream'],
      localOnly,
      localOnly ? 'Enforced' : 'Off',
      (v: boolean) => saveNda(v, hostedAi),
    ],
    [
      'nda-hosted-ai',
      'Allow Hosted AI',
      'Disable for on-device workflows or BYOK keys with zero hosted AI transit.',
      ['Disable for Offline ASR + BYOK Only', 'Logged to Immutable Audit Stream'],
      hostedAi,
      hostedAi ? 'Allowed' : 'Off',
      (v: boolean) => saveNda(localOnly, v),
    ],
  ] as const

  const rows: SignInItem[] = signIns.length
    ? signIns
    : [{ id: session?.session.id ?? 'current', token: '', userEmail: session?.user.email, userAgent: session?.session.userAgent ?? '', ipAddress: session?.session.ipAddress ?? undefined, current: true }]
  const otherCount = signIns.filter((s) => !s.current).length
  const dlg =
    confirm?.kind === 'pk'
      ? ['Remove Passkey', `Remove "${confirm.name}" from your account?`, 'Remove Passkey']
      : confirm?.kind === 'other'
        ? ['Sign out other devices', 'Revokes all sign-ins except this device.', 'Sign out other devices']
        : ['Sign out all devices', 'Revokes every active sign-in, including this browser.', 'Sign out all devices']

  return (
    <div className="dapp-stack">
      <PageHeader
        eyebrow="Security, Device Auth & NDA Shield"
        title="Account & Workspace Protection"
        description="Local-only media policy, Mac & iOS Studio Remote pairing, and phishing-resistant credentials."
        badge={<StatusPill tone={localOnly ? 'green' : 'amber'} dot>{localOnly ? 'NDA Local-Only Active' : 'Cloud Media Allowed'}</StatusPill>}
      />

      {status ? <NoticeBanner tone={status.tone}>{status.text}</NoticeBanner> : null}

      {loading ? (
        <SkeletonRows rows={4} />
      ) : (
        <>
          <SettingsGroup>
            <Row
              label={<Flex><ShieldLockIcon />Security Posture</Flex>}
              description={activeCount === 4 ? 'All core protections active.' : 'Complete remaining checks to harden your account.'}
            >
              <StatusPill tone={activeCount === 4 ? 'green' : activeCount >= 2 ? 'blue' : 'amber'} dot>
                {activeCount} of 4 protections active
              </StatusPill>
            </Row>
            <SectionRow layout="stacked">
              <div className="dapp-posture-grid">
                {posture.map(([label, ok, okLabel, offLabel, href]) => (
                  <div key={label} className="dapp-posture-item">
                    <Label>{label}</Label>
                    <div>
                      {ok ? (
                        <StatusPill tone="green" dot>{okLabel}</StatusPill>
                      ) : href === '#nda-policy' ? (
                        <a href={href} className="dapp-link"><StatusPill tone="amber" dot>{offLabel}</StatusPill></a>
                      ) : href ? (
                        <a href={href} className="dapp-link dapp-muted">{offLabel}</a>
                      ) : (
                        <StatusPill tone="amber" dot>{offLabel}</StatusPill>
                      )}
                    </div>
                  </div>
                ))}
              </div>
            </SectionRow>
          </SettingsGroup>

          <SectionBlock
            id="nda-policy"
            title="Enterprise NDA Local-Only Policy"
            description={`Enforced across macOS, iOS Studio Remote, and web for ${activeOrg?.name ?? 'your workspace'}.`}
            actions={busy === 'nda' ? <StatusPill tone="blue" dot>Saving…</StatusPill> : ndaSynced ? <StatusPill tone="green"><CheckIcon />Saved</StatusPill> : null}
          >
            <SettingsGroup>
              {ndaRows.map(([id, label, desc, badges, checked, stateText, onChange]) => (
                <Row
                  key={id}
                  label={label}
                  description={
                    <Stack>
                      <span>{desc}</span>
                      <div className="dapp-row">{badges.map((b) => <Badge key={b} variant="secondary" className="font-mono text-[11px]">{b}</Badge>)}</div>
                    </Stack>
                  }
                >
                  <ToggleSwitch id={id} checked={checked} disabled={busy === 'nda' || !orgId} ariaLabel={label} stateText={stateText} onChange={onChange} />
                </Row>
              ))}
            </SettingsGroup>
          </SectionBlock>

          <SectionBlock id="device-auth" title="Mac & iOS Native App Device Authorization (RFC 8628)" description="Enter the 6-character code shown in Dante on macOS or iOS Studio Remote.">
            <SurfaceCard>
              <Stack>
                <div className="dapp-row dapp-gap-3">
                  <div className="dapp-otp-group" role="group" aria-label="6-character device authorization code">
                    {OTP_IDX.map((i) => (
                      <Fragment key={i}>
                        {i === 3 ? <span className="dapp-otp-sep" aria-hidden="true">–</span> : null}
                        <input
                          ref={(el) => { otpRefs.current[i] = el }}
                          type="text"
                          autoCapitalize="characters"
                          spellCheck={false}
                          autoComplete={i === 0 ? 'one-time-code' : 'off'}
                          maxLength={i === 0 ? 9 : 2}
                          aria-label={`Device code character ${i + 1} of 6`}
                          className="dapp-otp-cell"
                          value={otp[i]}
                          onFocus={(e) => e.currentTarget.select()}
                          onChange={(e) => applyCode(i, e.target.value)}
                          onPaste={(e) => {
                            const t = e.clipboardData.getData('text')
                            if (t) { e.preventDefault(); applyCode(i, t, true) }
                          }}
                          onKeyDown={(e) => onOtpKey(i, e)}
                        />
                      </Fragment>
                    ))}
                  </div>
                  <div className="dapp-row">
                    <Btn v="primary" disabled={busy === 'dev'} onClick={() => decideDevice('approve')}>
                      {busy === 'dev' ? 'Authorizing…' : 'Approve Device'}
                    </Btn>
                    <Btn disabled={busy === 'dev'} onClick={() => decideDevice('deny')}>Deny</Btn>
                  </div>
                </div>
                <p className="dapp-muted dapp-flex dapp-gap-2">
                  <DeviceIcon />
                  Dante macOS or iOS Studio Remote → Settings → Connections → Sign in with Device Code
                </p>
              </Stack>
            </SurfaceCard>
          </SectionBlock>

          <div className="dapp-grid-2">
            <SurfaceCard id="passkeys">
              <div className="dapp-row-between">
                <Flex><PasskeyIcon /><h2 className="dapp-section-title">Passkeys</h2></Flex>
                <StatusPill tone={passkeys.length ? 'green' : 'neutral'} dot={passkeys.length > 0}>
                  {passkeys.length ? `${passkeys.length} registered` : 'None'}
                </StatusPill>
              </div>
              <p className="dapp-muted">Touch ID, Face ID, or YubiKey sign-in.</p>
              <form onSubmit={registerPasskey} className="dapp-row">
                <Inp required placeholder="Passkey label" cls="flex-1 min-w-0" value={pkLabel} onVal={setPkLabel} />
                <Btn type="submit" v="primary" disabled={busy === 'pk'}>{busy === 'pk' ? 'Registering…' : 'Register Passkey'}</Btn>
              </form>
              {!passkeys.length ? (
                <EmptyState icon={<PasskeyIcon />} title="No Passkeys yet" description="Add Touch ID, Face ID, or a YubiKey." />
              ) : (
                <SettingsGroup>
                  {passkeys.map((pk) => (
                    <Row
                      key={pk.id}
                      label={<Flex><DeviceIcon />{pk.name}</Flex>}
                      description={pk.createdAt ? `Added ${formatUtcShort(pk.createdAt)}${pk.deviceType ? ` · ${pk.deviceType}` : ''}` : (pk.deviceType ?? 'Passkey')}
                    >
                      <Btn v="danger" sm aria-label={`Remove passkey ${pk.name}`} onClick={() => setConfirm({ kind: 'pk', id: pk.id, name: pk.name })}><TrashIcon />Remove</Btn>
                    </Row>
                  ))}
                </SettingsGroup>
              )}
            </SurfaceCard>

            <SurfaceCard id="two-factor">
              <div className="dapp-row-between">
                <Flex><ShieldLockIcon /><h2 className="dapp-section-title">Two-Factor Authentication (TOTP)</h2></Flex>
                <StatusPill tone={totpOn ? 'green' : totpUri ? 'blue' : 'neutral'} dot>
                  {totpOn ? 'Enabled' : totpUri ? 'Setup' : 'Not enabled'}
                </StatusPill>
              </div>
              {totpUri ? (
                <form onSubmit={verifyTotp} className="dapp-stack-sm">
                  <div className="dapp-field">
                    <div className="dapp-between dapp-gap-2"><Label>Authenticator URI</Label><CopyButton value={totpUri} label="Copy URI" /></div>
                    <div className="dapp-code-well">{totpUri}</div>
                  </div>
                  {backups.length > 0 ? (
                    <div className="dapp-field">
                      <div className="dapp-between dapp-gap-2">
                        <Label>Backup Codes</Label>
                        <div className="dapp-row">
                          <CopyButton value={backups.join('\n')} label="Copy All" />
                          <Btn sm onClick={downloadBackups}><DownloadIcon />Download .txt</Btn>
                        </div>
                      </div>
                      <div className="dapp-backup-grid">{backups.map((c) => <code key={c} className="dapp-backup-code">{c}</code>)}</div>
                    </div>
                  ) : null}
                  <div className="dapp-row">
                    <Inp
                      inputMode="numeric"
                      autoComplete="one-time-code"
                      maxLength={6}
                      required
                      placeholder="6-digit code"
                      cls="font-mono flex-1 min-w-0"
                      value={totpCode}
                      onVal={(v) => setTotpCode(v.replace(/\D/g, '').slice(0, 6))}
                    />
                    <Btn type="submit" v="primary" disabled={busy === 'totp'}>{busy === 'totp' ? 'Verifying…' : 'Verify & Activate'}</Btn>
                    <Btn v="ghost" sm disabled={busy === 'totp'} onClick={clearTotp}>Cancel</Btn>
                  </div>
                </form>
              ) : totpOn ? (
                <Stack>
                  <p className="dapp-muted">Authenticator codes protect sign-ins and security changes.</p>
                  <SettingsGroup>
                    <Disclosure title="Disable 2FA Authenticator" summary="Password required">
                      <form onSubmit={disableTotp} className="dapp-stack-sm">
                        <Inp type="password" required placeholder="Current password" value={totpPw} onVal={setTotpPw} />
                        <div><Btn type="submit" v="danger" sm disabled={busy === 'totp' || !totpPw}>{busy === 'totp' ? 'Disabling…' : 'Disable 2FA'}</Btn></div>
                      </form>
                    </Disclosure>
                  </SettingsGroup>
                </Stack>
              ) : (
                <form onSubmit={enableTotp} className="dapp-stack-sm">
                  <p className="dapp-muted">Require a 6-digit authenticator code at sign-in.</p>
                  <Inp type="password" required placeholder="Current password" value={totpPw} onVal={setTotpPw} />
                  <div><Btn type="submit" disabled={busy === 'totp'}>{busy === 'totp' ? 'Starting…' : 'Set Up 2FA Authenticator'}</Btn></div>
                </form>
              )}
            </SurfaceCard>
          </div>

          <SectionBlock title="Active Sign-Ins" description="Review devices, switch studio accounts, or revoke remote access.">
            <SettingsGroup>
              {rows.map((item) => {
                const uaLabel = formatUserAgent(item.userAgent ?? '').label
                return (
                  <Row
                    key={item.id}
                    label={
                      <span className="dapp-row">
                        <DeviceIcon />
                        {uaLabel}
                        {item.current ? <StatusPill tone="green" dot>This device</StatusPill> : null}
                      </span>
                    }
                    description={
                      <span className="dapp-row dapp-mono-sm tabular">
                        <span>{item.userEmail ?? session?.user.email ?? 'Studio account'}</span>
                        {item.ipAddress ? <><span>·</span><span>{item.ipAddress}</span></> : null}
                        {item.stamp ? <><span>·</span><Flex title={item.stamp}><ClockIcon />{formatUtcShort(item.stamp)}</Flex></> : null}
                      </span>
                    }
                  >
                    {!item.current ? (
                      <>
                        <Btn
                          sm
                          disabled={busy === 'sess'}
                          aria-label={`Switch to ${item.userEmail ?? uaLabel}`}
                          onClick={() => void run('sess', async () => {
                            const r = await post('/multi-session/set-active', { sessionToken: item.token }, 'Could not switch account.')
                            if (!r.ok) return fail(r.error)
                            notify('success', 'Switched active account.')
                            await refreshSession()
                            await loadState()
                          })}
                        >
                          Switch
                        </Btn>
                        <Btn
                          v="ghost"
                          sm
                          disabled={busy === 'sess'}
                          aria-label={`Sign out ${uaLabel}`}
                          onClick={() => void run('sess', async () => {
                            const r = await post('/revoke-session', { token: item.token }, 'Could not sign out device.')
                            if (!r.ok) return fail(r.error)
                            setSignIns((p) => p.filter((s) => s.token !== item.token))
                            notify('success', 'Device signed out.')
                          })}
                        >
                          Sign out
                        </Btn>
                      </>
                    ) : <span className="dapp-muted">Active now</span>}
                  </Row>
                )
              })}
              <Row description={otherCount ? `${otherCount} other active ${otherCount === 1 ? 'device' : 'devices'}.` : 'Only this device is signed in.'}>
                <Btn sm onClick={() => setConfirm({ kind: 'other' })}>Sign out other devices</Btn>
                <Btn v="danger" sm onClick={() => setConfirm({ kind: 'all' })}>Sign out all devices</Btn>
              </Row>
            </SettingsGroup>
          </SectionBlock>

          <SectionBlock title="Danger Zone">
            <SurfaceCard tone="danger">
              <Stack>
                <div className="dapp-row-between">
                  <h3 className="dapp-section-title">Delete Cloud Account</h3>
                  <StatusPill tone="red">Permanent</StatusPill>
                </div>
                <div className="dapp-callout">
                  <strong>Local studio files remain untouched</strong>
                  <span>Deletes your cloud account and sign-ins. Local macOS &amp; iOS Scripts and Takes on disk are never deleted.</span>
                </div>
              </Stack>
              <form onSubmit={deleteAccount} className="dapp-stack-sm">
                <div className="dapp-grid-2">
                  <Inp type="password" placeholder="Account password (if set)" value={delPw} onVal={setDelPw} />
                  <Inp required placeholder="Type DELETE to confirm" cls="mono" value={delConfirm} onVal={setDelConfirm} />
                </div>
                <div>
                  <Btn type="submit" v="danger" disabled={busy === 'del' || delConfirm !== 'DELETE'}>
                    <TrashIcon />
                    {busy === 'del' ? 'Deleting…' : 'Delete Cloud Account'}
                  </Btn>
                </div>
              </form>
            </SurfaceCard>
          </SectionBlock>
        </>
      )}

      <ConfirmDialog
        open={confirm !== null}
        title={dlg[0] ?? ''}
        description={dlg[1] ?? ''}
        confirmLabel={dlg[2] ?? 'Confirm'}
        tone="danger"
        onConfirm={runConfirm}
        onCancel={() => setConfirm(null)}
      />
    </div>
  )
}
