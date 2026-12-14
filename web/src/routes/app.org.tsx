import { createFileRoute, Link } from '@tanstack/react-router'
import { type ChangeEvent, type ComponentType, createElement as E, type FormEvent, Fragment, type ReactNode, type RefObject, useCallback, useEffect, useRef, useState } from 'react'
import { Avatar, AvatarFallback, Badge, Button, Input, Label, NativeSelect, Textarea } from '@/components/ui'
import {
  arr, asObj, bool, ConfirmDialog, CopyButton, Disclosure, DownloadIcon, EmptyState,
  formatUtcShort, getContrastRatio, getJson, type JsonObj, KeyIcon, NoticeBanner, num,
  OrgIcon, PageHeader, PlusIcon, postJson, SearchIcon, SectionBlock, SectionRow,
  SegmentedMeter, SettingsGroup, SkeletonRows, StatusPill, type StatusPillTone,
  SurfaceCard, str, TabBar, TrashIcon, UsersIcon,
} from '../components/app'
import { useStudioAppContext } from '../components/studioAppContext'
import { getOrgPageData } from '../server/appSession'

type Role = 'owner' | 'admin' | 'creator' | 'editor'
type Tab = 'members' | 'sso' | 'api-keys' | 'brand-kits' | 'audit'
type Cat = 'all' | 'members' | 'sso' | 'api-keys' | 'scripts' | 'security'
type Exp = '30d' | '90d' | '1y' | 'never'
type Pair = [string, string]
type Team = { id: string; name: string; count?: number }
type Member = { id: string; uid: string; email: string; name: string; role: Role; team: string; at?: string }
type Sso = { id: string; pid: string; domain: string; proto: 'saml' | 'oidc'; ok: boolean; tok?: string }
type Key = { id: string; name: string; prefix: string; scopes: string[]; at: string; used?: string; exp?: string }
type Pron = { id: string; term: string; ph: string }
type Kit = { id: string; name: string; hex: string; wpm: number; prons: Pair[] }
type Audit = { id: string; ts: string; actor: string; aRaw: string; act: string; tgt: string; tRaw: string; st: string; ip?: string; req?: string; meta?: string }
type Dlg = { t: string; d: string; l: string; run: () => Promise<void> }
type OrgData = { members: Member[]; teams: Team[]; sso: Sso[]; keys: Key[]; kits: Kit[]; audit: Audit[] }

const EMPTY: OrgData = { members: [], teams: [], sso: [], keys: [], kits: [], audit: [] }
const INIT_F = {
  q: '', invEmail: '', invRole: 'creator' as Role, invTeam: '', team: '',
  domain: '', proto: 'saml' as 'saml' | 'oidc', issuer: '', entry: '',
  meta: '', cid: '', sec: '', key: '', exp: '90d' as Exp,
  kit: '', hex: '#3b5bdb', wpm: 145, aq: '',
}
type FS = typeof INIT_F
type StrKey = { [K in keyof FS]: FS[K] extends string ? K : never }[keyof FS]
type Ev = ChangeEvent<HTMLInputElement | HTMLSelectElement | HTMLTextAreaElement>

const AO = '/api/auth/organization/'
const AS = '/api/auth/'
const MAX_KITS = 16
const ROLES: Role[] = ['owner', 'admin', 'creator', 'editor']
const ROLE_OPTS: Pair[] = ROLES.map((r) => [r, r])
const EXP_OPTS: Array<[Exp, string, number | undefined]> = [
  ['30d', '30 days', 2592000], ['90d', '90 days (Rec)', 7776000],
  ['1y', '1 year', 31536000], ['never', 'Never — higher risk', undefined],
]
const EXP_SEL: Pair[] = EXP_OPTS.map(([v, l]) => [v, l])
const SCOPES: Pair[] = [
  ['scripts:read', 'Read Scripts & Projects'], ['scripts:write', 'Write Scripts'],
  ['director:control', 'Director Console cues'], ['handoff:export', 'Export captions'],
]
const PRESETS: Array<[string, string[]]> = [
  ['Read Only', ['scripts:read']], ['Studio Sync', ['scripts:read', 'scripts:write']],
  ['Director Rig', ['scripts:read', 'director:control']], ['Full', SCOPES.map((s) => s[0])],
]
const IDPS: Array<[string, 'saml' | 'oidc', string]> = [
  ['Okta', 'saml', 'https://your-org.okta.com'], ['Entra ID', 'oidc', 'https://login.microsoftonline.com/tenant/v2.0'],
  ['Google', 'saml', 'https://accounts.google.com/o/saml2?idpid='], ['Custom', 'saml', ''],
]
const CATS = ['all:All', 'members:Members', 'sso:SSO & SCIM', 'api-keys:API Keys', 'scripts:Scripts', 'security:NDA & Security'].map((x) => {
  const [id, label] = x.split(':')
  return { id: id as Cat, label: label ?? '' }
})
const BV = { p: 'default', s: 'secondary', d: 'destructive-outline' } as const

const objs = (v: unknown, ...k: string[]) => (Array.isArray(v) ? v : arr(asObj(v), ...k)).map(asObj).filter((x): x is JsonObj => Boolean(x))
const byId = <T,>(v: unknown, k: string[], fn: (o: JsonObj, id: string) => T) => objs(v, ...k).flatMap((o) => { const id = str(o, 'id'); return id ? [fn(o, id)] : [] })
const initOf = (s: string) => { const p = s.trim().split(/[\s@._-]+/).filter(Boolean); return ((p[0]?.[0] ?? '') + (p[1]?.[0] ?? p[0]?.[1] ?? '')).toUpperCase() || 'ST' }
const shortId = (raw: string, fb: string) => {
  const s = raw.trim()
  if (!s) return fb
  const i = s.indexOf(':')
  if (i > 0) return `${s.slice(0, i)} · ${s.length - i > 13 ? `${s.slice(i + 1, i + 9)}…` : s.slice(i + 1)}`
  return !s.includes('@') && !s.includes(' ') && s.length > 20 ? `${s.slice(0, 8)}…${s.slice(-4)}` : s
}
const catOf = (a: string): Cat => /sso|scim|domain/i.test(a) ? 'sso' : /key|token/i.test(a) ? 'api-keys' : /script|review|handoff|brand/i.test(a) ? 'scripts' : /member|team|invite|role/i.test(a) ? 'members' : 'security'
const toneOf = (a: string, s: string): StatusPillTone => /fail|deny|error/i.test(s) ? 'red' : /delete|revoke|remove/i.test(a) ? 'amber' : /verify|approve|create/i.test(a) ? 'green' : 'blue'

const parseNotes = (notes: string) => {
  let wpm: number | null = null
  const prons: Pair[] = []
  for (const t of notes.split('|').map((x) => x.trim())) {
    const w = /^target_wpm:(\d{2,3})$/i.exec(t)
    if (w?.[1]) { const n = Number(w[1]); if (n >= 80 && n <= 240) wpm = n; continue }
    const p = /^pronunciation:([^=]+)=(.+)$/i.exec(t)
    if (p?.[1]?.trim() && p[2]?.trim()) prons.push([p[1].trim(), p[2].trim()])
  }
  return { wpm, prons }
}

const getScopes = (rec: JsonObj): string[] => {
  const d = arr(rec, 'scopes').flatMap((s) => (typeof s === 'string' && s.trim() ? [s.trim()] : []))
  if (d.length) return d
  let p = asObj(rec.permissions)
  if (!p) { const r = str(rec, 'permissions'); if (r?.[0] === '{') try { p = asObj(JSON.parse(r)) } catch {} }
  return p ? [...new Set(Object.entries(p).flatMap(([r, a]) => (r.trim() && Array.isArray(a) ? a.flatMap((x) => (typeof x === 'string' && x.trim() ? [`${r.trim()}:${x.trim()}`] : [])) : [])))] : []
}

const dl = (name: string, body: string, mime: string) => {
  if (typeof document === 'undefined') return
  const u = URL.createObjectURL(new Blob([body], { type: mime }))
  const a = document.createElement('a')
  a.href = u; a.download = name; a.click(); setTimeout(() => URL.revokeObjectURL(u), 1000)
}

const onV = (fn: (v: string) => void) => (e: Ev) => fn(e.target.value)
const dv = (c: string, ...ch: ReactNode[]) => E('div', { className: `dapp-${c}` }, ...ch)
const fl = (...ch: ReactNode[]) => dv('flex dapp-gap-2', ...ch)
const flw = (...ch: ReactNode[]) => dv('flex dapp-wrap dapp-gap-2', ...ch)
const bw = (...ch: ReactNode[]) => dv('between dapp-wrap dapp-gap-2', ...ch)
const tx = (...ch: ReactNode[]) => E('span', null, ...ch)
const sp = (ch: ReactNode, c = 'muted', title?: string) => E('span', { className: `dapp-${c}`, title }, ch)
const fld = (l: string, ch: ReactNode, c = '') => dv(`field${c}`, <Label>{l}</Label>, ch)
const hd = (t: string, d: string) => E('div', null, E('h2', { className: 'dapp-section-title' }, t), E('p', { className: 'dapp-section-desc' }, d))
const chip = (l: string, onClick: () => void) => <Button key={l} variant="outline" size="xs" onClick={onClick}>{l}</Button>
const ti = (ph: string, value: string, on: (v: string) => void) => <Input placeholder={ph} aria-label={ph} className="flex-1 min-w-0" value={value} onChange={onV(on)} />
const bar = (background: string) => E('div', { className: 'dapp-brand-bar', style: { background } })
const frm = (fn: () => Promise<void> | void, c: string, ...ch: ReactNode[]) => E('form', { className: `dapp-${c}`, onSubmit: (e: FormEvent) => { e.preventDefault(); void fn() } }, ...ch)
const btn = (l: string, on?: (() => void) | 'submit', m: 'p' | 'ps' | 'ss' | 'ds' = 'ss', dis?: boolean, ic?: ComponentType, aria?: string) => (
  <Button type={on === 'submit' ? 'submit' : 'button'} variant={BV[m[0] as keyof typeof BV]} size={!l ? 'icon-sm' : m[1] ? 'sm' : 'default'} disabled={dis} aria-label={aria} onClick={on === 'submit' ? undefined : on}>{ic ? E(ic) : null}{l || null}</Button>
)
const pill = (ch: ReactNode, tone?: StatusPillTone, dot?: boolean, cl?: string) => <StatusPill tone={tone} dot={dot} className={cl}>{ch}</StatusPill>
const mBadge = (ch: ReactNode, key?: string) => <Badge key={key} variant="secondary" className="font-mono text-[11px]">{ch}</Badge>
const emp = (ic: ComponentType, title: string, description: string) => <EmptyState icon={E(ic)} title={title} description={description} />
const cp = (value: string, label: string, size?: 'sm' | 'md') => <CopyButton value={value} label={label} size={size} />
const sg = (ch: ReactNode) => <SettingsGroup>{ch}</SettingsGroup>
const fr = (...ch: ReactNode[]) => E(Fragment, null, ...ch)
const sb = (title: string, actions: ReactNode, desc: string | undefined, ...ch: ReactNode[]) => <SectionBlock title={title} actions={actions} description={desc}>{fr(...ch)}</SectionBlock>
const sc = (ch: ReactNode, p?: 'none' | 'sm', tone?: 'subtle', key?: string) => <SurfaceCard key={key} padding={p} tone={tone}>{ch}</SurfaceCard>
const sri = (key: string, label: ReactNode, desc: ReactNode, ...ch: ReactNode[]) => <SectionRow key={key} layout="inline" label={label} description={desc}>{fr(...ch)}</SectionRow>
const srs = (key: string | undefined, label: ReactNode, ...ch: ReactNode[]) => <SectionRow key={key} layout="stacked" label={label}>{fr(...ch)}</SectionRow>
const disc = (title: ReactNode, summary: ReactNode, ch: ReactNode, key?: string, open?: boolean, onToggle?: (v: boolean) => void) =>
  <Disclosure key={key} title={title} summary={summary} open={open} onToggle={onToggle}>{ch}</Disclosure>
const drop = (t: string, s: string, open: boolean, onT: (v: boolean) => void, ch: ReactNode) => sc(disc(t, s, ch, undefined, open, onT), 'none')
const sel = (value: string, on: (x: string) => void, o: Pair[], aria: string, c = '', disabled?: boolean, required?: boolean, title?: string) => (
  <NativeSelect aria-label={aria} className={c} value={value} disabled={disabled} required={required} title={title} onChange={onV(on)}>{o.map(([k, l]) => <option key={k} value={k}>{l}</option>)}</NativeSelect>
)
const secBox = (tone: StatusPillTone, p: string, sec: string, label: string, onDone: () => void, ack?: boolean, onAck?: (v: boolean) => void) =>
  sc(<>
    {bw(pill(p, tone, true), cp(sec, label))}
    {dv('code-well', sec)}
    {bw(onAck ? E('label', { className: 'dapp-flex dapp-gap-2' }, E('input', { type: 'checkbox', checked: Boolean(ack), onChange: (e: ChangeEvent<HTMLInputElement>) => onAck(e.target.checked) }), sp('I have stored this key safely')) : sp('Copy now — shown once.'), btn('Done', onDone, 'ps', onAck ? !ack : false))}
  </>, 'sm', 'subtle')

function parseOrgBundle(
  orgId: string | null,
  p: { apiKeysData?: unknown; fullOrgData?: unknown; teamsData?: unknown; brandKitsData?: unknown; auditLogsData?: unknown; ssoProvidersData?: unknown },
): { data: OrgData; seatLimit?: number } {
  const orgObj = asObj(p.fullOrgData)
  return {
    seatLimit: num(orgObj, 'seatLimit'),
    data: {
      teams: byId(p.teamsData, ['teams'], (t, id) => ({ id, name: str(t, 'name') ?? 'Team', count: num(t, 'memberCount', 'membersCount') })),
      sso: objs(p.ssoProvidersData, 'providers').filter((x) => !str(x, 'organizationId') || str(x, 'organizationId') === orgId).map((x, i) => ({
        id: str(x, 'id', 'providerId') ?? `sso-${i}`, pid: str(x, 'providerId') ?? `sso-${i}`, domain: str(x, 'domain') ?? '',
        proto: str(x, 'type') === 'oidc' || x.oidcConfig ? 'oidc' : 'saml', ok: bool(x, 'domainVerified', 'verified') ?? false,
        tok: str(x, 'domainVerificationToken', 'verificationToken'),
      })),
      members: byId(orgObj?.members, [], (r, id) => {
        const u = asObj(r.user); const raw = str(r, 'role') ?? 'creator'
        return { id, uid: str(r, 'userId') ?? id, email: str(u, 'email') ?? str(r, 'email') ?? '', name: str(u, 'name') ?? str(r, 'name') ?? 'Member', role: ROLES.includes(raw as Role) ? (raw as Role) : 'creator', team: str(r, 'team') ?? 'Studio', at: str(r, 'createdAt', 'created_at') }
      }),
      keys: byId(p.apiKeysData, ['apiKeys'], (k, id) => ({
        id, name: str(k, 'name') ?? 'API Key', prefix: str(k, 'prefix', 'start') ?? 'dante_***',
        scopes: getScopes(k), at: str(k, 'createdAt', 'created_at') ?? '',
        used: str(k, 'lastRequest', 'lastUsedAt', 'last_used_at'), exp: str(k, 'expiresAt', 'expires_at'),
      })),
      kits: byId(p.brandKitsData, ['brandKits', 'brand_kits'], (k, id) => {
        const n = parseNotes(str(k, 'voice_notes', 'voiceNotes') ?? '')
        const ps: Pair[] = objs(k.pronunciations).flatMap((x) => { const a = str(x, 'term'); const b = str(x, 'phonetic'); return a && b ? [[a, b]] : [] })
        return { id, name: str(k, 'name') ?? 'Kit', hex: str(k, 'accent_color_hex', 'primary_color_hex', 'accentHex', 'accent_hex') ?? '#3b5bdb', wpm: num(k, 'targetWpm', 'target_wpm') ?? n.wpm ?? 145, prons: ps.length ? ps : n.prons }
      }),
      audit: objs(p.auditLogsData, 'events', 'logs', 'audit_logs').map((l, i) => {
        const tt = str(l, 'target_type'); const ti = str(l, 'target_id')
        const tRaw = tt && ti ? `${tt}:${ti}` : tt || ti || str(l, 'target', 'resource') || 'org'
        const aRaw = str(l, 'actorEmail', 'actor_email', 'actor_user_id', 'actor') ?? ''
        const mv = l.metadata ?? l.details
        return {
          id: str(l, 'id') ?? `audit-${i}`, ts: str(l, 'createdAt', 'created_at', 'timestamp') ?? '',
          actor: shortId(aRaw, 'System'), aRaw: aRaw || 'system', act: str(l, 'action') ?? 'event',
          tgt: shortId(tRaw, 'Org'), tRaw, st: str(l, 'status') ?? 'recorded',
          ip: str(l, 'ip_hash', 'ipHash', 'ip_address', 'ipAddress'), req: str(l, 'request_id', 'requestId'),
          meta: typeof mv === 'string' ? mv : mv && typeof mv === 'object' ? JSON.stringify(mv) : undefined,
        }
      }),
    },
  }
}

export const Route = createFileRoute('/app/org')({
  staleTime: 0,
  loader: () => getOrgPageData(),
  head: () => ({ meta: [{ title: 'Organization & Enterprise SSO — Dante for Creators' }, { name: 'robots', content: 'noindex, nofollow' }] }),
  component: OrganizationConsolePage,
})

function OrganizationConsolePage() {
  const initial = Route.useLoaderData()
  const { activeOrg, session, refreshSession } = useStudioAppContext()
  const orgId = activeOrg?.id ?? null
  const initBundle = initial.hydrated ? parseOrgBundle(initial.orgId, initial) : null

  const [tab, setTab] = useState<Tab>('members')
  const [loading, setLoading] = useState(!initial.hydrated)
  const [msg, setMsg] = useState<string | null>(null)
  const [dlg, setDlg] = useState<Dlg | null>(null)
  const [d, setD] = useState<OrgData>(() => initBundle?.data ?? EMPTY)
  const [f, setF] = useState<FS>(INIT_F)
  const [ui, setUi] = useState({ inv: false, team: false, key: false, ack: false, scim: null as string | null, secret: null as string | null, cat: 'all' as Cat })
  const [teamId, setTeamId] = useState<string | null>(session?.session.activeTeamId ?? null)
  const [assign, setAssign] = useState<Record<string, string>>({})
  const [cap, setCap] = useState(() => initBundle?.seatLimit ?? activeOrg?.seatLimit ?? 25)
  const [scopes, setScopes] = useState<string[]>(['scripts:read', 'director:control'])
  const [prons, setProns] = useState<Pron[]>([{ id: 'p0', term: '', ph: '' }])

  const searchRef = useRef<HTMLInputElement | null>(null)
  const epRef = useRef(0)
  const abRef = useRef<AbortController | null>(null)
  const orgRef = useRef<string | null>(orgId)
  const hydratedOrgRef = useRef<string | null | undefined>(initial.hydrated ? initial.orgId : undefined)

  const up = <K extends keyof FS>(k: K, v: FS[K]) => setF((p) => ({ ...p, [k]: v }))
  const upUi = <K extends keyof typeof ui>(k: K, v: (typeof ui)[K]) => setUi((p) => ({ ...p, [k]: v }))
  const upD = <K extends keyof OrgData>(k: K, fn: (v: OrgData[K]) => OrgData[K]) => setD((p) => ({ ...p, [k]: fn(p[k]) }))
  const setP = (id: string, k: 'term' | 'ph', v: string) => setProns((p) => p.map((x) => (x.id === id ? { ...x, [k]: v } : x)))
  const fi = (k: StrKey, ph: string, o?: { c?: string; t?: string; req?: boolean; aria?: string; r?: RefObject<HTMLInputElement | null> }) => (
    <Input ref={o?.r} type={o?.t ?? 'text'} required={o?.req} placeholder={ph} aria-label={o?.aria ?? ph} className={o?.c} value={f[k]} onChange={onV((v) => up(k, v as FS[typeof k]))} />
  )
  const origin = typeof window !== 'undefined' ? window.location.origin : ''
  const scimUrl = `${origin}${AS}scim/v2`
  const spAcs = `${origin}${AS}sso/saml2/callback`
  const spEntity = `${origin || 'https://creators.usedante.app'}${AS}sso/sp/${orgId ?? 'workspace'}`

  useEffect(() => setTeamId(session?.session.activeTeamId ?? null), [session?.session.activeTeamId])

  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      const el = e.target as HTMLElement | null
      if (e.key !== '/' || e.metaKey || e.ctrlKey || e.altKey || tab !== 'members' || el?.isContentEditable || /^(INPUT|TEXTAREA|SELECT)$/.test(el?.tagName ?? '')) return
      e.preventDefault(); searchRef.current?.focus()
    }
    window.addEventListener('keydown', onKey)
    return () => window.removeEventListener('keydown', onKey)
  }, [tab])

  useEffect(() => {
    if (orgRef.current === orgId) return
    orgRef.current = orgId
    setLoading(true); setD(EMPTY); setMsg(null); setDlg(null); setAssign({})
    setUi((p) => ({ ...p, scim: null, secret: null, ack: false }))
    setF((p) => ({ ...p, invTeam: '' })); setCap(orgId ? (activeOrg?.seatLimit ?? 25) : 25)
  }, [orgId, activeOrg?.seatLimit])

  const load = useCallback(async () => {
    const ep = ++epRef.current
    abRef.current?.abort()
    const ctrl = new AbortController()
    abRef.current = ctrl
    const g = (u: string) => getJson(u, { signal: ctrl.signal })
    const enc = orgId ? encodeURIComponent(orgId) : ''
    const [kr, or, tr, br, ar, sr] = await Promise.all([
      g(`${AS}api-key/list`),
      ...(orgId ? [
        g(`${AO}get-full-organization?organizationId=${enc}`),
        g(`${AO}list-teams?organizationId=${enc}`),
        g(`/api/v1/orgs/${enc}/brand-kits`),
        g(`/api/v1/orgs/${enc}/audit-logs`),
        g(`${AS}sso/providers`),
      ] : []),
    ])
    if (ep !== epRef.current || ctrl.signal.aborted) return
    const parsed = parseOrgBundle(orgId, {
      apiKeysData: kr?.data, fullOrgData: or?.data, teamsData: tr?.data,
      brandKitsData: br?.data, auditLogsData: ar?.data, ssoProvidersData: sr?.data,
    })
    if (parsed.seatLimit !== undefined) setCap(parsed.seatLimit)
    setD(parsed.data)
    setLoading(false)
  }, [orgId])

  useEffect(() => {
    if (hydratedOrgRef.current !== undefined && hydratedOrgRef.current === orgId) return
    hydratedOrgRef.current = undefined
    void load()
    return () => { epRef.current += 1; abRef.current?.abort() }
  }, [load, orgId])

  const needOrg = () => { if (orgId) return false; setMsg('Select an organization first.'); return true }
  const post = async (url: string, body: Record<string, unknown>, ok: string, err: string, cb?: (data: unknown) => Promise<void> | void) => {
    const ep = epRef.current; setMsg(null)
    const r = await postJson(url, body, { fallbackError: err })
    if (epRef.current !== ep) return
    if (r.ok) { setMsg(ok); await cb?.(r.data) } else setMsg(r.error ?? err)
  }
  const ask = (t: string, desc: string, l: string, url: string, body: Record<string, unknown>, err: string, cb: () => Promise<void> | void) => {
    const ep = epRef.current
    setDlg({ t, d: desc, l, run: async () => { const r = await postJson(url, body, { fallbackError: err }); if (epRef.current !== ep) return; if (!r.ok) throw new Error(r.error ?? err); setDlg(null); await cb() } })
  }

  const registerSso = async () => {
    if (needOrg() || !orgId) return
    if (f.proto === 'oidc' && !f.cid.trim()) return setMsg('OIDC Client ID required.')
    const ep = epRef.current
    const domain = f.domain.trim().toLowerCase(); const issuer = f.issuer.trim()
    const pid = `${f.proto}-${domain.replace(/[^a-z0-9]/g, '-')}`; const meta = f.meta.trim()
    const pem = meta.includes('BEGIN CERTIFICATE')
    await post(`${AS}sso/register`, {
      organizationId: orgId, providerId: pid, domain, issuer,
      samlConfig: f.proto === 'saml' ? { entryPoint: f.entry.trim() || issuer, ...(pem ? { cert: meta } : {}), idpMetadata: { entityID: issuer, ...(!pem && meta ? { metadata: meta } : {}) } } : undefined,
      oidcConfig: f.proto === 'oidc' ? { clientId: f.cid.trim(), ...(f.sec.trim() ? { clientSecret: f.sec.trim() } : {}), ...(meta ? { discoveryEndpoint: meta } : {}) } : undefined,
    }, `Registered SSO for ${domain}.`, 'SSO registration failed.', (data) => {
      if (epRef.current !== ep) return
      const rec = asObj(data); const ok = bool(rec, 'domainVerified', 'verified') ?? false
      upD('sso', (p) => [...p, { id: str(rec, 'id') ?? pid, pid: str(rec, 'providerId') ?? pid, domain, proto: f.proto, ok, tok: str(rec, 'domainVerificationToken', 'verificationToken') }])
      setF((p) => ({ ...p, domain: '', issuer: '', entry: '', meta: '', cid: '', sec: '' }))
      if (!ok) setMsg(`Registered SSO for ${domain}. Verify DNS TXT.`)
    })
  }

  const createKey = async () => {
    if (orgId && !scopes.length) return setMsg('Select at least one scope.')
    const ep = epRef.current
    const exp = EXP_OPTS.find((x) => x[0] === f.exp)?.[2]
    const r = await postJson(`${AS}api-key/${orgId ? 'create-org-scoped' : 'create'}`, { name: f.key.trim(), ...(exp ? { expiresIn: exp } : {}), ...(orgId ? { organizationId: orgId, scopes } : {}) }, { fallbackError: 'Could not create key.' })
    if (epRef.current !== ep) return
    const rec = asObj(r.data)
    if (!r.ok) return setMsg(str(rec, 'error') === 'FORBIDDEN' ? 'Owner or admin role required.' : (r.error ?? 'Could not create key.'))
    const sec = str(rec, 'key')
    if (sec) setUi((p) => ({ ...p, secret: sec, ack: false }))
    up('key', ''); upUi('key', false); setMsg('API key created.'); await load()
  }

  const createKit = async () => {
    if (needOrg() || !orgId) return
    if (d.kits.length >= MAX_KITS) return setMsg(`Limit reached (${MAX_KITS}/${MAX_KITS}).`)
    const ep = epRef.current
    const notes = [`target_wpm:${f.wpm}`, ...prons.filter((r) => r.term.trim() && r.ph.trim()).map((r) => `pronunciation:${r.term.trim()}=${r.ph.trim()}`)]
    const hex = /^#[0-9a-fA-F]{6}$/.test(f.hex.trim()) ? f.hex.trim().toLowerCase() : '#3b5bdb'
    await post(`/api/v1/orgs/${encodeURIComponent(orgId)}/brand-kits`, { name: f.kit.trim(), primary_color_hex: hex, accent_color_hex: hex, voice_notes: notes.join(' | ').slice(0, 2000) }, 'Brand Kit saved.', 'Save failed.', async () => {
      if (epRef.current !== ep) return
      up('kit', ''); setProns([{ id: `p${Date.now()}`, term: '', ph: '' }]); await load()
    })
  }

  const mq = f.q.trim().toLowerCase()
  const aq = f.aq.trim().toLowerCase()
  const owners = d.members.filter((m) => m.role === 'owner').length
  const visMembers = mq ? d.members.filter((m) => `${m.name} ${m.email} ${m.role} ${m.team}`.toLowerCase().includes(mq)) : d.members
  const visLogs = d.audit.filter((l) => (ui.cat === 'all' || catOf(l.act) === ui.cat) && (!aq || `${l.act} ${l.actor} ${l.aRaw} ${l.tgt}`.toLowerCase().includes(aq)))
  const hex = /^#[0-9a-fA-F]{6}$/.test(f.hex.trim()) ? f.hex.trim() : '#3b5bdb'
  const ratio = getContrastRatio(hex, '#0a0a0a')
  const validProns = prons.filter((p) => p.term.trim() && p.ph.trim())
  const hasSso = d.sso.some((p) => p.ok)
  const exportAudit = (fmt: 'csv' | 'json') => {
    const slug = activeOrg?.slug ?? 'organization'
    if (fmt === 'json') return dl(`${slug}-audit-log.json`, JSON.stringify(visLogs, null, 2), 'application/json')
    const q = (v: string) => { const s = /^[\t\r ]*[=+\-@]|^[\t\r]/.test(v) ? `'${v}` : v; return `"${s.replace(/"/g, '""')}"` }
    dl(`${slug}-audit-log.csv`, ['timestamp,actor,action,target,status,ip_hash', ...visLogs.map((l) => [l.ts, l.aRaw, l.act, l.tRaw, l.st, l.ip ?? ''].map(q).join(','))].join('\n'), 'text/csv;charset=utf-8')
  }

  const ssoInputs: Array<[StrKey, string, string, boolean?]> = [
    ['domain', 'Verified domain (acme.com)', 'text', true],
    ['issuer', 'IdP Issuer URL', 'url', true],
    ...(f.proto === 'oidc'
      ? ([['cid', 'OIDC Client ID', 'text', true], ['sec', 'OIDC Client Secret', 'password'], ['meta', 'OIDC Discovery URL', 'url']] as Array<[StrKey, string, string, boolean?]>)
      : ([['entry', 'SAML Entry Point URL', 'url']] as Array<[StrKey, string, string, boolean?]>)),
  ]
  const readiness: Array<[string, string, StatusPillTone, string, '/app/billing' | '/app/security' | null, string?, string?]> = [
    ['Enterprise / Studio Plan', 'SAML 2.0, OIDC & SCIM 2.0.', 'blue', 'Ready', '/app/billing', undefined, 'Billing'],
    ['Admin 2FA', 'Recovery during SSO rollout.', session?.user.twoFactorEnabled ? 'green' : 'amber', session?.user.twoFactorEnabled ? '2FA Enabled' : 'Recommended', '/app/security', 'two-factor', 'Security'],
    ['Domain Verification', 'Verify DNS TXT to enforce.', hasSso ? 'green' : d.sso.length ? 'amber' : 'neutral', hasSso ? 'Verified' : d.sso.length ? 'Pending DNS' : 'Not configured', null],
  ]

  return dv('stack',
    <PageHeader
      eyebrow="Organization & Enterprise" title={activeOrg?.name ?? 'Studio Organization'}
      description="Seats, teams, SSO, SCIM, API keys, Brand Kits, and audit logs."
      badge={pill(activeOrg?.role ? `${activeOrg.role} access` : 'Workspace', 'blue')}
      actions={<SegmentedMeter value={loading ? 0 : d.members.length} max={cap} label="Seats" meta={loading ? 'Loading…' : `${d.members.length} / ${cap} seats`} ariaLabel="Seat utilization" />}
    />,
    msg && <NoticeBanner tone="info">{msg}</NoticeBanner>,
    <TabBar
      ariaLabel="Organization sections" value={tab} onChange={(id) => setTab(id as Tab)} variant="underline"
      items={([['members', 'Members & Teams', d.members.length], ['sso', 'SSO & SCIM', d.sso.length], ['api-keys', 'API Keys', d.keys.length], ['brand-kits', 'Brand Kits', `${d.kits.length}/${MAX_KITS}`], ['audit', 'Audit Log', d.audit.length]] as const).map(([id, label, badge]) => ({ id, label, badge: loading ? '…' : badge }))}
    />,
    loading && <SkeletonRows rows={4} />,

    !loading && tab === 'members' && dv('stack',
      sb('Members & RBAC Roles',
        flw(fl(E(SearchIcon), fi('q', 'Search members… (/)', { t: 'search', c: 'w-48', r: searchRef })), btn('Invite Member', () => upUi('inv', !ui.inv), 'p', false, PlusIcon)),
        undefined,
        drop('Invite a teammate', ui.inv ? 'Hide' : 'Email · Team · Role', ui.inv, (v) => upUi('inv', v),
          frm(() => !needOrg() && orgId ? post(`${AO}invite-member`, { organizationId: orgId, email: f.invEmail.trim(), role: f.invRole, teamId: f.invTeam || undefined }, `Invited ${f.invEmail.trim()}.`, 'Invite failed.', async () => { up('invEmail', ''); upUi('inv', false); await load() }) : undefined, 'row',
            fi('invEmail', 'teammate@studio.tv', { t: 'email', req: true, aria: 'Member email', c: 'flex-1 min-w-0' }),
            sel(f.invTeam, (v) => up('invTeam', v), [['', 'Default team'], ...d.teams.map((t): Pair => [t.id, t.name])], 'Invite team', 'w-44'),
            sel(f.invRole, (v) => up('invRole', v as Role), ROLE_OPTS, 'Member RBAC role', 'w-28'),
            btn('Send Invite', 'submit', 'p'),
          ),
        ),
        !visMembers.length ? emp(UsersIcon, f.q ? 'No matching members' : 'No members yet', 'Invite teammates to collaborate on Scripts.') : sg(visMembers.map((m) => {
          const isYou = m.uid === session?.user.id
          const sole = m.role === 'owner' && owners <= 1
          return sri(m.id,
            dv('flex dapp-gap-3', <Avatar aria-hidden="true"><AvatarFallback>{initOf(m.name || m.email)}</AvatarFallback></Avatar>, E('div', { className: 'dapp-grow', style: { minWidth: 0, overflowWrap: 'anywhere' } }, fl(tx(m.name), isYou && sp('(you)'), pill(m.team)), sp(`${m.email}${m.at ? ` · Joined ${formatUtcShort(m.at)}` : ''}`, 'mono-sm'))),
            undefined,
            sel(m.role, (v) => orgId && void post(`${AO}update-member-role`, { organizationId: orgId, memberId: m.id, role: v }, `Role updated to ${v}.`, 'Update failed.', () => upD('members', (p) => p.map((x) => (x.id === m.id ? { ...x, role: v as Role } : x)))), ROLE_OPTS, `Role for ${m.email}`, 'w-28', sole, false, sole ? 'At least one owner required' : undefined),
            btn('Remove', () => orgId && ask(`Remove ${m.name}?`, `${m.email} will lose access.`, 'Remove Member', `${AO}remove-member`, { organizationId: orgId, memberIdOrEmail: m.id }, 'Remove failed.', () => { upD('members', (p) => p.filter((x) => x.id !== m.id)); setMsg(`Removed ${m.email}.`) }), 'ds', sole || isYou, TrashIcon, `Remove ${m.email}`),
          )
        })),
      ),

      sb('Teams',
        fl(pill(`${d.teams.length} / 20`, undefined, false, 'tabular'), btn('New Team', () => upUi('team', !ui.team), 'ss', !orgId, PlusIcon)),
        undefined,
        drop('Create a studio team', ui.team ? 'Hide' : 'Group producers & editors', ui.team, (v) => upUi('team', v),
          frm(() => orgId && f.team.trim() ? post(`${AO}create-team`, { name: f.team.trim(), organizationId: orgId }, 'Team created.', 'Create failed.', async () => { up('team', ''); upUi('team', false); await load() }) : undefined, 'row',
            fi('team', 'Team name (e.g. Production Crew)', { req: true, aria: 'New team name', c: 'flex-1 min-w-0' }),
            btn('Create Team', 'submit', 'p', !orgId),
          ),
        ),
        !d.teams.length ? emp(OrgIcon, 'No teams yet', 'Create a team to organize productions.') : sg(d.teams.map((t) =>
          srs(t.id,
            bw(fl(tx(t.name), t.count !== undefined && pill(`${t.count} seats`, undefined, false, 'tabular'), teamId === t.id && pill('Active', 'green', true)), fl(teamId !== t.id && btn('Set Active', () => void post(`${AO}set-active-team`, { teamId: t.id }, 'Active team updated.', 'Join team first.', async () => { setTeamId(t.id); await refreshSession() })), btn('Remove', () => orgId && ask(`Remove "${t.name}"?`, 'Members remain in the organization.', 'Remove Team', `${AO}remove-team`, { teamId: t.id, organizationId: orgId }, 'Cannot remove team.', async () => { if (teamId === t.id) setTeamId(null); setMsg(`Removed "${t.name}".`); await load() }), 'ds', teamId === t.id, undefined, `Remove ${t.name}`))),
            d.members.length > 0 && disc('Assign member', 'Add seat',
              frm(() => assign[t.id] ? post(`${AO}add-team-member`, { teamId: t.id, userId: assign[t.id] }, 'Member added.', 'Add failed.', async () => { setAssign((p) => ({ ...p, [t.id]: '' })); await load() }) : undefined, 'row',
                sel(assign[t.id] ?? '', (v) => setAssign((p) => ({ ...p, [t.id]: v })), [['', 'Select member…'], ...d.members.map((m): Pair => [m.uid, `${m.name} (${m.email})`])], `Member to add to ${t.name}`, 'flex-1 min-w-0', false, true),
                btn('Add to Team', 'submit'),
              ),
            ),
          ),
        )),
      ),
    ),

    !loading && tab === 'sso' && dv('stack',
      sb('Enterprise Readiness Checklist', undefined, undefined,
        sg(readiness.map(([l, desc, tone, p, to, hash, lt]) =>
          sri(l, l, desc, pill(p, tone, tone !== 'blue'), to && <Button asChild variant="secondary" size="sm"><Link to={to} hash={hash}>{lt}</Link></Button>),
        )),
      ),
      dv('grid-2',
        sc(<>
          {hd('Enterprise SAML 2.0 / OIDC SSO', 'Testing Mode until DNS TXT verified.')}
          {dv('callout', ...([['ACS URL', spAcs, 'Copy ACS'], ['Entity ID', spEntity, 'Copy Entity ID']] as const).map(([l, v, c]) =>
            E('div', { key: l, className: 'dapp-between dapp-wrap dapp-gap-2' }, tx(E('strong', null, `${l}: `), sp(v, 'mono-sm')), cp(v, c)),
          ))}
          {flw(...IDPS.map(([l, pr, iss]) => chip(l, () => setF((p) => ({ ...p, proto: pr, issuer: iss || p.issuer })))))}
          <TabBar ariaLabel="SSO protocol" variant="pill" value={f.proto} onChange={(id) => up('proto', id as 'saml' | 'oidc')} items={[{ id: 'saml', label: 'SAML 2.0' }, { id: 'oidc', label: 'OIDC' }]} />
          {frm(registerSso, 'stack-sm',
            ...ssoInputs.map(([k, ph, t, req]) => E('div', { key: k }, fi(k, ph, { t, req }))),
            f.proto === 'saml' && <Textarea rows={3} placeholder="SAML IdP Metadata XML or PEM Certificate" aria-label="SAML IdP metadata" className="font-mono" value={f.meta} onChange={onV((v) => up('meta', v))} />,
            bw(sp('Testing Mode until DNS verified'), btn('Register SSO', 'submit', 'p')),
          )}
          {d.sso.length > 0 && sg(d.sso.map((p) => {
            const txt = `dante-verify=${p.tok ?? p.pid}`
            return srs(p.id,
              bw(tx(`${p.domain} · `, sp(p.proto.toUpperCase(), 'mono-sm')), pill(p.ok ? 'Verified · Enforced' : 'Pending DNS · Testing', p.ok ? 'green' : 'amber', true)),
              !p.ok && disc('DNS TXT Record', 'Verify domain',
                dv('stack-sm', dv('code-well', `_dante-sso.${p.domain} TXT "${txt}"`), fl(cp(txt, 'Copy TXT'), btn('Verify DNS', () => void post(`${AS}sso/verify-domain`, { providerId: p.pid }, 'SSO verified.', 'DNS TXT not detected.', load), 'ps'))),
              ),
            )
          }))}
        </>),

        sc(<>
          {bw(hd('SCIM 2.0 Directory Sync', 'Provision seats from Okta or Entra ID.'), pill(ui.scim || hasSso ? 'Active' : 'Ready', ui.scim || hasSso ? 'green' : 'neutral', true))}
          {fld('SCIM 2.0 Base URL', dv('row', <Input id="scim-url" readOnly aria-label="SCIM 2.0 Base URL" className="font-mono flex-1 min-w-0" value={scimUrl} />, cp(scimUrl, 'Copy URL', 'md')))}
          {fl(btn('Generate SCIM Token', () => !needOrg() && orgId && void post(`${AS}scim/generate-token`, { organizationId: orgId, providerId: `scim-${orgId}` }, 'SCIM token generated.', 'Token generation failed.', (data) => { const tok = str(asObj(data), 'scimToken', 'token'); if (tok) upUi('scim', tok) }), 'p'))}
          {ui.scim && secBox('green', 'One-Time SCIM Token', ui.scim, 'Copy Token', () => upUi('scim', null))}
        </>),
      ),
    ),

    !loading && tab === 'api-keys' && sb('Scoped Machine API Keys',
      btn('Create API Key', () => upUi('key', !ui.key), 'p', false, PlusIcon),
      'Least-privilege keys for OBS Studio, CLI, and CI.',
      ui.secret && secBox('amber', 'Copy now — shown once', ui.secret, 'Copy Secret', () => setUi((p) => ({ ...p, secret: null, ack: false })), ui.ack, (v) => upUi('ack', v)),
      drop('Create a scoped API key', `${scopes.length} scopes`, ui.key, (v) => upUi('key', v),
        frm(createKey, 'stack-sm',
          dv('row', fld('Key Label', fi('key', 'OBS Studio Rig A', { req: true, aria: 'API key name' }), ' dapp-grow'), fld('Expiration', sel(f.exp, (v) => up('exp', v as Exp), EXP_SEL, 'API key expiration'), ' dapp-w-sm')),
          f.exp === 'never' && <NoticeBanner tone="info">Non-expiring keys carry higher security risk.</NoticeBanner>,
          flw(sp('Presets:'), ...PRESETS.map(([l, list]) => chip(l, () => setScopes(list)))),
          dv('grid-2', ...SCOPES.map(([id, desc]) => E('label', { key: id, className: 'dapp-callout' }, E('span', { className: 'dapp-flex dapp-gap-2' }, E('input', { type: 'checkbox', checked: scopes.includes(id), onChange: () => setScopes((p) => (p.includes(id) ? p.filter((s) => s !== id) : [...p, id])) }), E('strong', { className: 'mono' }, id)), tx(desc)))),
          fl(btn('Create API Key', 'submit', 'p')),
        ),
      ),
      !d.keys.length ? emp(KeyIcon, 'No machine API keys yet', 'Create a scoped key for OBS Studio or CI.') : sg(d.keys.map((k) =>
        sri(k.id,
          flw(tx(k.name), mBadge(k.prefix), pill(k.scopes.length ? `${k.scopes.length} scopes` : 'Default')),
          sp(`${k.at ? `Created ${formatUtcShort(k.at)}` : 'Active'}${k.used ? ` · Used ${formatUtcShort(k.used)}` : ' · Unused'}${k.exp ? ` · Expires ${formatUtcShort(k.exp)}` : ' · No expiry'}${k.scopes.length ? ` · ${k.scopes.join(', ')}` : ''}`, 'mono-sm tabular'),
          btn('Revoke', () => ask(`Revoke "${k.name}"?`, `Clients using ${k.prefix} will lose access.`, 'Revoke Key', `${AS}api-key/delete`, { keyId: k.id }, 'Revoke failed.', () => { upD('keys', (p) => p.filter((x) => x.id !== k.id)); setMsg(`Revoked "${k.name}".`) }), 'ds', false, undefined, `Revoke ${k.name}`),
        ),
      )),
    ),

    !loading && tab === 'brand-kits' && sb('Channel Brand Kits & Pronunciations',
      <SegmentedMeter value={d.kits.length} max={MAX_KITS} label="Slots" meta={`${d.kits.length} / ${MAX_KITS}`} ariaLabel="Brand kit quota" />,
      undefined,
      dv('brand-split',
        dv('stack',
          !d.kits.length ? emp(OrgIcon, 'No Brand Kits yet', 'Standardize pacing and phonetic cues.') : (
            dv('grid-2', ...d.kits.map((k) =>
              sc(<>
                {bar(k.hex)}
                {srs(undefined, undefined,
                  bw(sp(k.name, 'row-label'), pill(`${k.wpm} WPM`, undefined, false, 'tabular')),
                  bw(fl(E('span', { className: 'dapp-swatch', 'aria-hidden': 'true', style: { background: k.hex } }), mBadge(k.hex.toUpperCase())), cp(k.hex.toUpperCase(), 'Copy Hex')),
                  sp(k.prons.length ? k.prons.map(([a, b]) => `${a} → ${b}`).join(' · ') : 'No custom pronunciations'),
                )}
              </>, 'none', undefined, k.id),
            ))
          ),
          sc(<>
            <h3 className="dapp-section-title">New Channel Brand Kit</h3>
            {frm(createKit, 'stack-sm',
              dv('row', fld('Brand Kit Name', fi('kit', 'YouTube Main 4K', { req: true, aria: 'Brand kit name' }), ' dapp-grow'), fld('Target WPM', <Input type="number" min={80} max={240} aria-label="Target WPM" className="tabular" value={f.wpm} onChange={onV((v) => up('wpm', Number(v) || 145))} />, ' dapp-w-xs')),
              fld('Accent Color', flw(E('input', { type: 'color', 'aria-label': 'Brand accent color', className: 'dapp-swatch', value: hex, onChange: onV((v) => up('hex', v)) }), fi('hex', '#3b5bdb', { aria: 'Brand accent hex', c: 'font-mono w-28' }), pill(ratio >= 4.5 ? `WCAG AA ${ratio}:1` : `Low contrast ${ratio}:1`, ratio >= 4.5 ? 'green' : 'amber', true))),
              dv('stack-sm',
                bw(<Label>Shared Pronunciations</Label>, btn('Add', () => setProns((p) => [...p, { id: `p${Date.now()}${p.length}`, term: '', ph: '' }]), 'ss', false, PlusIcon)),
                ...prons.map((r) => E('div', { key: r.id, className: 'dapp-row' },
                  ti('Term (Dante)', r.term, (v) => setP(r.id, 'term', v)),
                  ti('Phonetic (DAHN-tay)', r.ph, (v) => setP(r.id, 'ph', v)),
                  prons.length > 1 && btn('', () => setProns((p) => p.filter((x) => x.id !== r.id)), 'ds', false, TrashIcon, 'Remove pronunciation'),
                )),
              ),
              fl(btn('Save Brand Kit', 'submit', 'p', d.kits.length >= MAX_KITS)),
            )}
          </>),
        ),
        E('aside', { className: 'dapp-brand-preview', 'aria-label': 'Live teleprompter preview' },
          bar(hex),
          srs(undefined, undefined,
            bw(sp('Live Teleprompter Preview', 'eyebrow'), pill(`${f.wpm} WPM`, undefined, false, 'tabular')),
            dv('row-label', f.kit.trim() || 'Channel Kit Preview'),
            dv('callout', E('strong', { style: { color: hex } }, `[SPEAKABILITY · ${f.wpm} WPM]`), tx('Keep cadence steady and land every Good Take cleanly.')),
            validProns.length ? flw(...validProns.map((p) => mBadge(`${p.term} → ${p.ph}`, p.id))) : sp('Add pronunciations to preview cues.'),
          ),
        ),
      ),
    ),

    !loading && tab === 'audit' && sb('Immutable Audit Log',
      flw(fi('aq', 'Filter actor, action, target…', { t: 'search', c: 'w-56' }), btn('CSV', () => exportAudit('csv'), 'ss', !visLogs.length, DownloadIcon), btn('JSON', () => exportAudit('json'), 'ss', !visLogs.length, DownloadIcon)),
      undefined,
      <TabBar ariaLabel="Audit category" variant="pill" value={ui.cat} onChange={(id) => upUi('cat', id as Cat)} items={CATS} />,
      !visLogs.length ? emp(OrgIcon, 'No matching audit events', 'SSO, NDA, approval, and SCIM events appear here.') : sg(visLogs.map((l) => {
        const details: Pair[] = [
          ['Event ID', l.id], ['Timestamp', l.ts || '—'], ['Actor ID', l.aRaw], ['Target', l.tRaw],
          ...(l.req ? ([['Request ID', l.req]] as Pair[]) : []),
          ...(l.meta ? ([['Metadata', l.meta]] as Pair[]) : []),
        ]
        return disc(
          E('span', { className: 'dapp-flex dapp-wrap dapp-gap-2' }, sp(formatUtcShort(l.ts), 'mono-sm tabular', l.ts), tx(l.actor), pill(l.act, toneOf(l.act, l.st)), sp(l.tgt)),
          l.ip ? mBadge(l.ip.slice(0, 12)) : l.st,
          E('dl', { className: 'dapp-grid-2' }, details.map(([k, v]) => E('div', { key: k }, E('dt', { className: 'dapp-label' }, k), E('dd', { className: 'dapp-mono-sm' }, v)))),
          l.id,
        )
      })),
    ),

    <ConfirmDialog open={dlg !== null} title={dlg?.t ?? 'Confirm'} description={dlg?.d ?? ''} confirmLabel={dlg?.l ?? 'Confirm'} onConfirm={async () => { if (dlg) await dlg.run() }} onCancel={() => setDlg(null)} />,
  )
}
