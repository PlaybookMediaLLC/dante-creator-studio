import { createFileRoute, useNavigate } from '@tanstack/react-router'
import {
  type ButtonHTMLAttributes,
  type InputHTMLAttributes,
  lazy,
  type KeyboardEvent as ReactKeyboardEvent,
  Suspense,
  useCallback,
  useEffect,
  useRef,
  useState,
} from 'react'
import {
  arr,
  asObj,
  CheckIcon,
  CopyButton,
  ExternalLinkIcon,
  formatDuration,
  getJson,
  MoreHorizontalIcon,
  NoticeBanner,
  num,
  PlusIcon,
  postJson,
  SearchIcon,
  SkeletonRows,
  StatusPill,
  str,
} from '../components/app'
import type {
  PlateScriptEditorHandle,
  ScriptDocSnapshot,
  ScriptHookVariant,
  ScriptTitleVariant,
} from '../components/app/PlateScriptEditor'
import { useStudioAppContext } from '../components/studioAppContext'
import { getStudioPageData } from '../server/appSession'

const LazyPlateScriptEditor = import.meta.env.SSR
  ? null
  : lazy(() => import('../components/app/PlateScriptEditor'))

interface StudioScript {
  id: string
  title: string
  project: string
  targetWpm: number
  body: string
  hooks: ScriptHookVariant[]
  titleVariants: ScriptTitleVariant[]
  updatedAt: string
}
type PopoverKind = 'share' | 'menu' | 'emoji' | 'cmdk' | null

const EMOJIS = ['🎬', '🎙️', '📹', '✍️', '⚡', '🔥', '🎯', '📺', '✨', '📋'] as const
const ICONS_KEY = 'dante-studio-icons'
const UNTITLED = 'Untitled Script'
const LOCK = 'SHA-256 Revision Lock'
const ROW = 'dapp-row dapp-gap-2'
const BTW = 'dapp-row-between'
const INP = 'dapp-input'
const MUT = 'dapp-muted'
const TAB = 'tabular'
const B = 'dapp-btn dapp-btn-'
const B_SM = `${B}secondary dapp-btn-sm`
const B_PRI = `${B}primary dapp-btn-sm`
const B_GH = `${B}ghost dapp-btn-sm`

const STARTER: StudioScript = {
  id: 'script-draft-1',
  title: 'Launch Walkthrough Script',
  project: 'YouTube Main',
  targetWpm: 145,
  body: '[SMILE]\n\nWelcome back to the studio.\n\nCut rough-cut editing in half with this workflow.\n\n[PAUSE 2s]\n\n[B-ROLL]\n\nRational timecodes keep every Good Take aligned frame-for-frame.',
  hooks: [
    { id: 'hook-a', label: 'Hook A', text: 'We cut four hours of rough-cut assembly down to twelve minutes.' },
    { id: 'hook-b', label: 'Hook B', text: 'If your prompter and timeline drift apart, here is why.' },
  ],
  titleVariants: [
    {
      id: 'title-yt',
      platform: 'YouTube',
      title: 'How We Cut Rough-Cut Editing in Half With Zero-Drift Timecodes',
      supportingClaimExcerpt: 'Cut rough-cut editing in half',
    },
  ],
  updatedAt: '2026-01-01T00:00:00.000Z',
}

const uid = (p: string) => `${p}-${crypto.randomUUID()}`
const sVal = (v: unknown, fb = '') => (typeof v === 'string' ? v : fb)
const clampWpm = (n: number) => Math.min(240, Math.max(80, Math.round(Number.isFinite(n) && n > 0 ? n : 145)))
const wordsOf = (t: string) =>
  t.replace(/\[[^\]]+\]/g, ' ').replace(/[#>*_`~=-]+/g, ' ').trim().split(/\s+/).filter(Boolean).length
const cuesOf = (t: string) => (t.match(/\[[^\]]+\]/g) ?? []).length
const sig = (s: StudioScript) => JSON.stringify([s.title, s.project, s.targetWpm, s.body, s.hooks, s.titleVariants])
const toMap = (l: StudioScript[]) => Object.fromEntries(l.map((s) => [s.id, s]))
const objArr = (r: Record<string, unknown> | null, k: string) =>
  arr(r, k).map(asObj).filter((x): x is Record<string, unknown> => x !== null)

function parseScripts(payload: unknown): StudioScript[] {
  const o = asObj(payload)
  const raw = arr(o, 'records')
  return (raw.length ? raw : arr(o, 'scripts', 'items')).flatMap((entry) => {
    const e = asObj(entry)
    const k = str(e, 'kind')
    if (!e || (k && k !== 'script')) return []
    const p = asObj(e.payload)
    const r = p ? { ...p, id: str(p, 'id') ?? e.id, updatedAt: str(p, 'updatedAt') ?? e.updatedAt } : e
    const id = str(r, 'id')
    if (!id) return []
    return [{
      id,
      title: sVal(r.title, UNTITLED),
      project: sVal(r.project, 'General'),
      targetWpm: clampWpm(num(r, 'targetWpm', 'targetWPM', 'target_wpm') ?? 145),
      body: sVal(r.body, sVal(r.scriptText)),
      hooks: objArr(r, 'hooks').map((h, i) => ({
        id: str(h, 'id') ?? `hook-${i}`,
        label: sVal(h.label, `Hook ${i + 1}`),
        text: sVal(h.text),
      })),
      titleVariants: objArr(r, 'titleVariants').map((t, i) => ({
        id: str(t, 'id') ?? `title-${i}`,
        platform: str(t, 'platform') ?? 'YouTube',
        title: sVal(t.title),
        supportingClaimExcerpt: sVal(t.supportingClaimExcerpt),
      })),
      updatedAt: str(r, 'updatedAt') ?? new Date().toISOString(),
    }]
  })
}

function Btn({ c = B_SM, ...p }: ButtonHTMLAttributes<HTMLButtonElement> & { c?: string }) {
  return <button type="button" className={c} {...p} />
}

function Txt({
  c = INP,
  onVal,
  ...p
}: Omit<InputHTMLAttributes<HTMLInputElement>, 'onChange'> & { c?: string; onVal: (v: string) => void }) {
  return <input className={c} onChange={(e) => onVal(e.target.value)} {...p} />
}

function StudioSsrPreview({ script, wpm }: { script: StudioScript; wpm: number }) {
  const chunks = script.body.replace(/\r\n?/g, '\n').split('\n\n')
  const bodyLower = script.body.toLowerCase()
  const verified = script.titleVariants.filter((v) => {
    const ex = v.supportingClaimExcerpt.trim()
    return Boolean(ex) && bodyLower.includes(ex.toLowerCase())
  }).length

  return (
    <div className="pl-editor">
      {chunks.map((chunk, idx) => {
        const trimmed = chunk.trim()
        const key = `b-${idx}`
        if (/^---+$/.test(trimmed)) return <hr key={key} className="slate-hr" />
        if (chunk.startsWith('### ')) return <h3 key={key} className="slate-h3">{chunk.slice(4)}</h3>
        if (chunk.startsWith('## ')) return <h2 key={key} className="slate-h2">{chunk.slice(3)}</h2>
        if (chunk.startsWith('# ')) return <h1 key={key} className="slate-h1">{chunk.slice(2)}</h1>
        if (/^> (?:\[!NOTE\]|💡) ?/.test(chunk)) {
          return (
            <div key={key} className="slate-callout">
              <span aria-hidden="true">💡</span>
              <div>{chunk.replace(/^> (?:\[!NOTE\]|💡) ?/, '')}</div>
            </div>
          )
        }
        if (chunk.startsWith('> ')) {
          return <blockquote key={key} className="slate-blockquote">{chunk.replace(/^> /gm, '')}</blockquote>
        }
        if (/^\[[A-Z][A-Za-z0-9 _.:-]{1,47}\]$/.test(trimmed)) {
          const tone = /PAUSE/i.test(trimmed)
            ? ' is-pause'
            : /B-?ROLL/i.test(trimmed)
              ? ' is-broll'
              : /SLOW/i.test(trimmed)
                ? ' is-slow'
                : /SMILE/i.test(trimmed)
                  ? ' is-smile'
                  : /CAM|CUT/i.test(trimmed)
                    ? ' is-cam'
                    : ''
          return (
            <div key={key} className={`slate-cue${tone}`}>
              <span>{trimmed}</span>
            </div>
          )
        }
        return <div key={key} className="slate-p">{chunk}</div>
      })}
      {script.hooks.length > 0 ? (
        <div className="pl-block pl-embed">
          <div className="pl-embed-box">
            <div className="pl-embed-hd">
              <span aria-hidden="true">🪝</span>
              <span className="dapp-grow">
                A/B Hook Variants <span className={`${MUT} ${TAB}`}>{script.hooks.length}</span>
              </span>
              <span className={`${MUT} ${TAB}`}>Target ≤ 5.0s @ {wpm} WPM</span>
            </div>
            <div className="pl-hk-grid">
              {script.hooks.map((h) => {
                const hw = wordsOf(h.text)
                const sec = hw ? Math.round((hw / wpm) * 600) / 10 : 0
                const tone = !hw ? '' : sec <= 5 ? ' g' : sec > 5.5 ? ' a' : ' b'
                return (
                  <div key={h.id} className={`pl-hk${tone}`}>
                    <div className="pl-hk-hd">
                      <span className="pl-inline-inp pl-hk-lbl">{h.label}</span>
                      <span className={`${MUT} ${TAB}`}>
                        {hw ? `~${sec.toFixed(1)}s` : '0.0s'} · {wpm} WPM
                      </span>
                    </div>
                    <div className="pl-hk-body">{h.text}</div>
                  </div>
                )
              })}
            </div>
          </div>
        </div>
      ) : null}
      {script.titleVariants.length > 0 ? (
        <div className="pl-block pl-embed">
          <div className="pl-embed-box pl-embed-db">
            <div className="pl-embed-hd">
              <span aria-hidden="true">🏷</span>
              <span className="dapp-grow">Anti-Clickbait Titles</span>
              <span className={`${MUT} ${TAB}`}>
                {verified}/{script.titleVariants.length} verified
              </span>
            </div>
            <div className="pl-db">
              <div className="pl-db-hd">
                <span>Platform</span>
                <span>Working Title</span>
                <span>Supporting Claim in Script</span>
                <span>Click Promise</span>
                <span />
              </div>
              {script.titleVariants.map((v) => {
                const ex = v.supportingClaimExcerpt.trim()
                const ok = Boolean(ex) && bodyLower.includes(ex.toLowerCase())
                return (
                  <div key={v.id} className="pl-db-row">
                    <span className="pl-db-sel">{v.platform}</span>
                    <span className="pl-inline-inp pl-db-ti">{v.title}</span>
                    <span className="pl-inline-inp pl-db-ex">{v.supportingClaimExcerpt}</span>
                    <StatusPill tone={ok ? 'green' : 'amber'} dot>
                      {ok ? 'Verified' : 'Add excerpt'}
                    </StatusPill>
                    <span />
                  </div>
                )
              })}
            </div>
          </div>
        </div>
      ) : null}
    </div>
  )
}

export const Route = createFileRoute('/app/studio')({
  staleTime: 0,
  loader: () => getStudioPageData(),
  validateSearch: (search: Record<string, unknown>): { script?: string; new?: string } => {
    const out: { script?: string; new?: string } = {}
    const script = typeof search.script === 'string' ? search.script.trim() : ''
    if (script) out.script = script
    if (search.new === '1' || search.new === 1 || search.new === true) out.new = '1'
    return out
  },
  head: () => ({
    meta: [
      { title: 'Scripts Studio — Dante for Creators' },
      { name: 'robots', content: 'noindex, nofollow' },
    ],
  }),
  component: ScriptsStudioPage,
})

function ScriptsStudioPage() {
  const loaderData = Route.useLoaderData()
  const { activeOrg, refreshScripts } = useStudioAppContext()
  const { script: searchScript, new: searchNew } = Route.useSearch()
  const navigate = useNavigate()

  const initialScripts = (() => {
    if (!loaderData.hydrated) return [STARTER]
    const parsed = parseScripts(loaderData.syncData)
    return parsed.length ? parsed : [STARTER]
  })()
  const initialSelectedId =
    searchScript && initialScripts.some((s) => s.id === searchScript)
      ? searchScript
      : (initialScripts[0]?.id ?? STARTER.id)

  const [mounted, setMounted] = useState(false)
  const [loading, setLoading] = useState(!loaderData.hydrated)
  const [scripts, setScripts] = useState<StudioScript[]>(initialScripts)
  const [saved, setSaved] = useState<Record<string, StudioScript>>(() => toMap(initialScripts))
  const [selectedId, setSelectedId] = useState(initialSelectedId)
  const hydratedOrgRef = useRef<string | null | undefined>(
    loaderData.hydrated ? loaderData.orgId : undefined,
  )
  const [fullWidth, setFullWidth] = useState(true)
  const [rawMode, setRawMode] = useState(false)
  const [plateSyncKey, setPlateSyncKey] = useState(0)
  const [popover, setPopover] = useState<PopoverKind>(null)
  const [cmdQuery, setCmdQuery] = useState('')
  const [cmdProj, setCmdProj] = useState('All')
  const [cmdIdx, setCmdIdx] = useState(0)
  const [icons, setIcons] = useState<Record<string, string>>({})
  const [busy, setBusy] = useState<'sync' | 'review' | null>(null)
  const [notice, setNotice] = useState<{ tone: 'info' | 'success' | 'error'; text: string } | null>(null)
  const [approval, setApproval] = useState<{ path: string; url: string; hash: string | null } | null>(null)

  const epochRef = useRef(0)
  const inFlightSyncRef = useRef(false)
  const titleRef = useRef<HTMLTextAreaElement | null>(null)
  const plateRef = useRef<PlateScriptEditorHandle | null>(null)
  const rawRef = useRef<HTMLTextAreaElement | null>(null)
  const shareWrapRef = useRef<HTMLDivElement | null>(null)
  const menuWrapRef = useRef<HTMLDivElement | null>(null)
  const emojiWrapRef = useRef<HTMLDivElement | null>(null)
  const autoFailedSigRef = useRef<string | null>(null)
  const handledNewRef = useRef(false)
  const searchScriptRef = useRef(searchScript)
  searchScriptRef.current = searchScript
  const searchNewRef = useRef(searchNew)
  searchNewRef.current = searchNew
  const activeOrgIdRef = useRef(activeOrg?.id)
  activeOrgIdRef.current = activeOrg?.id

  useEffect(() => {
    setMounted(true)
    try {
      const raw = window.localStorage.getItem(ICONS_KEY)
      const parsed = raw ? asObj(JSON.parse(raw)) : null
      if (!parsed) return
      const clean: Record<string, string> = {}
      for (const [k, v] of Object.entries(parsed)) {
        if (typeof v === 'string' && v.trim()) clean[k] = v
      }
      setIcons(clean)
    } catch {
      // Ignore storage errors in private browsing.
    }
  }, [])

  useEffect(() => {
    const targetOrg = activeOrg?.id ?? null
    if (hydratedOrgRef.current !== undefined && hydratedOrgRef.current === targetOrg) return
    hydratedOrgRef.current = undefined
    let alive = true
    const epoch = ++epochRef.current
    inFlightSyncRef.current = false
    const ctrl = new AbortController()
    setLoading(true)
    setApproval(null)
    setNotice(null)
    setPopover(null)
    autoFailedSigRef.current = null
    const q = activeOrg?.id ? `?orgId=${encodeURIComponent(activeOrg.id)}` : ''
    void getJson(`/api/v1/sync${q}`, { signal: ctrl.signal }).then((res) => {
      if (!alive || ctrl.signal.aborted || epochRef.current !== epoch) return
      if (!res.ok) {
        setNotice({ tone: 'error', text: res.error ?? 'Could not load synced Scripts.' })
      }
      const parsed = res.ok ? parseScripts(res.data) : []
      const next = parsed.length ? parsed : [STARTER]
      setScripts(next)
      setSaved(toMap(next))
      const requested = searchScriptRef.current
      const pick =
        requested && next.some((s) => s.id === requested) ? requested : (next[0]?.id ?? STARTER.id)
      setSelectedId(pick)
      setLoading(false)
      if (searchNewRef.current !== '1' && requested !== pick) {
        void navigate({ to: '/app/studio', search: { script: pick, new: undefined }, replace: true })
      }
    })
    return () => { alive = false; ctrl.abort() }
  }, [activeOrg?.id, navigate])

  const cur = scripts.find((s) => s.id === selectedId) ?? scripts[0] ?? STARTER
  const curRef = useRef(cur)
  curRef.current = cur

  const projects = Array.from(new Set(scripts.map((s) => s.project.trim()).filter(Boolean)))
  const base = saved[cur.id]
  const dirty = !loading && (!base || sig(cur) !== sig(base))
  const wpm = clampWpm(cur.targetWpm)
  const words = wordsOf(cur.body)
  const cues = cuesOf(cur.body)
  const curIcon = icons[cur.id] ?? ''
  const isUntouchedBlank =
    !base &&
    cur.title === UNTITLED &&
    cur.body.trim() === '' &&
    cur.hooks.length === 0 &&
    cur.titleVariants.length === 0

  const update = useCallback((p: Partial<StudioScript>) => {
    const id = curRef.current.id
    const updatedAt = new Date().toISOString()
    setScripts((prev) => prev.map((s) => (s.id === id ? { ...s, ...p, updatedAt } : s)))
  }, [])

  const handlePlateDocument = useCallback((targetId: string, doc: ScriptDocSnapshot) => {
    setScripts((prev) => {
      const target = prev.find((s) => s.id === targetId)
      if (!target) return prev
      if (
        target.body === doc.body &&
        JSON.stringify(target.hooks) === JSON.stringify(doc.hooks) &&
        JSON.stringify(target.titleVariants) === JSON.stringify(doc.titleVariants)
      ) {
        return prev
      }
      const updatedAt = new Date().toISOString()
      return prev.map((s) =>
        s.id === targetId
          ? { ...s, body: doc.body, hooks: doc.hooks, titleVariants: doc.titleVariants, updatedAt }
          : s,
      )
    })
  }, [])

  const selectScript = useCallback(
    (id: string) => {
      setSelectedId(id)
      setApproval(null)
      setPopover(null)
      autoFailedSigRef.current = null
      void navigate({ to: '/app/studio', search: { script: id, new: undefined }, replace: true })
    },
    [navigate],
  )

  const createBlankScript = useCallback(
    (source?: StudioScript) => {
      const id = uid('script')
      const baseScript = source ?? curRef.current
      const created: StudioScript = source
        ? {
            ...source,
            id,
            title: `${source.title || UNTITLED} (Copy)`,
            hooks: source.hooks.map((h) => ({ ...h, id: uid('hook') })),
            titleVariants: source.titleVariants.map((t) => ({ ...t, id: uid('title') })),
            updatedAt: new Date().toISOString(),
          }
        : {
            id,
            title: UNTITLED,
            project: baseScript.project || 'Main Channel',
            targetWpm: 145,
            body: '',
            hooks: [],
            titleVariants: [],
            updatedAt: new Date().toISOString(),
          }
      setScripts((prev) => [created, ...prev])
      setSelectedId(id)
      setApproval(null)
      setNotice(null)
      setPopover(null)
      autoFailedSigRef.current = null
      void navigate({ to: '/app/studio', search: { script: id, new: undefined }, replace: true })
    },
    [navigate],
  )

  useEffect(() => {
    if (loading) return
    if (searchNew === '1') {
      if (!handledNewRef.current) {
        handledNewRef.current = true
        createBlankScript()
      }
      return
    }
    handledNewRef.current = false
    if (searchScript && searchScript !== selectedId && scripts.some((s) => s.id === searchScript)) {
      setSelectedId(searchScript)
      setApproval(null)
      autoFailedSigRef.current = null
    }
  }, [loading, searchNew, searchScript, selectedId, scripts, createBlankScript])

  useEffect(() => {
    if (loading) return
    const el = titleRef.current
    if (!el || cur.title.length < 0 || (!fullWidth && !cur.id)) return
    el.style.height = 'auto'
    el.style.height = `${el.scrollHeight}px`
  }, [cur.title, cur.id, fullWidth, loading])

  const syncScript = useCallback(
    async (quiet: boolean) => {
      if (inFlightSyncRef.current) return
      inFlightSyncRef.current = true
      const epoch = epochRef.current
      const current = curRef.current
      const clamped = clampWpm(current.targetWpm)
      const snap = clamped === current.targetWpm ? current : { ...current, targetWpm: clamped }
      if (clamped !== current.targetWpm) update({ targetWpm: clamped })
      if (!quiet) autoFailedSigRef.current = null
      setBusy('sync')
      if (!quiet) setNotice(null)
      const orgId = activeOrgIdRef.current
      const q = orgId ? `?orgId=${encodeURIComponent(orgId)}` : ''
      try {
        const res = await postJson(
          `/api/v1/sync${q}`,
          { records: [{ id: snap.id, kind: 'script', payload: snap, updatedAt: snap.updatedAt, revisionSeq: 0 }] },
          { fallbackError: 'Saved locally; cloud sync unavailable.' },
        )
        if (epochRef.current !== epoch) return
        if (res.ok) {
          setSaved((prev) => ({ ...prev, [snap.id]: snap }))
          autoFailedSigRef.current = null
          void refreshScripts()
          if (!quiet) setNotice(null)
        } else {
          if (quiet) autoFailedSigRef.current = sig(snap)
          setNotice({ tone: res.status === 0 ? 'error' : 'info', text: res.error ?? 'Saved locally.' })
        }
      } finally {
        inFlightSyncRef.current = false
        if (epochRef.current === epoch) setBusy(null)
      }
    },
    [refreshScripts, update],
  )

  useEffect(() => {
    if (loading || !dirty || busy !== null || isUntouchedBlank) return
    const curSig = sig(cur)
    if (autoFailedSigRef.current === curSig) return
    const timer = window.setTimeout(() => void syncScript(true), 1500)
    return () => window.clearTimeout(timer)
  }, [loading, dirty, busy, isUntouchedBlank, cur, syncScript])

  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      if (e.key === 'Escape' && popover) {
        setPopover(null)
        return
      }
      if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === 'k') {
        e.preventDefault()
        setCmdQuery('')
        setCmdProj('All')
        setCmdIdx(0)
        setPopover((p) => (p === 'cmdk' ? null : 'cmdk'))
      } else if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === 's') {
        e.preventDefault()
        if (!loading && busy === null && !inFlightSyncRef.current) void syncScript(false)
      }
    }
    window.addEventListener('keydown', onKey)
    return () => window.removeEventListener('keydown', onKey)
  }, [popover, loading, busy, syncScript])

  useEffect(() => {
    if (!popover || popover === 'cmdk') return
    const activeWrap =
      popover === 'share'
        ? shareWrapRef
        : popover === 'menu'
          ? menuWrapRef
          : emojiWrapRef
    const onDown = (e: PointerEvent) => {
      const target = e.target as Node | null
      if (!target || activeWrap.current?.contains(target)) return
      setPopover(null)
    }
    document.addEventListener('pointerdown', onDown)
    return () => document.removeEventListener('pointerdown', onDown)
  }, [popover])

  const setScriptIcon = (emoji: string | null) => {
    setIcons((prev) => {
      const next = { ...prev }
      if (emoji) next[cur.id] = emoji
      else delete next[cur.id]
      try { window.localStorage.setItem(ICONS_KEY, JSON.stringify(next)) } catch {}
      return next
    })
    setPopover(null)
  }

  const handleDiscard = () => {
    if (busy !== null) return
    setPopover(null)
    if (base) {
      setScripts((prev) => prev.map((s) => (s.id === base.id ? base : s)))
      setPlateSyncKey((k) => k + 1)
      setNotice({ tone: 'info', text: 'Discarded unsaved edits.' })
      return
    }
    const rest = scripts.filter((s) => s.id !== cur.id)
    const next = rest.length ? rest : [STARTER]
    const nextId = next[0]?.id ?? STARTER.id
    setScripts(next)
    if (!rest.length) setSaved(toMap(next))
    setSelectedId(nextId)
    setPlateSyncKey((k) => k + 1)
    setApproval(null)
    setNotice({ tone: 'info', text: 'Discarded draft Script.' })
    void navigate({ to: '/app/studio', search: { script: nextId, new: undefined }, replace: true })
  }

  const handleApproval = async () => {
    const epoch = epochRef.current
    const current = curRef.current
    const clamped = clampWpm(current.targetWpm)
    const snap = clamped === current.targetWpm ? current : { ...current, targetWpm: clamped }
    if (clamped !== current.targetWpm) update({ targetWpm: clamped })
    setBusy('review')
    setNotice(null)
    setApproval(null)
    try {
      const res = await postJson(
        '/api/v1/reviews',
        {
          revision: {
            scriptId: snap.id,
            title: snap.title,
            body: snap.body,
            version: 1,
            metadata: {
              workingTitle: snap.titleVariants[0]?.title || snap.title,
              project: snap.project,
              targetWpm: String(snap.targetWpm),
            },
          },
        },
        { fallbackError: 'Could not create Client Approval Link.' },
      )
      if (epochRef.current !== epoch || curRef.current.id !== snap.id) return
      const rec = asObj(res.data)
      const token = str(rec, 'token')
      if (res.ok && token) {
        const path = `/review/${encodeURIComponent(token)}`
        setApproval({
          path,
          url: typeof window !== 'undefined' ? `${window.location.origin}${path}` : path,
          hash: str(rec, 'revisionHash', 'revision_hash', 'scriptSha256', 'sha256') ?? null,
        })
      } else {
        setNotice({ tone: 'error', text: res.error ?? 'Could not create Client Approval Link.' })
      }
    } finally {
      if (epochRef.current === epoch) setBusy(null)
    }
  }

  const handleCopyMarkdown = () => {
    const md = `# ${cur.title || UNTITLED}\n\n${cur.body}`
    if (typeof navigator !== 'undefined' && navigator.clipboard) {
      void navigator.clipboard
        .writeText(md)
        .then(() => setNotice({ tone: 'success', text: 'Copied Script Markdown to clipboard.' }))
        .catch(() => setNotice({ tone: 'error', text: 'Could not copy Markdown to clipboard.' }))
    }
    setPopover(null)
  }

  const toggleRawMode = () => {
    setRawMode((prev) => {
      if (prev) setPlateSyncKey((k) => k + 1)
      return !prev
    })
    setPopover(null)
  }

  const qLower = cmdQuery.trim().toLowerCase()
  const activeCmdProj = cmdProj === 'All' || projects.includes(cmdProj) ? cmdProj : 'All'
  const cmdScripts = scripts.filter(
    (s) =>
      (activeCmdProj === 'All' || s.project.trim() === activeCmdProj) &&
      (!qLower || `${s.title}\n${s.project}\n${s.body}`.toLowerCase().includes(qLower)),
  )
  const safeCmdIdx = cmdScripts.length ? Math.min(cmdIdx, cmdScripts.length - 1) : 0

  const handleCmdKeyDown = (e: ReactKeyboardEvent<HTMLInputElement>) => {
    if (e.key === 'ArrowDown' && cmdScripts.length) {
      e.preventDefault()
      setCmdIdx((i) => (i + 1) % cmdScripts.length)
    } else if (e.key === 'ArrowUp' && cmdScripts.length) {
      e.preventDefault()
      setCmdIdx((i) => (i - 1 + cmdScripts.length) % cmdScripts.length)
    } else if (e.key === 'Enter' && cmdScripts[safeCmdIdx]) {
      e.preventDefault()
      selectScript(cmdScripts[safeCmdIdx].id)
    }
  }

  return (
    <div className="pl-shell">
      <header className="pl-topbar">
        <Btn
          c={`${B_GH} pl-crumb`}
          aria-label="Open Quick Script Switcher"
          aria-haspopup="dialog"
          title="Quick Script Switcher (⌘K)"
          onClick={() => {
            setCmdQuery('')
            setCmdProj('All')
            setCmdIdx(0)
            setPopover('cmdk')
          }}
        >
          {curIcon ? <span aria-hidden="true">{curIcon}</span> : null}
          <span className={MUT}>{cur.project || 'General'}</span>
          <span className={MUT} aria-hidden="true">/</span>
          <span className="cs-ell">{cur.title || UNTITLED}</span>
          <span className="dapp-mono-pill">⌘K</span>
        </Btn>

        <div className={ROW}>
          <span className={MUT} role="status">
            {loading ? 'Loading…' : busy === 'sync' ? 'Saving…' : dirty ? 'Unsaved' : 'Saved'}
          </span>

          <div ref={shareWrapRef} className="pl-block">
            <Btn
              c={approval ? B_SM : B_GH}
              aria-haspopup="dialog"
              aria-expanded={popover === 'share'}
              onClick={() => setPopover((p) => (p === 'share' ? null : 'share'))}
            >
              Share
            </Btn>
            {popover === 'share' ? (
              <div className="pl-pop" role="dialog" aria-label="Client Approval Link">
                <div className={BTW}>
                  <strong className="dapp-row-label">Client Approval Link</strong>
                  <StatusPill tone={approval ? 'green' : 'neutral'} dot>
                    {approval ? 'SHA-256 Locked' : 'Draft'}
                  </StatusPill>
                </div>
                {approval ? (
                  <>
                    <div className="dapp-code-well">{approval.url}</div>
                    <span className="dapp-mono-pill" title={approval.hash ?? LOCK}>
                      {approval.hash ? `${LOCK} · ${approval.hash.slice(0, 12)}` : LOCK}
                    </span>
                    <div className={ROW}>
                      <CopyButton value={approval.url} label="Copy Link" copiedLabel="Copied" size="sm" />
                      <a href={approval.path} target="_blank" rel="noopener noreferrer" className={B_SM}>
                        Open Review
                        <ExternalLinkIcon />
                      </a>
                      <Btn c={B_GH} disabled={busy !== null} onClick={() => void handleApproval()}>
                        {busy === 'review' ? 'Generating…' : 'Regenerate'}
                      </Btn>
                    </div>
                  </>
                ) : (
                  <>
                    <p className={MUT}>
                      Generate a read-only, no-login review link sealed with a SHA-256 Revision Lock.
                    </p>
                    <Btn c={B_PRI} disabled={busy !== null || loading} onClick={() => void handleApproval()}>
                      {busy === 'review' ? 'Generating…' : 'Generate Client Approval Link'}
                    </Btn>
                  </>
                )}
              </div>
            ) : null}
          </div>

          <Btn
            c={dirty ? B_PRI : B_GH}
            disabled={busy !== null || loading}
            title="Save & Sync Script (⌘S)"
            onClick={() => void syncScript(false)}
          >
            {busy === 'sync' ? 'Saving…' : 'Save'}
          </Btn>

          <div ref={menuWrapRef} className="pl-block">
            <Btn
              c={B_GH}
              aria-label="Script options"
              aria-haspopup="menu"
              aria-expanded={popover === 'menu'}
              onClick={() => setPopover((p) => (p === 'menu' ? null : 'menu'))}
            >
              <MoreHorizontalIcon />
            </Btn>
            {popover === 'menu' ? (
              <div className="pl-pop sm" role="menu" aria-label="Script options">
                <Btn c="pl-slash-item" role="menuitem" onClick={() => createBlankScript()}>
                  <PlusIcon />
                  New Script
                </Btn>
                <Btn
                  c="pl-slash-item"
                  role="menuitemcheckbox"
                  aria-checked={fullWidth}
                  onClick={() => { setFullWidth((w) => !w); setPopover(null) }}
                >
                  <span className="dapp-grow">Full width</span>
                  {fullWidth ? <CheckIcon /> : null}
                </Btn>
                <Btn
                  c="pl-slash-item"
                  role="menuitemcheckbox"
                  aria-checked={rawMode}
                  onClick={toggleRawMode}
                >
                  <span className="dapp-grow">Raw Markdown view</span>
                  {rawMode ? <CheckIcon /> : null}
                </Btn>
                <Btn c="pl-slash-item" role="menuitem" onClick={handleCopyMarkdown}>
                  Copy Markdown
                </Btn>
                <Btn c="pl-slash-item" role="menuitem" onClick={() => createBlankScript(cur)}>
                  Duplicate Script
                </Btn>
                <Btn
                  c="pl-slash-item"
                  role="menuitem"
                  disabled={!dirty || busy !== null}
                  onClick={handleDiscard}
                >
                  Discard edits
                </Btn>
              </div>
            ) : null}
          </div>
        </div>
      </header>

      <div className={fullWidth ? 'pl-page' : 'pl-page is-narrow'}>
        {notice ? (
          <div className="dapp-stack-sm">
            <NoticeBanner tone={notice.tone}>{notice.text}</NoticeBanner>
          </div>
        ) : null}

        {loading ? (
          <SkeletonRows rows={6} />
        ) : (
          <>
            <div className="pl-hero">
              <div ref={emojiWrapRef} className="pl-block">
                {curIcon ? (
                  <button
                    type="button"
                    className="pl-icon-btn"
                    aria-label="Change Script icon"
                    aria-haspopup="dialog"
                    aria-expanded={popover === 'emoji'}
                    onClick={() => setPopover((p) => (p === 'emoji' ? null : 'emoji'))}
                  >
                    {curIcon}
                  </button>
                ) : null}

                <div className="pl-hover-bar">
                  <Btn
                    c={B_GH}
                    aria-haspopup="dialog"
                    onClick={() => setPopover((p) => (p === 'emoji' ? null : 'emoji'))}
                  >
                    {curIcon ? 'Change icon' : 'Add icon'}
                  </Btn>
                  <Btn c={B_GH} onClick={() => setFullWidth((w) => !w)}>
                    {fullWidth ? 'Centered width' : 'Full width'}
                  </Btn>
                  <Btn c={B_GH} onClick={toggleRawMode}>
                    {rawMode ? 'Rich editor' : 'Raw Markdown'}
                  </Btn>
                  {!rawMode ? (
                    <>
                      <Btn c={B_GH} onClick={() => plateRef.current?.insertHooksBlock()}>
                        + A/B Hooks
                      </Btn>
                      <Btn c={B_GH} onClick={() => plateRef.current?.insertTitlesDb()}>
                        + Click Promise
                      </Btn>
                    </>
                  ) : null}
                </div>

                {popover === 'emoji' ? (
                  <div className="pl-emoji-pop" role="dialog" aria-label="Choose Script icon">
                    {EMOJIS.map((em) => (
                      <button
                        key={em}
                        type="button"
                        className="pl-tb-btn"
                        aria-label={`Select ${em} icon`}
                        onClick={() => setScriptIcon(em)}
                      >
                        {em}
                      </button>
                    ))}
                    {curIcon ? (
                      <Btn c={`${B_GH} pl-emoji-rm`} onClick={() => setScriptIcon(null)}>
                        Remove
                      </Btn>
                    ) : null}
                  </div>
                ) : null}
              </div>

              <textarea
                ref={titleRef}
                id="script-title"
                rows={1}
                aria-label="Script Title"
                placeholder={UNTITLED}
                className="pl-title"
                value={cur.title}
                onChange={(e) => update({ title: e.target.value })}
                onKeyDown={(e) => {
                  if (e.key === 'Enter') {
                    e.preventDefault()
                    if (rawMode) rawRef.current?.focus()
                    else plateRef.current?.focusStart()
                  }
                }}
              />
            </div>

            <div className="pl-props">
              <div className="pl-prop">
                <label htmlFor="script-project" className="pl-prop-k">Project</label>
                <div className="pl-prop-v">
                  <Txt
                    id="script-project"
                    list="dante-studio-projects"
                    placeholder="Add Project…"
                    c="pl-inline-inp dapp-grow"
                    value={cur.project}
                    onVal={(project) => update({ project })}
                  />
                  <datalist id="dante-studio-projects">
                    {projects.map((p) => <option key={p} value={p} />)}
                  </datalist>
                </div>
              </div>

              <div className="pl-prop">
                <label htmlFor="script-wpm" className="pl-prop-k">Target Pace</label>
                <div className="pl-prop-v">
                  <Txt
                    id="script-wpm"
                    type="number"
                    min={80}
                    max={240}
                    c={`pl-inline-inp dapp-w-xs ${TAB}`}
                    value={cur.targetWpm || ''}
                    onVal={(v) => update({ targetWpm: v === '' ? 0 : Number(v) })}
                    onBlur={() => update({ targetWpm: clampWpm(cur.targetWpm) })}
                  />
                  <span className={MUT}>WPM</span>
                  <span className={`${MUT} ${TAB}`}>
                    Speakability est. {formatDuration(words, wpm)} · {words} spoken words
                  </span>
                </div>
              </div>

              <div className="pl-prop">
                <span className="pl-prop-k">Stage Cues</span>
                <div className="pl-prop-v">
                  <span className={TAB}>{cues} stage cues</span>
                  <span className={MUT}>Type / in editor</span>
                </div>
              </div>

              <div className="pl-prop">
                <span className="pl-prop-k">Revision Lock</span>
                <div className="pl-prop-v">
                  <Btn c={B_GH} aria-haspopup="dialog" onClick={() => setPopover('share')}>
                    <StatusPill tone={approval ? 'green' : 'neutral'} dot>
                      {approval ? 'SHA-256 Locked' : 'Draft'}
                    </StatusPill>
                  </Btn>
                </div>
              </div>
            </div>

            {rawMode ? (
              <textarea
                ref={rawRef}
                id="script-body"
                rows={16}
                aria-label="Raw Markdown Script Body"
                placeholder="Write Markdown and [STAGE CUES]…"
                className="dapp-textarea mono"
                value={cur.body}
                onChange={(e) => update({ body: e.target.value })}
              />
            ) : mounted && LazyPlateScriptEditor ? (
              <Suspense fallback={<StudioSsrPreview script={cur} wpm={wpm} />}>
                <LazyPlateScriptEditor
                  scriptId={cur.id}
                  initialBody={cur.body}
                  initialHooks={cur.hooks}
                  initialTitles={cur.titleVariants}
                  targetWpm={wpm}
                  bodyText={cur.body}
                  syncKey={plateSyncKey}
                  onDocumentChange={handlePlateDocument}
                  editorRef={plateRef}
                />
              </Suspense>
            ) : (
              <StudioSsrPreview script={cur} wpm={wpm} />
            )}
          </>
        )}
      </div>

      {popover === 'cmdk' ? (
        <div
          className="pl-cmdk-bd"
          role="dialog"
          aria-modal="true"
          aria-label="Quick Script Switcher"
          onPointerDown={(e) => {
            if (e.target === e.currentTarget) setPopover(null)
          }}
        >
          <div className="pl-cmdk">
            <div className="dapp-flex dapp-gap-2">
              <SearchIcon className={MUT} />
              <Txt
                type="search"
                autoFocus
                aria-label="Search Scripts"
                placeholder="Search Scripts or Projects…"
                c={`${INP} dapp-grow`}
                value={cmdQuery}
                onVal={(v) => {
                  setCmdQuery(v)
                  setCmdIdx(0)
                }}
                onKeyDown={handleCmdKeyDown}
              />
              <Btn onClick={() => createBlankScript()}>
                <PlusIcon />
                New Script
              </Btn>
            </div>

            {projects.length > 0 ? (
              <div className="dapp-wrap dapp-gap-2">
                {['All', ...projects].map((p) => (
                  <Btn
                    key={p}
                    aria-pressed={activeCmdProj === p}
                    c={activeCmdProj === p ? B_PRI : B_SM}
                    onClick={() => {
                      setCmdProj(p)
                      setCmdIdx(0)
                    }}
                  >
                    {p}
                  </Btn>
                ))}
              </div>
            ) : null}

            <div className="cs-sl">
              {!cmdScripts.length ? (
                <div className="dapp-callout">
                  <strong>No matching Scripts</strong>
                  <Btn onClick={() => { setCmdQuery(''); setCmdProj('All'); setCmdIdx(0) }}>
                    Reset filters
                  </Btn>
                </div>
              ) : (
                cmdScripts.map((s, idx) => {
                  const on = s.id === cur.id
                  const focused = idx === safeCmdIdx
                  const w = wordsOf(s.body)
                  return (
                    <Btn
                      key={s.id}
                      aria-current={on ? 'true' : undefined}
                      c={`dapp-list-item${on || focused ? ' is-active' : ''}`}
                      onMouseEnter={() => setCmdIdx(idx)}
                      onClick={() => selectScript(s.id)}
                    >
                      <span className="dapp-row-label cs-ell">
                        {icons[s.id] ? `${icons[s.id]} ` : ''}
                        {s.title || UNTITLED}
                      </span>
                      <span className={`${MUT} ${TAB} cs-ell`}>
                        {s.project || 'General'} · {w} words · {formatDuration(w, clampWpm(s.targetWpm))}
                      </span>
                    </Btn>
                  )
                })
              )}
            </div>
          </div>
        </div>
      ) : null}
    </div>
  )
}
