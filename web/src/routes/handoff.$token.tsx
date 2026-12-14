import { createFileRoute } from '@tanstack/react-router'
import { type CSSProperties, useEffect, useState } from 'react'
import { arr, asObj, getJson, num, str } from '../components/app/apiClient'
import { appUi } from '../components/studioAppContext'

type HandoffFormat = 'fcpxml' | 'edl' | 'csv' | 'srt' | 'vtt'

interface HandoffMarker {
  id: string
  timecode: string
  kind: 'Good Take' | 'Retake' | 'Note'
  note: string
}

interface HandoffPackPayload {
  scriptTitle: string
  project: string
  frameRateLabel: string
  rationalTimebase: string
  startTimecode: string
  dropFrame: boolean
  roughCutDurationSaved: string
  takeCount: number
  goodTakeCount: number
  revisionSha256?: string
  downloads: Partial<Record<HandoffFormat, string>>
  markers: HandoffMarker[]
}

const FORMATS: ReadonlyArray<[HandoffFormat, string, string, string]> = [
  ['fcpxml', 'Final Cut Pro XML', '.fcpxml', 'Final Cut Pro & DaVinci Resolve'],
  ['edl', 'CMX 3600 EDL', '.edl', 'DaVinci Resolve, Avid & Premiere'],
  ['csv', 'Premiere Pro CSV', '.csv', 'Adobe Premiere Pro Markers'],
  ['srt', 'SubRip Captions', '.srt', 'Universal NLE & YouTube'],
  ['vtt', 'WebVTT Captions', '.vtt', 'Web Players & Social'],
]

const CTRL_RE = /[\u0000-\u0020\u007f]/
const UNSAFE_PATH_RE = /\\|%(?:2[ef]|5c|25(?:2[ef]|5c))|(?:^|\/)\.\.?(?:\/|$)/i
const R2_SUFFIX = '.r2.cloudflarestorage.com'

export function sanitizeHandoffDownloadUrl(raw: string | undefined): string | null {
  if (!raw) return null
  const s = raw.trim()
  if (!s || CTRL_RE.test(s) || s.includes('\\')) return null
  if (s.startsWith('/')) {
    if (s.startsWith('//') || !s.startsWith('/api/v1/handoff/') || UNSAFE_PATH_RE.test(s)) return null
    try {
      const u = new URL(s, 'https://creators.usedante.app')
      if (u.origin !== 'https://creators.usedante.app' || !u.pathname.startsWith('/api/v1/handoff/') || UNSAFE_PATH_RE.test(u.pathname)) return null
      return `${u.pathname}${u.search}`
    } catch { return null }
  }
  try {
    const u = new URL(s)
    const host = u.hostname.toLowerCase()
    const okHost =
      host === 'creators.usedante.app' ||
      host === 'api.usedante.app' ||
      (host.endsWith(R2_SUFFIX) && host.length > R2_SUFFIX.length && !host.startsWith('.'))
    if (u.protocol !== 'https:' || u.username || u.password || (u.port && u.port !== '443') || !host || host.endsWith('.') || !okHost || UNSAFE_PATH_RE.test(u.pathname)) return null
    return u.toString()
  } catch { return null }
}

const inferFmt = (fn: string): HandoffFormat | null =>
  FORMATS.find(([, , ext]) => fn.trim().toLowerCase().endsWith(ext))?.[0] ?? null

export function normalizeHandoff(raw: unknown, token?: string): HandoffPackPayload | null {
  const rec = asObj(raw)
  if (!rec) return null
  const p = asObj(rec.handoff) ?? asObj(rec.pack) ?? rec
  const dlObj = asObj(p.downloads) ?? {}
  const downloads: Partial<Record<HandoffFormat, string>> = {}

  for (const [fmt] of FORMATS) {
    const ok = typeof dlObj[fmt] === 'string' ? sanitizeHandoffDownloadUrl(dlObj[fmt]) : null
    if (ok) downloads[fmt] = ok
  }
  if (token) {
    const enc = encodeURIComponent(token)
    for (const e of arr(p, 'inlineFiles')) {
      const fn = str(asObj(e), 'filename')?.trim()
      const fmt = fn ? inferFmt(fn) : null
      const ok = fn && fmt ? sanitizeHandoffDownloadUrl(`/api/v1/handoff/${enc}?file=${encodeURIComponent(fn)}`) : null
      if (fmt && ok) downloads[fmt] = ok
    }
  }
  for (const e of arr(p, 'r2Assets')) {
    const a = asObj(e)
    const fn = str(a, 'filename', 'objectKey')?.trim()
    const fmt = fn ? inferFmt(fn) : null
    const ok = fmt ? sanitizeHandoffDownloadUrl(str(a, 'downloadUrl', 'download_url')) : null
    if (fmt && ok) downloads[fmt] = ok
  }

  return {
    scriptTitle: str(p, 'scriptTitle', 'script_title') ?? 'Editor Handoff Pack',
    project: str(p, 'project') ?? 'Studio Production',
    frameRateLabel: str(p, 'frameRateLabel', 'fps') ?? '23.976 fps',
    rationalTimebase: str(p, 'rationalTimebase', 'rational_timebase') ?? '1001/24000s',
    startTimecode: str(p, 'startTimecode', 'start_tc') ?? '01:00:00:00',
    dropFrame: Boolean(p.dropFrame ?? p.drop_frame ?? false),
    roughCutDurationSaved: str(p, 'roughCutDurationSaved', 'rough_cut_duration_saved') ?? '0m 00s',
    takeCount: num(p, 'takeCount', 'take_count') ?? 0,
    goodTakeCount: num(p, 'goodTakeCount', 'good_take_count') ?? 0,
    revisionSha256: str(p, 'revisionSha256', 'revision_sha256'),
    downloads,
    markers: arr(p, 'markers')
      .map(asObj)
      .filter((m): m is Record<string, unknown> => m !== null)
      .map((m, i) => ({
        id: typeof m.id === 'string' ? m.id : `marker-${i}`,
        timecode: String(m.timecode ?? '01:00:00:00'),
        kind: m.kind === 'Good Take' || m.kind === 'Retake' ? m.kind : 'Note',
        note: String(m.note ?? m.label ?? ''),
      })),
  }
}

const S: Record<string, CSSProperties> = {
  narrow: { maxWidth: 820, margin: '48px auto', padding: '0 20px' },
  page: { maxWidth: 960, margin: '36px auto 64px', padding: '0 20px' },
  h1: { fontSize: 'var(--text-xl)', marginTop: 4 },
  h2: { fontSize: 'var(--text-lg)' },
  xs: { fontSize: 'var(--text-xs)' },
  g8: { display: 'grid', gap: 8 },
}

export const Route = createFileRoute('/handoff/$token')({
  head: () => ({
    meta: [
      { title: 'Zero-Drift Editor Handoff Pack — Dante for Creators' },
      { name: 'robots', content: 'noindex, nofollow' },
      { name: 'referrer', content: 'no-referrer' },
    ],
  }),
  component: EditorHandoffPackPage,
})

function EditorHandoffPackPage() {
  const { token } = Route.useParams()
  const [pack, setPack] = useState<HandoffPackPayload | null>(null)
  const [loading, setLoading] = useState(true)
  const [errorMsg, setErrorMsg] = useState<string | null>(null)
  const [note, setNote] = useState<string | null>(null)

  useEffect(() => {
    let active = true
    const ctrl = new AbortController()
    setPack(null); setNote(null); setLoading(true); setErrorMsg(null)
    void getJson(`/api/v1/handoff/${encodeURIComponent(token)}`, { signal: ctrl.signal, fallbackError: 'Handoff Pack link is invalid or expired.' }).then((res) => {
      if (!active || ctrl.signal.aborted) return
      if (!res.ok) setErrorMsg(res.error)
      else {
        const norm = normalizeHandoff(res.data, token)
        if (!norm) setErrorMsg('Malformed Handoff Pack response.')
        else setPack(norm)
      }
      setLoading(false)
    })
    return () => { active = false; ctrl.abort() }
  }, [token])

  if (loading || errorMsg || !pack) {
    return (
      <section style={S.narrow}>
        <div style={appUi.card}>
          <p className="eyebrow" style={{ margin: 0 }}>Zero-Drift Editor Handoff</p>
          {loading ? (
            <p className="text-secondary">Loading rational-timebase Handoff Pack…</p>
          ) : (
            <>
              <h1 style={S.h1}>Handoff Pack Unavailable</h1>
              <p role="alert" style={appUi.errorBanner}>{errorMsg ?? 'This handoff link could not be loaded.'}</p>
            </>
          )}
        </div>
      </section>
    )
  }

  const hasExplicit = Object.values(pack.downloads).some((h) => typeof h === 'string' && h.length > 0)
  const slug = pack.scriptTitle.toLowerCase().replace(/[^a-z0-9]+/g, '-')
  const kvs: Array<[string, string, string]> = [
    ['Rational Frame Rate', `${pack.frameRateLabel} (${pack.rationalTimebase})`, 'mono'],
    ['Start Timecode', `${pack.startTimecode} · ${pack.dropFrame ? 'Drop-Frame (DF)' : 'Non-Drop-Frame (NDF)'}`, 'mono'],
    ['Takes Included', `${pack.goodTakeCount} Good Takes / ${pack.takeCount} Total Takes`, 'tabular'],
    ...(pack.revisionSha256 ? [['Locked Script SHA-256', pack.revisionSha256.slice(0, 16), 'mono'] as [string, string, string]] : []),
  ]

  return (
    <section style={S.page}>
      <div style={appUi.stack}>
        <header style={appUi.card}>
          <div style={appUi.rowBetween}>
            <div>
              <p className="eyebrow" style={{ margin: 0 }}>Dante Zero-Drift Editor Handoff Pack · {pack.project}</p>
              <h1 style={S.h1}>{pack.scriptTitle}</h1>
            </div>
            <span className="badge badge-green">Rough-Cut Saved: {pack.roughCutDurationSaved}</span>
          </div>
          <dl className="kv">
            {kvs.map(([k, v, cls]) => <div key={k}><dt>{k}</dt><dd className={cls}>{v}</dd></div>)}
          </dl>
        </header>

        <section style={appUi.card}>
          <h2 style={S.h2}>1-Click NLE &amp; Caption Downloads</h2>
          <p className="text-secondary">Exact integer-rational frame timing — zero marker or caption drift.</p>
          <div className="grid grid-3">
            {FORMATS.map(([fmt, label, ext, nle]) => {
              const href = sanitizeHandoffDownloadUrl(pack.downloads[fmt]) ?? (hasExplicit ? null : `/api/v1/handoff/${encodeURIComponent(token)}?format=${encodeURIComponent(fmt)}`)
              return (
                <article key={fmt} className="well" style={S.g8}>
                  <div style={appUi.rowBetween}><strong>{label}</strong><span className="badge mono">{ext}</span></div>
                  <p className="text-secondary" style={S.xs}>{nle}</p>
                  {href ? (
                    <a href={href} download={`${slug}${ext}`} className="btn btn-ink btn-sm" onClick={() => setNote(`Started ${label} (${ext}) download.`)}>
                      Download {fmt.toUpperCase()}
                    </a>
                  ) : <button type="button" className="btn btn-muted btn-sm" disabled>Not included in pack</button>}
                </article>
              )
            })}
          </div>
          {note && <p role="status" style={appUi.statusBanner}>{note}</p>}
        </section>

        <section style={appUi.card}>
          <h2 style={S.h2}>Take &amp; Director Console Markers ({pack.markers.length})</h2>
          {pack.markers.length === 0 ? (
            <p className="text-secondary">All Take boundaries and captions are embedded above.</p>
          ) : (
            <div style={{ display: 'grid', gap: 6 }}>
              {pack.markers.map((m) => (
                <div key={m.id} className="well" style={appUi.rowBetween}>
                  <span className="mono tabular">{m.timecode}</span>
                  <span className={m.kind === 'Good Take' ? 'badge badge-green' : 'badge'}>{m.kind}</span>
                  <span style={{ flex: 1 }}>{m.note}</span>
                </div>
              ))}
            </div>
          )}
        </section>
      </div>
    </section>
  )
}
