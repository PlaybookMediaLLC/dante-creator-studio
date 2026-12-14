import { createFileRoute } from '@tanstack/react-router'
import { type CSSProperties, type FormEvent, useCallback, useEffect, useRef, useState } from 'react'
import { asObj, bool, extractErrorMessage, num, str } from '../components/app/apiClient'
import { appUi } from '../components/studioAppContext'

interface StagedEditSnapshot {
  id: string
  text: string
  authorLabel: string
  stagedAt: number
  readCharCount?: number
}

interface DirectorSnapshot {
  roomId: string
  hostConnected: boolean
  authenticatedProducers: number
  pendingStagedEdit: StagedEditSnapshot | null
  lastBroadcastState: Record<string, unknown> | null
}

function parseStagedEdit(v: unknown): StagedEditSnapshot | null {
  const r = asObj(v)
  if (!r || typeof r.id !== 'string') return null
  const text = typeof r.text === 'string' ? r.text : typeof r.proposedText === 'string' ? r.proposedText : null
  if (text === null) return null
  const stagedAt = num(r, 'stagedAt') ?? (typeof r.stagedAt === 'string' && Number.isFinite(Date.parse(r.stagedAt)) ? Math.floor(Date.parse(r.stagedAt) / 1000) : 0)
  return { id: r.id, text, authorLabel: str(r, 'authorLabel') ?? 'Remote Producer', stagedAt, readCharCount: num(r, 'readCharCount', 'requestedReadCharCount') }
}

export function parseDirectorSnapshot(payload: unknown): DirectorSnapshot | null {
  const rec = asObj(payload)
  if (!rec) return null
  const nested = asObj(rec.room) ?? asObj(rec.state)
  if (!nested && !('scriptText' in rec || 'isPlaying' in rec || 'scriptTitle' in rec)) return null
  const room = nested ?? rec
  if (!room || typeof room.roomId !== 'string') return null
  const len = typeof room.scriptText === 'string' ? room.scriptText.length : 0
  const read = num(room, 'readCharCount') ?? 0
  return {
    roomId: room.roomId,
    hostConnected: bool(room, 'hostConnected') ?? true,
    authenticatedProducers: num(room, 'authenticatedProducers') ?? 1,
    pendingStagedEdit: parseStagedEdit(room.pendingStagedEdit),
    lastBroadcastState:
      asObj(room.lastBroadcastState) ??
      ('scriptTitle' in room || 'isPlaying' in room || 'scriptText' in room
        ? { scriptTitle: room.scriptTitle, isPlaying: room.isPlaying, isListening: room.isListening, speed: room.speed, progress: len > 0 ? Math.min(1, Math.max(0, read / len)) : 0 }
        : null),
  }
}

const TRANSPORT: ReadonlyArray<[string, string, Record<string, unknown>, string]> = [
  ['Start Prompter / Resume', 'btn btn-ink', { type: 'resume' }, 'Prompter resumed.'],
  ['Stop Prompter / Pause', 'btn btn-raised', { type: 'pause' }, 'Prompter paused.'],
  ['Rewind Sentence', 'btn btn-raised', { type: 'rewindSentence' }, 'Rewound one sentence.'],
  ['Speed −0.5', 'btn btn-muted', { type: 'adjustSpeed', delta: -0.5 }, 'Speed −0.5 wps.'],
  ['Speed +0.5', 'btn btn-muted', { type: 'adjustSpeed', delta: 0.5 }, 'Speed +0.5 wps.'],
]

const MARKERS: ReadonlyArray<[string, string, string]> = [
  ['Mark Good Take', 'Good Take', 'btn btn-ink'],
  ['Mark Retake', 'Retake', 'btn btn-raised'],
]

const S: Record<string, CSSProperties> = {
  pair: { maxWidth: 460, margin: '48px auto 72px', padding: '0 20px' },
  page: { maxWidth: 1020, margin: '32px auto 64px', padding: '0 20px' },
  h1: { fontSize: 'var(--text-xl)', marginTop: 4 },
  h2: { fontSize: 'var(--text-lg)' },
  xs: { fontSize: 'var(--text-xs)' },
  g: { display: 'grid', gap: 10 },
  trk: { height: 8, borderRadius: 'var(--radius-pill)', background: 'var(--fill-hover)', overflow: 'hidden' },
}

export const Route = createFileRoute('/director/$roomId')({
  head: () => ({
    meta: [
      { title: 'Remote Director Console — Dante for Creators' },
      { name: 'robots', content: 'noindex, nofollow' },
    ],
  }),
  component: RemoteDirectorConsolePage,
})

function RemoteDirectorConsolePage() {
  const { roomId } = Route.useParams()
  const clientIdRef = useRef(`director-web-${crypto.randomUUID()}`)
  const [pin, setPin] = useState('')
  const [producerName, setProducerName] = useState('Remote Producer')
  const [token, setToken] = useState<string | null>(null)
  const [snapshot, setSnapshot] = useState<DirectorSnapshot | null>(null)
  const [stagedText, setStagedText] = useState('')
  const [ifbCue, setIfbCue] = useState('')
  const [customMarker, setCustomMarker] = useState('')
  const [busy, setBusy] = useState(false)
  const [statusMsg, setStatusMsg] = useState<string | null>(null)
  const [errorMsg, setErrorMsg] = useState<string | null>(null)

  const tokenRef = useRef<string | null>(null)
  tokenRef.current = token
  const roomRef = useRef(roomId)
  roomRef.current = roomId
  const abortRef = useRef<AbortController | null>(null)
  const endpoint = `/api/v1/director/${encodeURIComponent(roomId)}`

  const dirReq = useCallback(async (opts: { body?: Record<string, unknown>; bearer?: string; signal?: AbortSignal }) => {
    const headers: Record<string, string> = {}
    if (opts.bearer) headers.Authorization = `Bearer ${opts.bearer}`
    if (opts.body) headers['Content-Type'] = 'application/json'
    const res = await fetch(endpoint, {
      method: opts.body ? 'POST' : 'GET',
      cache: opts.body ? undefined : 'no-store',
      headers,
      body: opts.body ? JSON.stringify(opts.body) : undefined,
      signal: opts.signal,
    })
    return { res, data: (await res.json().catch(() => null)) as unknown }
  }, [endpoint])

  const fetchSnapshot = useCallback(async (tok: string) => {
    abortRef.current?.abort()
    const ctrl = new AbortController()
    abortRef.current = ctrl
    const stale = () => ctrl.signal.aborted || tokenRef.current !== tok || roomRef.current !== roomId
    try {
      const { res, data } = await dirReq({ bearer: tok, signal: ctrl.signal })
      if (stale()) return
      if (!res.ok) {
        if (res.status === 401 && tokenRef.current === tok) { setToken(null); setErrorMsg('Token expired. Re-enter the 6-digit PIN.') }
        return
      }
      const parsed = parseDirectorSnapshot(data)
      if (parsed) setSnapshot(parsed)
    } catch {}
  }, [dirReq, roomId])

  useEffect(() => {
    if (!token) return
    void fetchSnapshot(token)
    let ws: WebSocket | null = null
    let wsOpen = false
    if (typeof window !== 'undefined' && typeof WebSocket !== 'undefined') {
      try {
        ws = new WebSocket(`${window.location.protocol === 'https:' ? 'wss:' : 'ws:'}//${window.location.host}${endpoint}/ws`)
        ws.addEventListener('open', () => { wsOpen = true; ws?.send(JSON.stringify({ type: 'auth', token })) })
        ws.addEventListener('message', (ev) => {
          if (typeof ev.data !== 'string') return
          try { const next = parseDirectorSnapshot(JSON.parse(ev.data)); if (next) setSnapshot(next) } catch {}
        })
        ws.addEventListener('close', () => { wsOpen = false })
        ws.addEventListener('error', () => { wsOpen = false })
      } catch { ws = null }
    }
    const timer = window.setInterval(() => { if (!wsOpen) void fetchSnapshot(token) }, 2500)
    return () => { window.clearInterval(timer); abortRef.current?.abort(); ws?.close() }
  }, [token, endpoint, fetchSnapshot])

  const handlePinAuth = async (e: FormEvent) => {
    e.preventDefault()
    setBusy(true); setErrorMsg(null); setStatusMsg(null)
    try {
      const { res, data } = await dirReq({ body: { type: 'auth', clientId: clientIdRef.current, pin: pin.trim(), label: producerName.trim() || undefined } })
      const minted = str(asObj(data), 'sessionToken', 'producerToken')
      if (!res.ok || !minted) return setErrorMsg(extractErrorMessage(data, 'Unable to pair with room.'))
      setToken(minted); setPin(''); setStatusMsg('Paired with Director Console.')
    } catch { setErrorMsg('Network error pairing.') }
    finally { setBusy(false) }
  }

  const sendCmd = async (body: Record<string, unknown>, okLabel: string): Promise<boolean> => {
    if (!token) return false
    setBusy(true); setErrorMsg(null); setStatusMsg(null)
    try {
      const { res, data } = await dirReq({ bearer: token, body: { ...body, requestId: crypto.randomUUID() } })
      if (!res.ok || asObj(data)?.ok === false) { setErrorMsg(extractErrorMessage(data, 'Command rejected.')); return false }
      setStatusMsg(okLabel)
      await fetchSnapshot(token)
      return true
    } catch { setErrorMsg('Network error sending command.'); return false }
    finally { setBusy(false) }
  }

  const bc = snapshot?.lastBroadcastState
  const pct = Math.max(0, Math.min(100, typeof bc?.progress === 'number' ? Math.round(bc.progress * 100) : typeof bc?.progressPercent === 'number' ? Math.round(bc.progressPercent) : 0))
  const cueBytes = new TextEncoder().encode(ifbCue).byteLength

  if (!token) {
    return (
      <section style={S.pair}>
        <div style={appUi.card}>
          <p className="eyebrow" style={{ margin: 0 }}>Dante Remote Director Console</p>
          <h1 style={S.h1}>Pair With Room {roomId}</h1>
          <p className="text-secondary">Enter the 6-digit PIN shown on the host Mac or iOS Studio Remote (max 5 producers).</p>
          <form onSubmit={handlePinAuth} style={S.g}>
            <div style={appUi.field}>
              <label htmlFor="director-name" style={appUi.label}>Producer Label</label>
              <input id="director-name" type="text" maxLength={48} style={appUi.input} value={producerName} onChange={(e) => setProducerName(e.target.value)} />
            </div>
            <div style={appUi.field}>
              <label htmlFor="director-pin" style={appUi.label}>6-Digit Pairing PIN</label>
              <input id="director-pin" type="text" inputMode="numeric" maxLength={6} required placeholder="000000" className="mono" style={{ ...appUi.input, letterSpacing: '0.2em', fontSize: 'var(--text-lg)' }} value={pin} onChange={(e) => setPin(e.target.value.replace(/\D/g, '').slice(0, 6))} />
            </div>
            <button type="submit" className="btn btn-ink btn-block" style={{ height: 38 }} disabled={busy}>Pair Director Console</button>
          </form>
          {errorMsg && <p role="alert" style={appUi.errorBanner}>{errorMsg}</p>}
        </div>
      </section>
    )
  }

  return (
    <section style={S.page}>
      <div style={appUi.stack}>
        <header style={appUi.card}>
          <div style={appUi.rowBetween}>
            <div>
              <p className="eyebrow" style={{ margin: 0 }}>Live Remote Director Console · Room {roomId}</p>
              <h1 style={S.h1}>{str(bc, 'scriptTitle') ?? 'Active Prompter Script'}</h1>
            </div>
            <div style={appUi.row}>
              <span className={snapshot?.hostConnected ? 'badge badge-green' : 'badge'}>{snapshot?.hostConnected ? 'Host Connected' : 'Waiting for Host'}</span>
              <span className="badge tabular">{snapshot?.authenticatedProducers ?? 1} / 5 Producers</span>
              <span className="badge">{str(bc, 'trackingMode') ?? 'Smart Follow'}</span>
            </div>
          </div>

          <div style={{ display: 'grid', gap: 6 }}>
            <div style={appUi.rowBetween}>
              <span className="text-secondary" style={S.xs}>Live Prompter Progress ({bc?.isPlaying ?? bc?.isRunning ? 'Prompter Running' : 'Paused'})</span>
              <span className="mono tabular" style={S.xs}>{pct}%</span>
            </div>
            <div role="progressbar" aria-label="Live prompter reading progress" aria-valuenow={pct} aria-valuemin={0} aria-valuemax={100} style={S.trk}>
              <div style={{ width: `${pct}%`, height: '100%', background: 'var(--accent)' }} />
            </div>
          </div>

          <div style={appUi.row}>
            {TRANSPORT.map(([label, cls, cmd, ok]) => (
              <button key={label} type="button" className={cls} disabled={busy} onClick={() => void sendCmd(cmd, ok)}>{label}</button>
            ))}
          </div>
          {statusMsg && <p role="status" style={appUi.statusBanner}>{statusMsg}</p>}
          {errorMsg && <p role="alert" style={appUi.errorBanner}>{errorMsg}</p>}
        </header>

        <section style={appUi.card}>
          <h2 style={S.h2}>Good Take &amp; Retake Markers</h2>
          <p className="text-secondary">Drop rational-timecode Take markers for Zero-Drift Editor Handoff.</p>
          <div style={appUi.row}>
            {MARKERS.map(([btn, label, cls]) => (
              <button key={label} type="button" className={cls} disabled={busy} onClick={() => void sendCmd({ type: 'dropMarker', label }, `Dropped ${label} marker.`)}>{btn}</button>
            ))}
            <input type="text" maxLength={80} placeholder="Custom marker note…" aria-label="Custom Take marker label" style={{ ...appUi.input, flex: 1, minWidth: 180 }} value={customMarker} onChange={(e) => setCustomMarker(e.target.value)} />
            <button type="button" className="btn btn-muted" disabled={busy || !customMarker.trim()} onClick={async () => { const m = customMarker.trim(); if (await sendCmd({ type: 'dropMarker', label: m }, `Dropped marker "${m}".`)) setCustomMarker('') }}>Drop Marker</button>
          </div>
        </section>

        <div className="grid grid-2">
          <section style={appUi.card}>
            <h2 style={S.h2}>Staged Non-Jumpy Script Edit</h2>
            <p className="text-secondary">Queue updated Script lines without jumping talent&apos;s reading line.</p>
            {snapshot?.pendingStagedEdit && (
              <div className="well" style={S.g}>
                <div style={appUi.rowBetween}>
                  <strong>Pending Edit · {snapshot.pendingStagedEdit.authorLabel}</strong>
                  <span className="badge">Awaiting host approval</span>
                </div>
                <pre style={{ whiteSpace: 'pre-wrap', ...S.xs }}>{snapshot.pendingStagedEdit.text}</pre>
              </div>
            )}
            <form onSubmit={async (e) => { e.preventDefault(); if (stagedText.trim() && await sendCmd({ type: 'stageTextUpdate', text: stagedText, label: producerName.trim() || 'Remote Producer' }, 'Staged edit queued.')) setStagedText('') }} style={S.g}>
              <textarea rows={6} required placeholder="Paste revised upcoming lines or full Script update…" aria-label="Staged Script edit text" style={appUi.textarea} value={stagedText} onChange={(e) => setStagedText(e.target.value)} />
              <button type="submit" className="btn btn-ink" disabled={busy}>Stage Non-Jumpy Script Edit</button>
            </form>
          </section>

          <section style={appUi.card}>
            <div style={appUi.rowBetween}>
              <h2 style={S.h2}>IFB Earpiece Producer Cue</h2>
              <span className="badge tabular">{cueBytes} / 200 bytes</span>
            </div>
            <p className="text-secondary">Spoken quietly into talent&apos;s IFB earpiece (max 120 chars, 1 cue per 5s).</p>
            <form onSubmit={async (e) => { e.preventDefault(); if (ifbCue.trim() && await sendCmd({ type: 'speakProducerCue', text: ifbCue.trim() }, 'IFB earpiece cue sent.')) setIfbCue('') }} style={S.g}>
              <textarea rows={4} maxLength={120} required placeholder="e.g. Slow down slightly on the pricing slide" aria-label="IFB earpiece producer cue" style={appUi.textarea} value={ifbCue} onChange={(e) => setIfbCue(e.target.value)} />
              <button type="submit" className="btn btn-ink" disabled={busy || cueBytes > 200}>Send IFB Earpiece Cue</button>
            </form>
          </section>
        </div>
      </div>
    </section>
  )
}
