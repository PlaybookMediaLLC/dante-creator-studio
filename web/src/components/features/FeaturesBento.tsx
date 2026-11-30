import { Link } from '@tanstack/react-router'
import { BandFrame } from '../layout/BandFrame'
import { useDownloadModal } from '../layout/DownloadContext'

const EXPORT_ROW_1 = ['.fcpxml Markers', '.edl Markers', '.csv Markers', '.srt Captions', '.vtt Captions']
const EXPORT_ROW_2 = ['Final Cut Pro', 'DaVinci Resolve', 'Premiere Pro', 'Clean-pass captions', 'Retake markers']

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
              hands your editor markers and captions.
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
                  <strong>Hidden from screen sharing</strong>
                </div>
              </div>
            </div>
            <h3>Your script in the notch</h3>
            <p>
              Pin your teleprompter directly under your MacBook camera. Read
              naturally while it stays hidden from Zoom, OBS, and Loom screen
              captures.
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
                  <span className="sf-model-pill">Parakeet</span>
                  <span className="sf-model-pill">Apple Speech</span>
                </div>
              </div>
            </div>
            <h3>Smart Follow &amp; local AI</h3>
            <p>
              Pause, ad-lib, or restart a line without touching the keyboard.
              Optional speech models run fully offline, best on Apple Silicon.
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
            <h3>Markers for every editor</h3>
            <p>
              Export take markers for Final Cut Pro, DaVinci Resolve, and
              Premiere Pro, plus clean-pass .srt and .vtt captions.
            </p>
          </article>

          <article className="card pic">
            <div className="visual bg-retake" aria-hidden="true">
              <div className="center-stage">
                <div className="cf-card">
                  <div className="cf-title">Smart Retake Logged</div>
                  <div className="cf-sub">Take 2 · Clean pass isolated</div>
                  <div className="cf-markers">
                    <span>00:14 [hook]</span>
                    <span>01:02 Retake</span>
                    <span>02:38 Page 2</span>
                  </div>
                  <div className="cf-cap">✓ 3 markers logged</div>
                </div>
              </div>
            </div>
            <h3>Smart Retake &amp; markers</h3>
            <p>
              Stumble mid-sentence, start over, and keep rolling. Dante logs
              retakes, page breaks, and your <code>[bracket]</code> stage cues
              as markers.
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
                      <span>Retakes</span>
                      <strong>2</strong>
                    </div>
                  </div>
                </div>
              </div>
            </div>
            <h3>Instant Take Summary</h3>
            <p>
              See your take duration, speaking pace against your target, and
              retake count the moment you stop — then export markers and
              captions.
            </p>
          </article>

          <article className="card pic">
            <div className="visual bg-activity" aria-hidden="true">
              <div className="nt-stage">
                <div className="nt-ban nt-b1">
                  <span className="nt-ico">●</span>
                  <div className="nt-t">
                    <b>OBS WebSocket v5</b>
                    <span>Recording started · prompter rolling</span>
                  </div>
                </div>
                <div className="nt-ban nt-b2">
                  <span className="nt-ico">✓</span>
                  <div className="nt-t">
                    <b>Take Summary Ready</b>
                    <span>04:12 · 152 WPM · 2 retakes</span>
                  </div>
                </div>
                <div className="nt-ban nt-b3">
                  <span className="nt-ico">⇄</span>
                  <div className="nt-t">
                    <b>LAN Director Connected</b>
                    <span>Producer browser on local Wi-Fi</span>
                  </div>
                </div>
              </div>
            </div>
            <h3>OBS &amp; studio automation</h3>
            <p>
              Start the prompter when OBS starts recording, drive it with a
              clicker or foot pedal, and direct from any browser on your Wi-Fi.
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
                      <span>Apple Speech</span>
                      <span>Built-in</span>
                    </div>
                  </div>
                </div>
              </div>
            </div>
            <h3>Offline local AI models</h3>
            <p>
              Download benchmarked speech models once and run them on your Mac
              — no API keys and no audio uploaded. Larger models need Apple
              Silicon.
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
            <b>Universal macOS · Signed &amp; Apple Notarized</b>
            <span>
              Native SwiftUI, Hardened Runtime, and a benchmarked speech-alignment
              engine — free, with no accounts.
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
