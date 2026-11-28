import { Link } from '@tanstack/react-router'
import { BandFrame } from '../layout/BandFrame'
import { useDownloadModal } from '../layout/DownloadContext'

const EXPORT_ROW_1 = ['.FCPXML', '.EDL Markers', '.SRT Subtitles', '.VTT Captions', 'OBS WebSocket v5']
const EXPORT_ROW_2 = ['Final Cut Pro', 'DaVinci Resolve', 'Premiere Pro', 'Stream Deck', 'Handoff Pack']

export function FeaturesBento() {
  const { openDownload } = useDownloadModal()

  return (
    <BandFrame id="features">
      <div className="pad">
        <div className="head-row">
          <div>
            <p className="eyebrow">Features</p>
            <h2>
              Built for the details other
              <br />
              teleprompters leave out
            </h2>
          </div>
          <div>
            <p className="lede">
              Most prompters stop at scrolling text. Dante follows your voice,
              catches retakes automatically, hides from screen capture, and
              exports clean timelines into your editor.
            </p>
            <div className="cta" style={{ marginTop: 20 }}>
              <button type="button" className="btn dark" onClick={openDownload}>
                Download for Mac
              </button>
            </div>
          </div>
        </div>

        {/* 2 Large Top Bento Cards */}
        <div className="grid two">
          <article className="card big">
            <div className="visual bg-notch" aria-hidden="true">
              <div className="notch-stage">
                <div className="notch-menubar">
                  <span>Dante · File · Edit · View</span>
                  <span>OBS Synced · 9:41</span>
                </div>
                <div className="notch-island">
                  <div className="notch-cam" />
                  <div className="notch-script">
                    <span className="w1">Keep your gaze </span>
                    <span className="w2">locked on the lens </span>
                    <span className="w3">while Dante tracks </span>
                    <span className="w4">every word live.</span>
                  </div>
                  <div className="notch-status">
                    <b>● Smart Follow · 152 WPM</b>
                    <span>Hidden from Share</span>
                  </div>
                </div>
                <div className="notch-under">
                  <span>Screen capture sees your clean desktop</span>
                  <strong>NSWindow.SharingType.none</strong>
                </div>
              </div>
            </div>
            <h3>Your script in the notch</h3>
            <p>
              Pin your teleprompter directly under your MacBook camera. Read
              naturally while staying completely invisible in Zoom, OBS, and
              Loom.
            </p>
          </article>

          <article className="card big">
            <div className="visual bg-ai" aria-hidden="true">
              <div className="sf-stage">
                <div className="sf-card">
                  <div className="sf-top">
                    <span>Smith–Waterman Streaming Alignment</span>
                    <span className="sf-badge">Smart Retake Detected</span>
                  </div>
                  <div className="sf-lines">
                    <span className="stumble">
                      Today we are shipping our new— wait, let me redo that.
                    </span>{' '}
                    <span className="clean">
                      Today we are shipping a faster, completely offline studio
                      workflow.
                    </span>
                  </div>
                </div>
                <div className="sf-models">
                  <span className="sf-model-pill active">Qwen3-ASR 1.7B</span>
                  <span className="sf-model-pill">Nemotron 3.5</span>
                  <span className="sf-model-pill">Canary 180M</span>
                  <span className="sf-model-pill">Apple Speech</span>
                </div>
              </div>
            </div>
            <h3>Smart Follow &amp; local AI</h3>
            <p>
              Pause, ad-lib, or restart a line without touching the keyboard.
              Optional local GGUF models run 100% offline on Apple Silicon.
            </p>
          </article>
        </div>

        {/* 6 Small Picture Bento Cards (2 rows of 3) */}
        <div className="grid three">
          <article className="card pic">
            <div className="visual bg-exports" aria-hidden="true">
              <div className="drift-stage">
                <div className="drift-row">
                  {[...EXPORT_ROW_1, ...EXPORT_ROW_1].map((label, idx) => (
                    <span key={`e1-${idx}`} className="drift-pill">
                      {label}
                    </span>
                  ))}
                </div>
                <div className="drift-row rev">
                  {[...EXPORT_ROW_2, ...EXPORT_ROW_2].map((label, idx) => (
                    <span key={`e2-${idx}`} className="drift-pill">
                      {label}
                    </span>
                  ))}
                </div>
              </div>
            </div>
            <h3>Every NLE &amp; export format</h3>
            <p>
              Export clean rough-cut timelines and subtitles straight to Final
              Cut Pro, DaVinci Resolve, and Premiere in one click.
            </p>
          </article>

          <article className="card pic">
            <div className="visual bg-retake" aria-hidden="true">
              <div className="center-stage">
                <div className="cf-card">
                  <div className="cf-title">Smart Retake Logged</div>
                  <div className="cf-sub">Take 2 · Clean pass isolated</div>
                  <div className="cf-markers">
                    <span>00:14 Hook</span>
                    <span>01:02 B-Roll</span>
                    <span>02:38 CTA</span>
                  </div>
                  <div className="cf-cap">✓ 3 clean markers stamped</div>
                </div>
              </div>
            </div>
            <h3>Smart Retake &amp; markers</h3>
            <p>
              Stumble mid-sentence, start over, and keep rolling. Dante tags
              retakes and stamps <code>[B-ROLL]</code> and chapter cues
              automatically.
            </p>
          </article>

          <article className="card pic">
            <div className="visual bg-summary" aria-hidden="true">
              <div className="center-stage">
                <div className="sm-sheet">
                  <div className="sm-head">
                    <span>Studio Take Summary</span>
                    <b>Take 2 · Keeper</b>
                  </div>
                  <div className="sm-rows">
                    <div>
                      <span>Clean duration</span>
                      <strong>04:12</strong>
                    </div>
                    <div>
                      <span>Average cadence</span>
                      <strong>152 WPM</strong>
                    </div>
                    <div>
                      <span>Retakes excised</span>
                      <strong>2 (-38s)</strong>
                    </div>
                  </div>
                </div>
              </div>
            </div>
            <h3>Instant Take Summary</h3>
            <p>
              See your clean-pass runtime, speaking pace, and retake timestamps
              the second you hit Stop — ready to export as a Handoff Pack.
            </p>
          </article>

          <article className="card pic">
            <div className="visual bg-activity" aria-hidden="true">
              <div className="nt-stage">
                <div className="nt-ban nt-b1">
                  <span className="nt-ico">●</span>
                  <div className="nt-t">
                    <b>OBS WebSocket v5</b>
                    <span>Recording started with countdown</span>
                  </div>
                </div>
                <div className="nt-ban nt-b2">
                  <span className="nt-ico">✓</span>
                  <div className="nt-t">
                    <b>Take Summary Ready</b>
                    <span>04:12 clean · .FCPXML + .SRT exported</span>
                  </div>
                </div>
                <div className="nt-ban nt-b3">
                  <span className="nt-ico">⇄</span>
                  <div className="nt-t">
                    <b>LAN Director Connected</b>
                    <span>iPad Pro synced on local Wi-Fi</span>
                  </div>
                </div>
              </div>
            </div>
            <h3>OBS &amp; studio automation</h3>
            <p>
              Start OBS recording automatically on countdown, trigger cues via
              Stream Deck or foot pedal, and direct from any local browser.
            </p>
          </article>

          <article className="card pic">
            <div className="visual bg-models" aria-hidden="true">
              <div className="center-stage">
                <div className="xl-win">
                  <div className="xl-top">
                    <span>On-Device Speech Engine</span>
                    <span className="xl-tag">100% Offline</span>
                  </div>
                  <div className="xl-list">
                    <div className="xl-row on">
                      <span>Qwen3-ASR 1.7B GGUF</span>
                      <strong>Active</strong>
                    </div>
                    <div className="xl-row">
                      <span>Nemotron 3.5 Streaming</span>
                      <span>Ready</span>
                    </div>
                    <div className="xl-row">
                      <span>Apple Speech On-Device</span>
                      <span>Built-in</span>
                    </div>
                  </div>
                </div>
              </div>
            </div>
            <h3>Offline local AI models</h3>
            <p>
              Download benchmarked GGUF speech models directly on Mac. Zero
              cloud latency, zero API keys, and zero audio ever uploaded.
            </p>
          </article>

          <article className="card pic">
            <div className="visual bg-voice" aria-hidden="true">
              <div className="vo-stage">
                <div className="vo-pill">
                  <div className="vo-ring">
                    <span />
                  </div>
                  <div className="vo-eq">
                    <i style={{ '--h': '10px', '--d': '0.45s' } as React.CSSProperties} />
                    <i style={{ '--h': '18px', '--d': '0.38s' } as React.CSSProperties} />
                    <i style={{ '--h': '14px', '--d': '0.52s' } as React.CSSProperties} />
                    <i style={{ '--h': '20px', '--d': '0.41s' } as React.CSSProperties} />
                    <i style={{ '--h': '11px', '--d': '0.49s' } as React.CSSProperties} />
                  </div>
                  <div className="vo-txt">
                    <b>Tracking at 152 WPM</b>
                    <small>Target 145–160 WPM · On pace</small>
                  </div>
                </div>
                <div className="vo-key">Space · Pause / Resume</div>
              </div>
            </div>
            <h3>Voice-tracked pacing HUD</h3>
            <p>
              Real-time speech activity and WPM cadence feedback keep your
              delivery crisp and unhurried from hook to call-to-action.
            </p>
          </article>
        </div>

        <div className="proof">
          <div className="proof-copy">
            <b>Universal macOS + iOS 26 · Signed &amp; Apple Notarized</b>
            <span>
              Native SwiftUI architecture, App Sandbox hardened, and speech-alignment
              benchmarked — 100% free with zero accounts.
            </span>
          </div>
          <Link className="btn light" to="/docs">
            Read the Creator Guide
          </Link>
        </div>
      </div>
    </BandFrame>
  )
}
