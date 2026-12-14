import { createFileRoute } from '@tanstack/react-router'
import { type FormEvent, useCallback, useEffect, useRef, useState } from 'react'
import { Alert, Badge, Button, Card, Input, Label, Textarea } from '@/components/ui'
import { asObj, bool, extractErrorMessage, num, str } from '../components/app/apiClient'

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

const TRANSPORT: ReadonlyArray<[string, 'default' | 'secondary' | 'ghost', Record<string, unknown>, string]> = [
  ['Start Prompter / Resume', 'default', { type: 'resume' }, 'Prompter resumed.'],
  ['Stop Prompter / Pause', 'secondary', { type: 'pause' }, 'Prompter paused.'],
  ['Rewind Sentence', 'secondary', { type: 'rewindSentence' }, 'Rewound one sentence.'],
  ['Speed −0.5', 'ghost', { type: 'adjustSpeed', delta: -0.5 }, 'Speed −0.5 wps.'],
  ['Speed +0.5', 'ghost', { type: 'adjustSpeed', delta: 0.5 }, 'Speed +0.5 wps.'],
]

const MARKERS: ReadonlyArray<[string, string, 'default' | 'secondary']> = [
  ['Mark Good Take', 'Good Take', 'default'],
  ['Mark Retake', 'Retake', 'secondary'],
]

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
      <section className="mx-auto my-12 max-w-[460px] px-5">
        <Card>
          <p className="text-sm text-muted-foreground">Dante Remote Director Console</p>
          <h1 className="text-2xl font-medium tracking-[-0.025em]">Pair With Room {roomId}</h1>
          <p className="text-sm text-muted-foreground">Enter the 6-digit PIN shown on the host Mac or iOS Studio Remote (max 5 producers).</p>
          <form onSubmit={handlePinAuth} className="grid gap-3.5">
            <div className="grid gap-1.5">
              <Label htmlFor="director-name">Producer Label</Label>
              <Input id="director-name" type="text" maxLength={48} value={producerName} onChange={(e) => setProducerName(e.target.value)} />
            </div>
            <div className="grid gap-1.5">
              <Label htmlFor="director-pin">6-Digit Pairing PIN</Label>
              <Input id="director-pin" type="text" inputMode="numeric" maxLength={6} required placeholder="000000" className="font-mono tracking-[0.2em] text-base" value={pin} onChange={(e) => setPin(e.target.value.replace(/\D/g, '').slice(0, 6))} />
            </div>
            <Button type="submit" size="lg" className="w-full" disabled={busy}>Pair Director Console</Button>
          </form>
          {errorMsg ? <Alert variant="destructive">{errorMsg}</Alert> : null}
        </Card>
      </section>
    )
  }

  return (
    <section className="mx-auto my-8 max-w-[1020px] px-5">
      <div className="grid gap-6">
        <Card>
          <div className="flex flex-wrap items-start justify-between gap-3">
            <div className="grid gap-1">
              <p className="text-sm text-muted-foreground">Live Remote Director Console · Room {roomId}</p>
              <h1 className="text-2xl font-medium tracking-[-0.025em]">{str(bc, 'scriptTitle') ?? 'Active Prompter Script'}</h1>
            </div>
            <div className="flex flex-wrap items-center gap-2">
              <Badge variant={snapshot?.hostConnected ? 'success' : 'secondary'}>{snapshot?.hostConnected ? 'Host Connected' : 'Waiting for Host'}</Badge>
              <Badge variant="secondary" className="tabular-nums">{snapshot?.authenticatedProducers ?? 1} / 5 Producers</Badge>
              <Badge variant="secondary">{str(bc, 'trackingMode') ?? 'Smart Follow'}</Badge>
            </div>
          </div>

          <div className="grid gap-1.5">
            <div className="flex items-center justify-between text-xs text-muted-foreground">
              <span>Live Prompter Progress ({bc?.isPlaying ?? bc?.isRunning ? 'Prompter Running' : 'Paused'})</span>
              <span className="font-mono tabular-nums">{pct}%</span>
            </div>
            <div role="progressbar" aria-label="Live prompter reading progress" aria-valuenow={pct} aria-valuemin={0} aria-valuemax={100} className="h-2 overflow-hidden rounded-full bg-secondary">
              <div className="h-full rounded-full bg-primary transition-all" style={{ width: `${pct}%` }} />
            </div>
          </div>

          <div className="flex flex-wrap items-center gap-2">
            {TRANSPORT.map(([label, variant, cmd, ok]) => (
              <Button key={label} variant={variant} size="sm" disabled={busy} onClick={() => void sendCmd(cmd, ok)}>{label}</Button>
            ))}
          </div>
          {statusMsg ? <Alert role="status">{statusMsg}</Alert> : null}
          {errorMsg ? <Alert variant="destructive">{errorMsg}</Alert> : null}
        </Card>

        <Card>
          <h2 className="text-lg font-medium tracking-[-0.018em]">Good Take &amp; Retake Markers</h2>
          <p className="text-sm text-muted-foreground">Drop rational-timecode Take markers for Zero-Drift Editor Handoff.</p>
          <div className="flex flex-wrap items-center gap-2.5">
            {MARKERS.map(([btn, label, variant]) => (
              <Button key={label} variant={variant} size="sm" disabled={busy} onClick={() => void sendCmd({ type: 'dropMarker', label }, `Dropped ${label} marker.`)}>{btn}</Button>
            ))}
            <Input type="text" maxLength={80} placeholder="Custom marker note…" aria-label="Custom Take marker label" className="flex-1 min-w-[180px]" value={customMarker} onChange={(e) => setCustomMarker(e.target.value)} />
            <Button variant="secondary" size="sm" disabled={busy || !customMarker.trim()} onClick={async () => { const m = customMarker.trim(); if (await sendCmd({ type: 'dropMarker', label: m }, `Dropped marker "${m}".`)) setCustomMarker('') }}>Drop Marker</Button>
          </div>
        </Card>

        <div className="grid gap-5 md:grid-cols-2">
          <Card>
            <h2 className="text-lg font-medium tracking-[-0.018em]">Staged Non-Jumpy Script Edit</h2>
            <p className="text-sm text-muted-foreground">Queue updated Script lines without jumping talent&apos;s reading line.</p>
            {snapshot?.pendingStagedEdit && (
              <div className="grid gap-2 rounded-xl bg-secondary p-3.5">
                <div className="flex items-center justify-between gap-2">
                  <strong className="text-sm font-medium">Pending Edit · {snapshot.pendingStagedEdit.authorLabel}</strong>
                  <Badge variant="secondary">Awaiting host approval</Badge>
                </div>
                <pre className="whitespace-pre-wrap text-xs text-muted-foreground">{snapshot.pendingStagedEdit.text}</pre>
              </div>
            )}
            <form onSubmit={async (e) => { e.preventDefault(); if (stagedText.trim() && await sendCmd({ type: 'stageTextUpdate', text: stagedText, label: producerName.trim() || 'Remote Producer' }, 'Staged edit queued.')) setStagedText('') }} className="grid gap-3">
              <Textarea rows={6} required placeholder="Paste revised upcoming lines or full Script update…" aria-label="Staged Script edit text" value={stagedText} onChange={(e) => setStagedText(e.target.value)} />
              <Button type="submit" disabled={busy}>Stage Non-Jumpy Script Edit</Button>
            </form>
          </Card>

          <Card>
            <div className="flex items-center justify-between gap-2">
              <h2 className="text-lg font-medium tracking-[-0.018em]">IFB Earpiece Producer Cue</h2>
              <Badge variant="secondary" className="tabular-nums">{cueBytes} / 200 bytes</Badge>
            </div>
            <p className="text-sm text-muted-foreground">Spoken quietly into talent&apos;s IFB earpiece (max 120 chars, 1 cue per 5s).</p>
            <form onSubmit={async (e) => { e.preventDefault(); if (ifbCue.trim() && await sendCmd({ type: 'speakProducerCue', text: ifbCue.trim() }, 'IFB earpiece cue sent.')) setIfbCue('') }} className="grid gap-3">
              <Textarea rows={4} maxLength={120} required placeholder="e.g. Slow down slightly on the pricing slide" aria-label="IFB earpiece producer cue" value={ifbCue} onChange={(e) => setIfbCue(e.target.value)} />
              <Button type="submit" disabled={busy || cueBytes > 200}>Send IFB Earpiece Cue</Button>
            </form>
          </Card>
        </div>
      </div>
    </section>
  )
}
