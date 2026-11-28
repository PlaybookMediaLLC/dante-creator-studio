import { useEffect, useRef, useState } from 'react'

interface DemoScript {
  id: string
  title: string
  preset: string
  columnWidth: string
  duration: string
  wpm: number
  spoken: string
  activeWord: string
  upcoming: string
  cue: string
  cueKind: 'broll' | 'pause'
  takeSummary: { cleanDuration: string; retakes: number; pace: string; markers: number }
}

const WORKSPACE_TABS = [
  { id: 'composer', label: 'Composer' },
  { id: 'prompter', label: 'Notch Live' },
  { id: 'summary', label: 'Take Summary' },
] as const

type WorkspaceTabId = (typeof WORKSPACE_TABS)[number]['id']

const DEMO_SCRIPTS: DemoScript[] = [
  {
    id: 'launch',
    title: 'Q4 Creator Studio Walkthrough',
    preset: 'YouTube 16:9',
    columnWidth: '460 pt',
    duration: '04:12',
    wpm: 152,
    spoken: 'Most creators still choose between memorizing every line or glancing away from the lens.',
    activeWord: 'Dante',
    upcoming: 'pins your script right beneath the MacBook camera and follows your voice word for word — completely hidden from Zoom and OBS.',
    cue: '[B-ROLL: NOTCH CLOSEUP]',
    cueKind: 'broll',
    takeSummary: { cleanDuration: '03:54', retakes: 2, pace: '152 WPM', markers: 6 },
  },
  {
    id: 'shorts',
    title: '60-Second Lighting Hook',
    preset: 'Shorts 9:16',
    columnWidth: '340 pt',
    duration: '00:54',
    wpm: 174,
    spoken: 'Stop placing your teleprompter twelve inches below your camera lens.',
    activeWord: 'Move',
    upcoming: 'your column to 340 points directly beneath the notch so viewers never catch your eyes drifting side to side.',
    cue: '[PAUSE · 0.8s]',
    cueKind: 'pause',
    takeSummary: { cleanDuration: '00:51', retakes: 1, pace: '174 WPM', markers: 3 },
  },
  {
    id: 'podcast',
    title: 'Episode 48 — Offline AI Audio',
    preset: 'Podcast',
    columnWidth: '540 pt',
    duration: '08:30',
    wpm: 138,
    spoken: 'Every local GGUF model downloads once and runs directly on Apple Silicon.',
    activeWord: 'Nothing',
    upcoming: 'from your microphone or script library ever touches a remote cloud server while you record.',
    cue: '[B-ROLL: LOCAL MODELS]',
    cueKind: 'broll',
    takeSummary: { cleanDuration: '08:11', retakes: 3, pace: '138 WPM', markers: 9 },
  },
  {
    id: 'keynote',
    title: 'Product Keynote Demo',
    preset: 'Keynote',
    columnWidth: '620 pt',
    duration: '12:05',
    wpm: 132,
    spoken: 'When you finish filming, switch straight into Final Cut Pro or DaVinci Resolve.',
    activeWord: 'Every',
    upcoming: 'clean take, chapter marker, and word-timed subtitle exports in a single Studio Handoff Pack.',
    cue: '[PAUSE · SLIDE 4]',
    cueKind: 'pause',
    takeSummary: { cleanDuration: '11:42', retakes: 2, pace: '132 WPM', markers: 11 },
  },
]

export function LiveStudioWindow() {
  const containerRef = useRef<HTMLDivElement>(null)
  const tabRefs = useRef<Record<WorkspaceTabId, HTMLButtonElement | null>>({
    composer: null,
    prompter: null,
    summary: null,
  })
  const [scale, setScale] = useState<number | null>(null)
  const [selectedId, setSelectedId] = useState(DEMO_SCRIPTS[0]!.id)
  const [activeTab, setActiveTab] = useState<WorkspaceTabId>('composer')
  const [dark, setDark] = useState(false)

  useEffect(() => {
    const el = containerRef.current
    if (!el) return
    const update = () => {
      const width = el.clientWidth
      if (width > 0) setScale(width / 1324)
    }
    update()
    const observer = new ResizeObserver(update)
    observer.observe(el)
    return () => observer.disconnect()
  }, [])

  const current = DEMO_SCRIPTS.find((s) => s.id === selectedId) ?? DEMO_SCRIPTS[0]!

  const handleTabKeyDown = (e: React.KeyboardEvent, idx: number) => {
    let nextIdx = idx
    if (e.key === 'ArrowRight') nextIdx = (idx + 1) % WORKSPACE_TABS.length
    else if (e.key === 'ArrowLeft')
      nextIdx = (idx - 1 + WORKSPACE_TABS.length) % WORKSPACE_TABS.length
    else if (e.key === 'Home') nextIdx = 0
    else if (e.key === 'End') nextIdx = WORKSPACE_TABS.length - 1
    else return

    e.preventDefault()
    const next = WORKSPACE_TABS[nextIdx]!
    setActiveTab(next.id)
    tabRefs.current[next.id]?.focus()
  }

  return (
    <div
      ref={containerRef}
      role="region"
      className="app-view"
      aria-label="Interactive Dante for Creators macOS workspace preview"
    >
      <div
        className="gx"
        style={
          {
            '--app-scale': String(scale ?? 0.8),
            opacity: scale === null ? 0 : 1,
            transition: 'opacity 0.15s ease',
          } as React.CSSProperties
        }
      >
        <div className={`gx-win${dark ? ' dark' : ''}`}>
          {/* Left macOS Navigation Rail */}
          <div className="gx-rail">
            <div className="gx-lights" aria-hidden="true">
              <i className="r" />
              <i className="y" />
              <i className="g" />
            </div>

            <button
              type="button"
              className={`gx-rbtn${activeTab === 'composer' ? ' on' : ''}`}
              aria-label="Script Composer"
              aria-pressed={activeTab === 'composer'}
              onClick={() => setActiveTab('composer')}
            >
              ✎
            </button>
            <button
              type="button"
              className={`gx-rbtn${activeTab === 'prompter' ? ' on' : ''}`}
              aria-label="Live Notch Prompter"
              aria-pressed={activeTab === 'prompter'}
              onClick={() => setActiveTab('prompter')}
            >
              ▶
            </button>
            <button
              type="button"
              className={`gx-rbtn${activeTab === 'summary' ? ' on' : ''}`}
              aria-label="Take Summary"
              aria-pressed={activeTab === 'summary'}
              onClick={() => setActiveTab('summary')}
            >
              ▤
            </button>

            <button
              type="button"
              className="gx-theme-btn"
              aria-label={dark ? 'Switch preview to Light Mode' : 'Switch preview to Dark Mode'}
              aria-pressed={dark}
              onClick={() => setDark((prev) => !prev)}
              title="Toggle macOS Light / Dark preview"
            >
              {dark ? '☀' : '☾'}
            </button>
          </div>

          {/* Script Library Sidebar */}
          <div className="gx-sidebar">
            <button
              type="button"
              className="gx-new-btn"
              onClick={() => {
                setSelectedId(DEMO_SCRIPTS[0]!.id)
                setActiveTab('composer')
              }}
            >
              <span>New Script</span>
              <kbd>⌘N</kbd>
            </button>

            <div className="gx-sec-lbl">Creator Library</div>
            <div className="gx-script-list">
              {DEMO_SCRIPTS.map((script) => (
                <button
                  key={script.id}
                  type="button"
                  className={`gx-script-item${script.id === current.id ? ' on' : ''}`}
                  aria-current={script.id === current.id ? 'true' : undefined}
                  onClick={() => setSelectedId(script.id)}
                >
                  <b>{script.title}</b>
                  <span>
                    <em>{script.preset}</em>
                    <em>{script.duration}</em>
                  </span>
                </button>
              ))}
            </div>

            <div className="gx-sec-lbl" style={{ marginTop: 'auto' }}>
              Active Speech Engine
            </div>
            <div className="gx-script-item on" style={{ cursor: 'default' }}>
              <b>Qwen3-ASR 1.7B (Offline)</b>
              <span>
                <em>Apple Silicon Metal</em>
                <em>100% Local</em>
              </span>
            </div>
          </div>

          {/* Main Workspace */}
          <div className="gx-workspace">
            <div className="gx-topbar">
              <div className="gx-tabs" role="tablist" aria-label="Workspace views">
                {WORKSPACE_TABS.map((tab, idx) => (
                  <button
                    key={tab.id}
                    ref={(el) => {
                      tabRefs.current[tab.id] = el
                    }}
                    id={`studio-tab-${tab.id}`}
                    type="button"
                    role="tab"
                    aria-selected={activeTab === tab.id}
                    aria-controls={`studio-panel-${tab.id}`}
                    tabIndex={activeTab === tab.id ? 0 : -1}
                    className={activeTab === tab.id ? 'on' : ''}
                    onClick={() => setActiveTab(tab.id)}
                    onKeyDown={(e) => handleTabKeyDown(e, idx)}
                  >
                    {tab.label}
                  </button>
                ))}
              </div>

              <div className="gx-status-pills">
                <span className="gx-chip">{current.preset}</span>
                <span className="gx-chip">Hidden from Screen Share</span>
                <span className="gx-chip live">
                  <i className="dot" />
                  Smart Follow Active
                </span>
              </div>
            </div>

            <div className="gx-body">
              <div
                id={`studio-panel-${activeTab}`}
                role="tabpanel"
                aria-labelledby={`studio-tab-${activeTab}`}
                className="gx-editor"
              >
                <div>
                  <div className="gx-editor-title">{current.title}</div>
                  <div className="gx-editor-meta" style={{ marginTop: 6 }}>
                    <span>Est. runtime {current.duration}</span>
                    <span>·</span>
                    <span>Target {current.wpm} WPM</span>
                    <span>·</span>
                    <span>OBS WebSocket v5 Ready</span>
                  </div>
                </div>

                {activeTab === 'summary' && (
                  <div className="gx-script-lines">
                    <p style={{ margin: 0 }}>
                      <strong>Take 2 — Clean Pass Ready</strong>
                    </p>
                    <p style={{ margin: 0 }}>
                      Smart Retake excised {current.takeSummary.retakes} line
                      restarts automatically and stamped{' '}
                      {current.takeSummary.markers} NLE cue markers for Final Cut
                      Pro and DaVinci Resolve.
                    </p>
                    <div className="gx-metrics" style={{ marginTop: 8 }}>
                      <div className="gx-metric-card">
                        <small>Clean-Pass Duration</small>
                        <b>{current.takeSummary.cleanDuration}</b>
                      </div>
                      <div className="gx-metric-card">
                        <small>Average Pacing</small>
                        <b>{current.takeSummary.pace}</b>
                      </div>
                    </div>
                  </div>
                )}

                {activeTab === 'prompter' && (
                  <div className="gx-live-stage">
                    <div className="gx-live-bar">
                      <span>Notch Teleprompter Live · {current.columnWidth}</span>
                      <b>● Tracking {current.wpm} WPM · NSWindow.SharingType.none</b>
                    </div>
                    <p className="gx-live-copy">
                      {current.spoken} <strong>{current.activeWord}</strong>{' '}
                      {current.upcoming}
                    </p>
                    <div className="gx-live-bar">
                      <span>Upcoming cue: {current.cue}</span>
                      <span>Space to pause · Esc to exit</span>
                    </div>
                  </div>
                )}

                {activeTab === 'composer' && (
                  <div className="gx-script-lines">
                    <p style={{ margin: 0 }}>
                      <span className="spoken">{current.spoken} </span>
                      <span className="active-word">{current.activeWord}</span>{' '}
                      {current.upcoming}
                    </p>
                    <p style={{ margin: 0 }}>
                      <span
                        className={`gx-cue${current.cueKind === 'pause' ? ' pause' : ''}`}
                      >
                        {current.cue}
                      </span>
                      Switch cleanly between MacBook Notch, Floating Glass, or
                      External Mirror mode without losing your place.
                    </p>
                  </div>
                )}

                <div className="gx-export-bar">
                  <span className="gx-export-pill">.FCPXML Rough Cut</span>
                  <span className="gx-export-pill">.EDL Markers</span>
                  <span className="gx-export-pill">.SRT / .VTT Subtitles</span>
                  <span className="gx-export-pill">Studio Handoff Pack</span>
                </div>
              </div>

              <div className="gx-inspector">
                <div className="gx-notch-preview">
                  <div className="gx-notch-cap">
                    <span>Notch Overlay · {current.columnWidth}</span>
                    <b>● Tracking {current.wpm} WPM</b>
                  </div>
                  <div className="gx-notch-text">
                    {current.spoken.slice(-42)}{' '}
                    <strong>{current.activeWord}</strong>{' '}
                    {current.upcoming.slice(0, 56)}…
                  </div>
                </div>

                <div className="gx-metrics">
                  <div className="gx-metric-card">
                    <small>Live Pace</small>
                    <b>{current.wpm} WPM</b>
                  </div>
                  <div className="gx-metric-card">
                    <small>Retakes Marked</small>
                    <b>{current.takeSummary.retakes}</b>
                  </div>
                </div>

                <div className="gx-metric-card">
                  <small>LAN Director &amp; iOS Remote</small>
                  <b style={{ fontSize: 15, marginTop: 6 }}>
                    Local Wi-Fi · Zero Cloud Relay
                  </b>
                </div>
              </div>
            </div>
          </div>
        </div>
      </div>
    </div>
  )
}
