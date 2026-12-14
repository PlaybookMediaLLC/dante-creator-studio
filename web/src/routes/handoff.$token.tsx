import { createFileRoute } from '@tanstack/react-router'
import { useEffect, useState } from 'react'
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

const FORMAT_CARDS: Array<{
  format: HandoffFormat
  label: string
  ext: string
  nle: string
}> = [
  { format: 'fcpxml', label: 'Final Cut Pro XML', ext: '.fcpxml', nle: 'Final Cut Pro & DaVinci Resolve' },
  { format: 'edl', label: 'CMX 3600 EDL', ext: '.edl', nle: 'DaVinci Resolve, Avid & Premiere' },
  { format: 'csv', label: 'Premiere Pro CSV', ext: '.csv', nle: 'Adobe Premiere Pro Markers' },
  { format: 'srt', label: 'SubRip Captions', ext: '.srt', nle: 'Universal NLE & YouTube' },
  { format: 'vtt', label: 'WebVTT Captions', ext: '.vtt', nle: 'Web Players & Social' },
]

const HANDOFF_CTRL_OR_SPACE_RE = /[\u0000-\u0020\u007f]/
const HANDOFF_UNSAFE_PATH_RE = /\\|%(?:2[ef]|5c|25(?:2[ef]|5c))|(?:^|\/)\.\.?(?:\/|$)/i
const R2_HOST_SUFFIX = '.r2.cloudflarestorage.com'

export function sanitizeHandoffDownloadUrl(raw: string | undefined): string | null {
  if (!raw) return null
  const trimmed = raw.trim()
  if (!trimmed || HANDOFF_CTRL_OR_SPACE_RE.test(trimmed) || trimmed.includes('\\')) {
    return null
  }

  if (trimmed.startsWith('/')) {
    if (trimmed.startsWith('//') || !trimmed.startsWith('/api/v1/handoff/')) {
      return null
    }
    if (HANDOFF_UNSAFE_PATH_RE.test(trimmed)) {
      return null
    }
    try {
      const parsed = new URL(trimmed, 'https://creators.usedante.app')
      if (
        parsed.origin !== 'https://creators.usedante.app' ||
        !parsed.pathname.startsWith('/api/v1/handoff/') ||
        HANDOFF_UNSAFE_PATH_RE.test(parsed.pathname)
      ) {
        return null
      }
      return `${parsed.pathname}${parsed.search}`
    } catch {
      return null
    }
  }

  try {
    const parsed = new URL(trimmed)
    if (parsed.protocol !== 'https:') return null
    if (parsed.username || parsed.password) return null
    if (parsed.port && parsed.port !== '443') return null
    const host = parsed.hostname.toLowerCase()
    if (!host || host.endsWith('.')) return null
    const isAllowedHost =
      host === 'creators.usedante.app' ||
      host === 'api.usedante.app' ||
      (host.endsWith(R2_HOST_SUFFIX) &&
        host.length > R2_HOST_SUFFIX.length &&
        !host.startsWith('.'))
    if (!isAllowedHost) return null
    if (HANDOFF_UNSAFE_PATH_RE.test(parsed.pathname)) return null
    return parsed.toString()
  } catch {
    return null
  }
}

function asObj(v: unknown): Record<string, unknown> | null {
  return typeof v === 'object' && v !== null && !Array.isArray(v)
    ? (v as Record<string, unknown>)
    : null
}

function inferHandoffFormat(filename: string): HandoffFormat | null {
  const lower = filename.trim().toLowerCase()
  if (lower.endsWith('.fcpxml')) return 'fcpxml'
  if (lower.endsWith('.edl')) return 'edl'
  if (lower.endsWith('.csv')) return 'csv'
  if (lower.endsWith('.srt')) return 'srt'
  if (lower.endsWith('.vtt')) return 'vtt'
  return null
}

function extractHandoffErrorMessage(body: unknown, fallback: string): string {
  const rec = asObj(body)
  if (!rec) return fallback
  if (typeof rec.message === 'string' && rec.message.trim()) {
    return rec.message.trim()
  }
  const errObj = asObj(rec.error)
  if (typeof errObj?.message === 'string' && errObj.message.trim()) {
    return errObj.message.trim()
  }
  if (typeof rec.error === 'string' && rec.error.trim()) {
    return rec.error.trim()
  }
  return fallback
}

export function normalizeHandoff(raw: unknown, token?: string): HandoffPackPayload | null {
  const rec = asObj(raw)
  if (!rec) return null
  const pack = asObj(rec.handoff) ?? asObj(rec.pack) ?? rec
  const downloadsObj = asObj(pack.downloads) ?? {}
  const markersRaw = Array.isArray(pack.markers) ? pack.markers : []

  const downloads: Partial<Record<HandoffFormat, string>> = {}

  // Legacy downloads map as baseline fallback
  for (const format of ['fcpxml', 'edl', 'csv', 'srt', 'vtt'] as const) {
    const legacyRaw = downloadsObj[format]
    if (typeof legacyRaw === 'string') {
      const sanitized = sanitizeHandoffDownloadUrl(legacyRaw)
      if (sanitized) downloads[format] = sanitized
    }
  }

  // Go `/v1/handoff/{token}` `inlineFiles` (`?file=<filename>`)
  const inlineFilesRaw = Array.isArray(pack.inlineFiles) ? pack.inlineFiles : []
  if (token) {
    const encodedToken = encodeURIComponent(token)
    for (const entry of inlineFilesRaw) {
      const fileRec = asObj(entry)
      const filename = typeof fileRec?.filename === 'string' ? fileRec.filename.trim() : ''
      if (!filename) continue
      const fmt = inferHandoffFormat(filename)
      if (!fmt) continue
      const candidate = `/api/v1/handoff/${encodedToken}?file=${encodeURIComponent(filename)}`
      const sanitized = sanitizeHandoffDownloadUrl(candidate)
      if (sanitized) downloads[fmt] = sanitized
    }
  }

  // Go `/v1/handoff/{token}` `r2Assets` (presigned R2 `downloadUrl`)
  const r2AssetsRaw = Array.isArray(pack.r2Assets) ? pack.r2Assets : []
  for (const entry of r2AssetsRaw) {
    const assetRec = asObj(entry)
    if (!assetRec) continue
    const filename =
      typeof assetRec.filename === 'string' && assetRec.filename.trim()
        ? assetRec.filename.trim()
        : typeof assetRec.objectKey === 'string'
          ? assetRec.objectKey.trim()
          : ''
    const fmt = filename ? inferHandoffFormat(filename) : null
    if (!fmt) continue
    const rawUrl =
      typeof assetRec.downloadUrl === 'string'
        ? assetRec.downloadUrl
        : typeof assetRec.download_url === 'string'
          ? assetRec.download_url
          : undefined
    const sanitized = sanitizeHandoffDownloadUrl(rawUrl)
    if (sanitized) downloads[fmt] = sanitized
  }

  return {
    scriptTitle:
      typeof pack.scriptTitle === 'string'
        ? pack.scriptTitle
        : typeof pack.script_title === 'string'
          ? pack.script_title
          : 'Editor Handoff Pack',
    project:
      typeof pack.project === 'string' ? pack.project : 'Studio Production',
    frameRateLabel:
      typeof pack.frameRateLabel === 'string'
        ? pack.frameRateLabel
        : typeof pack.fps === 'string'
          ? pack.fps
          : '23.976 fps',
    rationalTimebase:
      typeof pack.rationalTimebase === 'string'
        ? pack.rationalTimebase
        : typeof pack.rational_timebase === 'string'
          ? pack.rational_timebase
          : '1001/24000s',
    startTimecode:
      typeof pack.startTimecode === 'string'
        ? pack.startTimecode
        : typeof pack.start_tc === 'string'
          ? pack.start_tc
          : '01:00:00:00',
    dropFrame: Boolean(pack.dropFrame ?? pack.drop_frame ?? false),
    roughCutDurationSaved:
      typeof pack.roughCutDurationSaved === 'string'
        ? pack.roughCutDurationSaved
        : typeof pack.rough_cut_duration_saved === 'string'
          ? pack.rough_cut_duration_saved
          : '0m 00s',
    takeCount:
      typeof pack.takeCount === 'number'
        ? pack.takeCount
        : typeof pack.take_count === 'number'
          ? pack.take_count
          : 0,
    goodTakeCount:
      typeof pack.goodTakeCount === 'number'
        ? pack.goodTakeCount
        : typeof pack.good_take_count === 'number'
          ? pack.good_take_count
          : 0,
    revisionSha256:
      typeof pack.revisionSha256 === 'string'
        ? pack.revisionSha256
        : typeof pack.revision_sha256 === 'string'
          ? pack.revision_sha256
          : undefined,
    downloads,
    markers: markersRaw
      .map((m) => asObj(m))
      .filter((m): m is Record<string, unknown> => m !== null)
      .map((m, idx) => ({
        id: typeof m.id === 'string' ? m.id : `marker-${idx}`,
        timecode: String(m.timecode ?? '01:00:00:00'),
        kind:
          m.kind === 'Good Take' || m.kind === 'Retake' ? m.kind : 'Note',
        note: String(m.note ?? m.label ?? ''),
      })),
  }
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
  const [downloadNote, setDownloadNote] = useState<string | null>(null)

  useEffect(() => {
    let active = true
    const controller = new AbortController()
    setPack(null)
    setDownloadNote(null)
    setLoading(true)
    setErrorMsg(null)
    fetch(`/api/v1/handoff/${encodeURIComponent(token)}`, {
      cache: 'no-store',
      signal: controller.signal,
    })
      .then(async (res) => {
        const body: unknown = await res.json().catch(() => null)
        if (!res.ok) {
          throw new Error(
            extractHandoffErrorMessage(
              body,
              'Editor Handoff Pack link is invalid or has expired.',
            ),
          )
        }
        const normalized = normalizeHandoff(body, token)
        if (!normalized) {
          throw new Error('Malformed Editor Handoff Pack response.')
        }
        return normalized
      })
      .then((data) => {
        if (active && !controller.signal.aborted) setPack(data)
      })
      .catch((err: unknown) => {
        if (active && !controller.signal.aborted) {
          setErrorMsg(
            err instanceof Error ? err.message : 'Unable to load Editor Handoff Pack.',
          )
        }
      })
      .finally(() => {
        if (active && !controller.signal.aborted) setLoading(false)
      })
    return () => {
      active = false
      controller.abort()
    }
  }, [token])

  if (loading) {
    return (
      <section style={{ maxWidth: 820, margin: '48px auto', padding: '0 20px' }}>
        <div style={appUi.card}>
          <p className="eyebrow" style={{ margin: 0 }}>
            Zero-Drift Editor Handoff
          </p>
          <p className="text-secondary">Loading rational-timebase Handoff Pack…</p>
        </div>
      </section>
    )
  }

  if (errorMsg || !pack) {
    return (
      <section style={{ maxWidth: 820, margin: '48px auto', padding: '0 20px' }}>
        <div style={appUi.card}>
          <p className="eyebrow" style={{ margin: 0 }}>
            Zero-Drift Editor Handoff
          </p>
          <h1 style={{ fontSize: 'var(--text-xl)' }}>Handoff Pack Unavailable</h1>
          <p role="alert" style={appUi.errorBanner}>
            {errorMsg ?? 'This handoff link could not be loaded.'}
          </p>
        </div>
      </section>
    )
  }

  const hasExplicitDownloads = Object.values(pack.downloads).some(
    (href) => typeof href === 'string' && href.length > 0,
  )

  const resolveDownloadHref = (format: HandoffFormat): string | null => {
    const explicit = sanitizeHandoffDownloadUrl(pack.downloads[format])
    if (explicit) return explicit
    if (hasExplicitDownloads) return null
    return `/api/v1/handoff/${encodeURIComponent(token)}?format=${encodeURIComponent(format)}`
  }

  return (
    <section style={{ maxWidth: 960, margin: '36px auto 64px', padding: '0 20px' }}>
      <div style={appUi.stack}>
        <header style={appUi.card}>
          <div style={appUi.rowBetween}>
            <div>
              <p className="eyebrow" style={{ margin: 0 }}>
                Dante Zero-Drift Editor Handoff Pack · {pack.project}
              </p>
              <h1 style={{ fontSize: 'var(--text-xl)', marginTop: 4 }}>
                {pack.scriptTitle}
              </h1>
            </div>
            <span className="badge badge-green">
              Rough-Cut Saved: {pack.roughCutDurationSaved}
            </span>
          </div>

          <dl className="kv">
            <div>
              <dt>Rational Frame Rate</dt>
              <dd className="mono">
                {pack.frameRateLabel} ({pack.rationalTimebase})
              </dd>
            </div>
            <div>
              <dt>Start Timecode</dt>
              <dd className="mono">
                {pack.startTimecode} · {pack.dropFrame ? 'Drop-Frame (DF)' : 'Non-Drop-Frame (NDF)'}
              </dd>
            </div>
            <div>
              <dt>Takes Included</dt>
              <dd className="tabular">
                {pack.goodTakeCount} Good Takes / {pack.takeCount} Total Takes
              </dd>
            </div>
            {pack.revisionSha256 && (
              <div>
                <dt>Locked Script SHA-256</dt>
                <dd className="mono">{pack.revisionSha256.slice(0, 16)}</dd>
              </div>
            )}
          </dl>
        </header>

        <section style={appUi.card}>
          <h2 style={{ fontSize: 'var(--text-lg)' }}>
            1-Click NLE &amp; Caption Downloads
          </h2>
          <p className="text-secondary">
            Every export preserves exact integer-rational frame timing so markers and captions never drift on long-form shoots.
          </p>
          <div className="grid grid-3">
            {FORMAT_CARDS.map((item) => {
              const href = resolveDownloadHref(item.format)
              return (
                <article key={item.format} className="well" style={{ display: 'grid', gap: 8 }}>
                  <div style={appUi.rowBetween}>
                    <strong>{item.label}</strong>
                    <span className="badge mono">{item.ext}</span>
                  </div>
                  <p className="text-secondary" style={{ fontSize: 'var(--text-xs)' }}>
                    {item.nle}
                  </p>
                  {href ? (
                    <a
                      href={href}
                      download={`${pack.scriptTitle.toLowerCase().replace(/[^a-z0-9]+/g, '-')}${item.ext}`}
                      className="btn btn-ink btn-sm"
                      onClick={() =>
                        setDownloadNote(`Started ${item.label} (${item.ext}) download.`)
                      }
                    >
                      Download {item.format.toUpperCase()}
                    </a>
                  ) : (
                    <button type="button" className="btn btn-muted btn-sm" disabled>
                      Not included in pack
                    </button>
                  )}
                </article>
              )
            })}
          </div>
          {downloadNote && (
            <p role="status" style={appUi.statusBanner}>
              {downloadNote}
            </p>
          )}
        </section>

        <section style={appUi.card}>
          <h2 style={{ fontSize: 'var(--text-lg)' }}>
            Take &amp; Director Console Markers ({pack.markers.length})
          </h2>
          {pack.markers.length === 0 ? (
            <p className="text-secondary">
              All Take boundaries and captions are embedded in the downloadable files above.
            </p>
          ) : (
            <div style={{ display: 'grid', gap: 6 }}>
              {pack.markers.map((marker) => (
                <div key={marker.id} className="well" style={appUi.rowBetween}>
                  <span className="mono tabular">{marker.timecode}</span>
                  <span className={marker.kind === 'Good Take' ? 'badge badge-green' : 'badge'}>
                    {marker.kind}
                  </span>
                  <span style={{ flex: 1 }}>{marker.note}</span>
                </div>
              ))}
            </div>
          )}
        </section>
      </div>
    </section>
  )
}
