import { useRef, useState } from 'react'
import { ALL_FEATURE_CATEGORIES, CREATOR_PRESETS, TOTAL_FEATURE_COUNT } from '../../data/features'
import { BandFrame } from '../layout/BandFrame'

const LANG_ROW_1 = ['English', 'Español', 'Français', 'Deutsch', '日本語', '한국어']
const LANG_ROW_2 = ['Português', 'Italiano', 'Nederlands', '中文', 'Polski', 'Türkçe']
const LANG_ROW_3 = ['Apple Speech', 'Whisper / GGUF', 'Offline models', 'Multilingual']

export function EveryCreatorSection() {
  const [presetId, setPresetId] = useState(CREATOR_PRESETS[0]!.id)
  const [showAll, setShowAll] = useState(false)
  const tabRefs = useRef<Record<string, HTMLButtonElement | null>>({})

  const preset =
    CREATOR_PRESETS.find((p) => p.id === presetId) ?? CREATOR_PRESETS[0]!

  const handlePresetKeyDown = (e: React.KeyboardEvent, idx: number) => {
    let nextIdx = idx
    if (e.key === 'ArrowRight') nextIdx = (idx + 1) % CREATOR_PRESETS.length
    else if (e.key === 'ArrowLeft')
      nextIdx = (idx - 1 + CREATOR_PRESETS.length) % CREATOR_PRESETS.length
    else if (e.key === 'Home') nextIdx = 0
    else if (e.key === 'End') nextIdx = CREATOR_PRESETS.length - 1
    else return

    e.preventDefault()
    const next = CREATOR_PRESETS[nextIdx]!
    setPresetId(next.id)
    tabRefs.current[next.id]?.focus()
  }

  return (
    <BandFrame id="everyone">
      <div className="pad">
        <div className="head-row">
          <div>
            <p className="eyebrow">For every creator</p>
            <h2>
              Made for every workflow
              <br />
              behind the lens
            </h2>
          </div>
          <p className="lede">
            Whether you shoot 60-second vertical Shorts, 30-minute YouTube
            essays, podcasts, or live keynotes — Dante adapts in one click.
          </p>
        </div>

        <div className="grid grid-3" style={{ marginTop: 40 }}>
          {/* Interactive Presets Card */}
          <article className="card pic">
            <div className="visual bg-presets">
              <div className="center-stage">
                <div className="presets-win">
                  <div className="presets-tabs" role="tablist" aria-label="Creator format presets">
                    {CREATOR_PRESETS.map((item, idx) => (
                      <button
                        key={item.id}
                        ref={(el) => {
                          tabRefs.current[item.id] = el
                        }}
                        id={`preset-tab-${item.id}`}
                        type="button"
                        role="tab"
                        aria-selected={item.id === preset.id}
                        aria-controls={`preset-panel-${item.id}`}
                        tabIndex={item.id === preset.id ? 0 : -1}
                        className={item.id === preset.id ? 'on' : ''}
                        onClick={() => setPresetId(item.id)}
                        onKeyDown={(e) => handlePresetKeyDown(e, idx)}
                      >
                        {item.label}
                      </button>
                    ))}
                  </div>
                  {CREATOR_PRESETS.map((item) => (
                    <div
                      key={item.id}
                      id={`preset-panel-${item.id}`}
                      role="tabpanel"
                      aria-labelledby={`preset-tab-${item.id}`}
                      hidden={item.id !== preset.id}
                      className="presets-spec"
                    >
                      <div>
                        <small>Target Pace</small>
                        <strong>{item.targetWpm} WPM</strong>
                      </div>
                      <div>
                        <small>Duration</small>
                        <strong>{item.duration}</strong>
                      </div>
                      <div>
                        <small>Placement</small>
                        <strong>{item.placement}</strong>
                      </div>
                      <div>
                        <small>Also sets</small>
                        <strong>{item.behaviors}</strong>
                      </div>
                    </div>
                  ))}
                </div>
              </div>
            </div>
            <h3>Creator Format Presets</h3>
            <p>{preset.description}</p>
          </article>

          {/* Multilingual Speech Card */}
          <article className="card pic">
            <div className="visual bg-languages" aria-hidden="true">
              <div className="drift-stage">
                <div className="drift-row">
                  {[...LANG_ROW_1, ...LANG_ROW_1].map((l, i) => (
                    <span key={`l1-${i}`} className="drift-pill">
                      {l}
                    </span>
                  ))}
                </div>
                <div className="drift-row rev">
                  {[...LANG_ROW_2, ...LANG_ROW_2].map((l, i) => (
                    <span key={`l2-${i}`} className="drift-pill">
                      {l}
                    </span>
                  ))}
                </div>
                <div className="drift-row">
                  {[...LANG_ROW_3, ...LANG_ROW_3].map((l, i) => (
                    <span key={`l3-${i}`} className="drift-pill">
                      {l}
                    </span>
                  ))}
                </div>
              </div>
            </div>
            <h3>Multilingual speech tracking</h3>
            <p>
              Track scripts in your language with Apple Speech locales or
              multilingual offline models on Mac, including right-to-left
              scripts.
            </p>
          </article>

          {/* Studio Automation & Integrations Card */}
          <article className="card pic">
            <div className="visual bg-integrations" aria-hidden="true">
              <div className="center-stage">
                <div className="glass-tiles">
                  <div className="glass-tile">
                    <span style={{ fontSize: 20 }}>●</span>
                    <span>OBS v5</span>
                  </div>
                  <div className="glass-tile">
                    <span style={{ fontSize: 20 }}>⇄</span>
                    <span>Director</span>
                  </div>
                  <div className="glass-tile">
                    <span style={{ fontSize: 18 }}>⌘</span>
                    <span>dante://</span>
                  </div>
                </div>
              </div>
            </div>
            <h3>OBS, Director Console &amp; deep links</h3>
            <p>
              Sync the prompter with OBS recording, direct talent from any
              browser on local Wi-Fi, or launch scripts via <code>dante://</code>{' '}
              links.
            </p>
          </article>
        </div>

        <div className="fx-toggle-wrap">
          <button
            type="button"
            className="btn btn-raised"
            aria-expanded={showAll}
            aria-controls="all-features-list"
            onClick={() => setShowAll((prev) => !prev)}
          >
            {showAll ? 'Hide the full list' : `See all ${TOTAL_FEATURE_COUNT} studio features`}
          </button>
        </div>

        <div className="fx-all" id="all-features-list" hidden={!showAll}>
          {ALL_FEATURE_CATEGORIES.map((group) => (
            <div key={group.title} className="fx-group">
              <h4>
                {group.title}
                <span className="badge tabular">{group.items.length}</span>
              </h4>
              <ul>
                {group.items.map((item) => (
                  <li key={item}>{item}</li>
                ))}
              </ul>
            </div>
          ))}
        </div>
      </div>
    </BandFrame>
  )
}
