import { createFileRoute } from '@tanstack/react-router'
import { useCallback, useEffect, useRef, useState } from 'react'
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

function asObj(v: unknown): Record<string, unknown> | null {
  return typeof v === 'object' && v !== null && !Array.isArray(v)
    ? (v as Record<string, unknown>)
    : null
}

function parseStagedEdit(v: unknown): StagedEditSnapshot | null {
  const rec = asObj(v)
  if (!rec || typeof rec.id !== 'string') {
    return null
  }
  const text =
    typeof rec.text === 'string'
      ? rec.text
      : typeof rec.proposedText === 'string'
        ? rec.proposedText
        : null
  if (text === null) {
    return null
  }
  const stagedAt =
    typeof rec.stagedAt === 'number'
      ? rec.stagedAt
      : typeof rec.stagedAt === 'string' && Number.isFinite(Date.parse(rec.stagedAt))
        ? Math.floor(Date.parse(rec.stagedAt) / 1000)
        : 0
  const readCount =
    typeof rec.readCharCount === 'number'
      ? rec.readCharCount
      : typeof rec.requestedReadCharCount === 'number'
        ? rec.requestedReadCharCount
        : undefined
  return {
    id: rec.id,
    text,
    authorLabel: typeof rec.authorLabel === 'string' && rec.authorLabel ? rec.authorLabel : 'Remote Producer',
    stagedAt,
    readCharCount: readCount,
  }
}

export function parseDirectorSnapshot(payload: unknown): DirectorSnapshot | null {
  const rec = asObj(payload)
  if (!rec) return null
  const nestedRoom = asObj(rec.room) ?? asObj(rec.state)
  const hasTopLevelRoomState =
    'scriptText' in rec || 'isPlaying' in rec || 'scriptTitle' in rec
  if (!nestedRoom && !hasTopLevelRoomState) {
    return null
  }
  const room = nestedRoom ?? rec
  if (!room || typeof room.roomId !== 'string') return null
  const legacyBroadcast = asObj(room.lastBroadcastState)
  const scriptTextLen = typeof room.scriptText === 'string' ? room.scriptText.length : 0
  const readCharCount = typeof room.readCharCount === 'number' ? room.readCharCount : 0
  const derivedBroadcast: Record<string, unknown> | null =
    legacyBroadcast ??
    ('scriptTitle' in room || 'isPlaying' in room || 'scriptText' in room
      ? {
          scriptTitle: room.scriptTitle,
          isPlaying: room.isPlaying,
          isListening: room.isListening,
          speed: room.speed,
          progress: scriptTextLen > 0 ? Math.min(1, Math.max(0, readCharCount / scriptTextLen)) : 0,
        }
      : null)
  return {
    roomId: room.roomId,
    hostConnected: typeof room.hostConnected === 'boolean' ? room.hostConnected : true,
    authenticatedProducers:
      typeof room.authenticatedProducers === 'number' ? room.authenticatedProducers : 1,
    pendingStagedEdit: parseStagedEdit(room.pendingStagedEdit),
    lastBroadcastState: derivedBroadcast,
  }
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
  const clientIdRef = useRef<string>(`director-web-${crypto.randomUUID()}`)

  const [pin, setPin] = useState('')
  const [producerName, setProducerName] = useState('Remote Producer')
  const [sessionToken, setSessionToken] = useState<string | null>(null)
  const [snapshot, setSnapshot] = useState<DirectorSnapshot | null>(null)

  const [stagedText, setStagedText] = useState('')
  const [ifbCue, setIfbCue] = useState('')
  const [customMarker, setCustomMarker] = useState('')
  const [busy, setBusy] = useState(false)
  const [statusMsg, setStatusMsg] = useState<string | null>(null)
  const [errorMsg, setErrorMsg] = useState<string | null>(null)

  const currentTokenRef = useRef<string | null>(null)
  currentTokenRef.current = sessionToken
  const currentRoomIdRef = useRef<string>(roomId)
  currentRoomIdRef.current = roomId
  const snapshotAbortRef = useRef<AbortController | null>(null)

  const endpoint = `/api/v1/director/${encodeURIComponent(roomId)}`

  const fetchSnapshot = useCallback(
    async (token: string) => {
      snapshotAbortRef.current?.abort()
      const controller = new AbortController()
      snapshotAbortRef.current = controller
      const requestedRoomId = roomId
      try {
        const res = await fetch(endpoint, {
          cache: 'no-store',
          headers: { Authorization: `Bearer ${token}` },
          signal: controller.signal,
        })
        if (
          controller.signal.aborted ||
          currentTokenRef.current !== token ||
          currentRoomIdRef.current !== requestedRoomId
        ) {
          return
        }
        const payload: unknown = await res.json().catch(() => null)
        if (
          controller.signal.aborted ||
          currentTokenRef.current !== token ||
          currentRoomIdRef.current !== requestedRoomId
        ) {
          return
        }
        if (!res.ok) {
          if (res.status === 401 && currentTokenRef.current === token) {
            setSessionToken(null)
            setErrorMsg('Director Console token expired. Re-enter the 6-digit pairing PIN.')
          }
          return
        }
        const parsedSnapshot = parseDirectorSnapshot(payload)
        if (parsedSnapshot) {
          setSnapshot(parsedSnapshot)
        }
      } catch {
        // Keep last snapshot on transient network jitter or intentional abort
      }
    },
    [endpoint, roomId],
  )

  useEffect(() => {
    if (!sessionToken) return
    void fetchSnapshot(sessionToken)

    let ws: WebSocket | null = null
    let wsConnected = false
    if (typeof window !== 'undefined' && typeof WebSocket !== 'undefined') {
      try {
        const wsProtocol = window.location.protocol === 'https:' ? 'wss:' : 'ws:'
        ws = new WebSocket(`${wsProtocol}//${window.location.host}${endpoint}/ws`)
        ws.addEventListener('open', () => {
          wsConnected = true
          ws?.send(
            JSON.stringify({
              type: 'auth',
              token: sessionToken,
            }),
          )
        })
        ws.addEventListener('message', (event) => {
          if (typeof event.data !== 'string') return
          try {
            const parsed: unknown = JSON.parse(event.data)
            const nextSnapshot = parseDirectorSnapshot(parsed)
            if (nextSnapshot) {
              setSnapshot(nextSnapshot)
            }
          } catch {
            // Ignore malformed WS frame; fallback poll keeps state fresh
          }
        })
        ws.addEventListener('close', () => {
          wsConnected = false
        })
        ws.addEventListener('error', () => {
          wsConnected = false
        })
      } catch {
        ws = null
      }
    }

    const timer = window.setInterval(() => {
      if (!wsConnected) {
        void fetchSnapshot(sessionToken)
      }
    }, 2500)
    return () => {
      window.clearInterval(timer)
      snapshotAbortRef.current?.abort()
      ws?.close()
    }
  }, [sessionToken, endpoint, fetchSnapshot])

  const handlePinAuth = async (event: React.FormEvent) => {
    event.preventDefault()
    setBusy(true)
    setErrorMsg(null)
    setStatusMsg(null)
    try {
      const res = await fetch(endpoint, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({
          type: 'auth',
          clientId: clientIdRef.current,
          pin: pin.trim(),
          label: producerName.trim() || undefined,
        }),
      })
      const payload: unknown = await res.json().catch(() => null)
      const rec = asObj(payload)
      const mintedToken =
        typeof rec?.sessionToken === 'string'
          ? rec.sessionToken
          : typeof rec?.producerToken === 'string'
            ? rec.producerToken
            : null
      if (!res.ok || !mintedToken) {
        const msg =
          typeof rec?.message === 'string'
            ? rec.message
            : typeof rec?.error === 'string'
              ? rec.error
              : typeof asObj(rec?.error)?.message === 'string'
                ? String(asObj(rec?.error)?.message)
                : 'Unable to pair with Director Console room.'
        setErrorMsg(msg)
        return
      }
      setSessionToken(mintedToken)
      setPin('')
      setStatusMsg('Paired with Director Console room.')
    } catch {
      setErrorMsg('Network error while pairing with Director Console room.')
    } finally {
      setBusy(false)
    }
  }

  const sendCommand = async (
    body: Record<string, unknown>,
    successLabel: string,
  ): Promise<boolean> => {
    if (!sessionToken) return false
    setBusy(true)
    setErrorMsg(null)
    setStatusMsg(null)
    try {
      const res = await fetch(endpoint, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Authorization: `Bearer ${sessionToken}`,
        },
        body: JSON.stringify({
          ...body,
          requestId: crypto.randomUUID(),
        }),
      })
      const payload: unknown = await res.json().catch(() => null)
      const rec = asObj(payload)
      if (!res.ok || rec?.ok === false) {
        const msg =
          typeof rec?.message === 'string'
            ? rec.message
            : typeof rec?.error === 'string'
              ? rec.error
              : typeof asObj(rec?.error)?.message === 'string'
                ? String(asObj(rec?.error)?.message)
                : 'Command rejected by Director Console.'
        setErrorMsg(msg)
        return false
      }
      setStatusMsg(successLabel)
      await fetchSnapshot(sessionToken)
      return true
    } catch {
      setErrorMsg('Network error while sending Director Console command.')
      return false
    } finally {
      setBusy(false)
    }
  }

  const handleStageEdit = async (event: React.FormEvent) => {
    event.preventDefault()
    if (!stagedText.trim()) return
    const ok = await sendCommand(
      {
        type: 'stageTextUpdate',
        text: stagedText,
        label: producerName.trim() || 'Remote Producer',
      },
      'Staged non-jumpy Script edit queued for talent.',
    )
    if (ok) setStagedText('')
  }

  const handleSpeakCue = async (event: React.FormEvent) => {
    event.preventDefault()
    if (!ifbCue.trim()) return
    const ok = await sendCommand(
      { type: 'speakProducerCue', text: ifbCue.trim() },
      'IFB earpiece producer cue dispatched.',
    )
    if (ok) setIfbCue('')
  }

  const broadcast = snapshot?.lastBroadcastState
  const progressRaw =
    typeof broadcast?.progress === 'number'
      ? Math.round(broadcast.progress * 100)
      : typeof broadcast?.progressPercent === 'number'
        ? Math.round(broadcast.progressPercent)
        : 0
  const clampedProgress = Math.max(0, Math.min(100, progressRaw))
  const scriptTitle =
    typeof broadcast?.scriptTitle === 'string' ? broadcast.scriptTitle : 'Active Prompter Script'
  const followMode =
    typeof broadcast?.trackingMode === 'string' ? broadcast.trackingMode : 'Smart Follow'
  const isRunning = Boolean(broadcast?.isPlaying ?? broadcast?.isRunning)

  const cueUtf8Bytes = new TextEncoder().encode(ifbCue).byteLength

  if (!sessionToken) {
    return (
      <section style={{ maxWidth: 460, margin: '48px auto 72px', padding: '0 20px' }}>
        <div style={appUi.card}>
          <p className="eyebrow" style={{ margin: 0 }}>
            Dante Remote Director Console
          </p>
          <h1 style={{ fontSize: 'var(--text-xl)' }}>Pair With Room {roomId}</h1>
          <p className="text-secondary">
            Enter the 6-digit Pairing PIN shown on the host Mac or iOS Studio Remote to connect (max 5 producers per room).
          </p>
          <form onSubmit={handlePinAuth} style={{ display: 'grid', gap: 12 }}>
            <div style={appUi.field}>
              <label htmlFor="director-name" style={appUi.label}>
                Producer Label
              </label>
              <input
                id="director-name"
                type="text"
                maxLength={48}
                style={appUi.input}
                value={producerName}
                onChange={(e) => setProducerName(e.target.value)}
              />
            </div>
            <div style={appUi.field}>
              <label htmlFor="director-pin" style={appUi.label}>
                6-Digit Pairing PIN
              </label>
              <input
                id="director-pin"
                type="text"
                inputMode="numeric"
                maxLength={6}
                required
                placeholder="000000"
                className="mono"
                style={{ ...appUi.input, letterSpacing: '0.2em', fontSize: 'var(--text-lg)' }}
                value={pin}
                onChange={(e) => setPin(e.target.value.replace(/\D/g, '').slice(0, 6))}
              />
            </div>
            <button type="submit" className="btn btn-ink btn-block" style={{ height: 38 }} disabled={busy}>
              Pair Director Console
            </button>
          </form>
          {errorMsg && (
            <p role="alert" style={appUi.errorBanner}>
              {errorMsg}
            </p>
          )}
        </div>
      </section>
    )
  }

  return (
    <section style={{ maxWidth: 1020, margin: '32px auto 64px', padding: '0 20px' }}>
      <div style={appUi.stack}>
        <header style={appUi.card}>
          <div style={appUi.rowBetween}>
            <div>
              <p className="eyebrow" style={{ margin: 0 }}>
                Live Remote Director Console · Room {roomId}
              </p>
              <h1 style={{ fontSize: 'var(--text-xl)', marginTop: 4 }}>{scriptTitle}</h1>
            </div>
            <div style={appUi.row}>
              <span className={snapshot?.hostConnected ? 'badge badge-green' : 'badge'}>
                {snapshot?.hostConnected ? 'Host Connected' : 'Waiting for Host'}
              </span>
              <span className="badge tabular">
                {snapshot?.authenticatedProducers ?? 1} / 5 Producers
              </span>
              <span className="badge">{followMode}</span>
            </div>
          </div>

          <div style={{ display: 'grid', gap: 6 }}>
            <div style={appUi.rowBetween}>
              <span className="text-secondary" style={{ fontSize: 'var(--text-xs)' }}>
                Live Prompter Progress ({isRunning ? 'Prompter Running' : 'Paused'})
              </span>
              <span className="mono tabular" style={{ fontSize: 'var(--text-xs)' }}>
                {clampedProgress}%
              </span>
            </div>
            <div
              role="progressbar"
              aria-label="Live prompter reading progress"
              aria-valuenow={clampedProgress}
              aria-valuemin={0}
              aria-valuemax={100}
              style={{
                height: 8,
                borderRadius: 'var(--radius-pill)',
                background: 'var(--fill-hover)',
                overflow: 'hidden',
              }}
            >
              <div
                style={{
                  width: `${clampedProgress}%`,
                  height: '100%',
                  background: 'var(--accent)',
                }}
              />
            </div>
          </div>

          <div style={appUi.row}>
            <button
              type="button"
              className="btn btn-ink"
              disabled={busy}
              onClick={() => void sendCommand({ type: 'resume' }, 'Prompter resumed.')}
            >
              Start Prompter / Resume
            </button>
            <button
              type="button"
              className="btn btn-raised"
              disabled={busy}
              onClick={() => void sendCommand({ type: 'pause' }, 'Prompter paused.')}
            >
              Stop Prompter / Pause
            </button>
            <button
              type="button"
              className="btn btn-raised"
              disabled={busy}
              onClick={() => void sendCommand({ type: 'rewindSentence' }, 'Rewound one sentence.')}
            >
              Rewind Sentence
            </button>
            <button
              type="button"
              className="btn btn-muted"
              disabled={busy}
              onClick={() =>
                void sendCommand({ type: 'adjustSpeed', delta: -0.5 }, 'Decreased speed by 0.5 wps.')
              }
            >
              Speed −0.5
            </button>
            <button
              type="button"
              className="btn btn-muted"
              disabled={busy}
              onClick={() =>
                void sendCommand({ type: 'adjustSpeed', delta: 0.5 }, 'Increased speed by 0.5 wps.')
              }
            >
              Speed +0.5
            </button>
          </div>

          {statusMsg && (
            <p role="status" style={appUi.statusBanner}>
              {statusMsg}
            </p>
          )}
          {errorMsg && (
            <p role="alert" style={appUi.errorBanner}>
              {errorMsg}
            </p>
          )}
        </header>

        <section style={appUi.card}>
          <h2 style={{ fontSize: 'var(--text-lg)' }}>Good Take &amp; Retake Markers</h2>
          <p className="text-secondary">
            Drop rational-timecode Take markers directly onto the host recording for Zero-Drift Editor Handoff.
          </p>
          <div style={appUi.row}>
            <button
              type="button"
              className="btn btn-ink"
              disabled={busy}
              onClick={() =>
                void sendCommand(
                  { type: 'dropMarker', label: 'Good Take' },
                  'Dropped Good Take marker.',
                )
              }
            >
              Mark Good Take
            </button>
            <button
              type="button"
              className="btn btn-raised"
              disabled={busy}
              onClick={() =>
                void sendCommand(
                  { type: 'dropMarker', label: 'Retake' },
                  'Dropped Retake marker.',
                )
              }
            >
              Mark Retake
            </button>
            <input
              type="text"
              maxLength={80}
              placeholder="Custom marker note…"
              aria-label="Custom Take marker label"
              style={{ ...appUi.input, flex: 1, minWidth: 180 }}
              value={customMarker}
              onChange={(e) => setCustomMarker(e.target.value)}
            />
            <button
              type="button"
              className="btn btn-muted"
              disabled={busy || !customMarker.trim()}
              onClick={async () => {
                const ok = await sendCommand(
                  { type: 'dropMarker', label: customMarker.trim() },
                  `Dropped marker "${customMarker.trim()}".`,
                )
                if (ok) setCustomMarker('')
              }}
            >
              Drop Marker
            </button>
          </div>
        </section>

        <div className="grid grid-2">
          <section style={appUi.card}>
            <h2 style={{ fontSize: 'var(--text-lg)' }}>Staged Non-Jumpy Script Edit</h2>
            <p className="text-secondary">
              Queue updated Script copy safely without jumping the talent&apos;s active reading line.
            </p>
            {snapshot?.pendingStagedEdit && (
              <div className="well" style={{ display: 'grid', gap: 8 }}>
                <div style={appUi.rowBetween}>
                  <strong>Pending Edit · {snapshot.pendingStagedEdit.authorLabel}</strong>
                  <span className="badge">Awaiting host approval</span>
                </div>
                <pre style={{ whiteSpace: 'pre-wrap', fontSize: 'var(--text-xs)' }}>
                  {snapshot.pendingStagedEdit.text}
                </pre>
              </div>
            )}
            <form onSubmit={handleStageEdit} style={{ display: 'grid', gap: 10 }}>
              <textarea
                rows={6}
                required
                placeholder="Paste revised upcoming lines or full Script update…"
                aria-label="Staged Script edit text"
                style={appUi.textarea}
                value={stagedText}
                onChange={(e) => setStagedText(e.target.value)}
              />
              <button type="submit" className="btn btn-ink" disabled={busy}>
                Stage Non-Jumpy Script Edit
              </button>
            </form>
          </section>

          <section style={appUi.card}>
            <div style={appUi.rowBetween}>
              <h2 style={{ fontSize: 'var(--text-lg)' }}>IFB Earpiece Producer Cue</h2>
              <span className="badge tabular">{cueUtf8Bytes} / 200 bytes</span>
            </div>
            <p className="text-secondary">
              Spoken quietly into talent&apos;s IFB earpiece (sanitized server-side, max 120 characters, 1 cue per 5 seconds).
            </p>
            <form onSubmit={handleSpeakCue} style={{ display: 'grid', gap: 10 }}>
              <textarea
                rows={4}
                maxLength={120}
                required
                placeholder="e.g. Slow down slightly on the pricing slide and look left camera"
                aria-label="IFB earpiece producer cue"
                style={appUi.textarea}
                value={ifbCue}
                onChange={(e) => setIfbCue(e.target.value)}
              />
              <button
                type="submit"
                className="btn btn-ink"
                disabled={busy || cueUtf8Bytes > 200}
              >
                Send IFB Earpiece Cue
              </button>
            </form>
          </section>
        </div>
      </div>
    </section>
  )
}
