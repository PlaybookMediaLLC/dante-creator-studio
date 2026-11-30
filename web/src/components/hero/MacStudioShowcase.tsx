import { useRef, useState } from 'react'

interface ShowcaseView {
  id: 'notch' | 'editor' | 'summary'
  label: string
  caption: string
  alt: string
  light1x: string
  light2x: string
  dark1x: string
  dark2x: string
  width: number
  height: number
}

const VIEWS: ShowcaseView[] = [
  {
    id: 'notch',
    label: 'Notch Prompter',
    caption: 'Real macOS capture: teleprompter snapped directly beneath the MacBook notch with live Smart Follow voice tracking.',
    alt: 'Dante for Creators on macOS with the teleprompter overlay snapped beneath the MacBook camera notch over the studio script editor',
    light1x: '/images/screenshots/mac-notch-light.webp',
    light2x: '/images/screenshots/mac-notch-light@2x.webp',
    dark1x: '/images/screenshots/mac-notch-dark.webp',
    dark2x: '/images/screenshots/mac-notch-dark@2x.webp',
    width: 1180,
    height: 772,
  },
  {
    id: 'editor',
    label: 'Script Editor',
    caption: 'Real macOS capture: multi-page script workspace with Creator Presets, read-time estimates, and inline [bracket] cues.',
    alt: 'Dante for Creators macOS script editor showing YouTube Studio preset, pages sidebar, and stage cues',
    light1x: '/images/screenshots/mac-editor-light.webp',
    light2x: '/images/screenshots/mac-editor-light@2x.webp',
    dark1x: '/images/screenshots/mac-editor-dark.webp',
    dark2x: '/images/screenshots/mac-editor-dark@2x.webp',
    width: 1180,
    height: 772,
  },
  {
    id: 'summary',
    label: 'Take Summary',
    caption: 'Real macOS capture: instant post-take summary with duration, speaking WPM, retake count, and one-click caption & marker exports.',
    alt: 'Dante for Creators macOS Take Complete summary showing duration, speaking pace, retakes, and .SRT and .FCPXML export buttons',
    light1x: '/images/screenshots/mac-take-summary-light.webp',
    light2x: '/images/screenshots/mac-take-summary-light@2x.webp',
    dark1x: '/images/screenshots/mac-take-summary-dark.webp',
    dark2x: '/images/screenshots/mac-take-summary-dark@2x.webp',
    width: 560,
    height: 332,
  },
]

export function MacStudioShowcase() {
  const [activeId, setActiveId] = useState<ShowcaseView['id']>('notch')
  const [appearance, setAppearance] = useState<'auto' | 'light' | 'dark'>('auto')
  const tabRefs = useRef<Record<string, HTMLButtonElement | null>>({})

  const handleTabKeyDown = (e: React.KeyboardEvent<HTMLButtonElement>, idx: number) => {
    let next = idx
    if (e.key === 'ArrowRight') next = (idx + 1) % VIEWS.length
    else if (e.key === 'ArrowLeft') next = (idx - 1 + VIEWS.length) % VIEWS.length
    else if (e.key === 'Home') next = 0
    else if (e.key === 'End') next = VIEWS.length - 1
    else return

    e.preventDefault()
    const target = VIEWS[next]!
    setActiveId(target.id)
    tabRefs.current[target.id]?.focus()
  }

  const toggleAppearance = () => {
    setAppearance((prev) => (prev === 'dark' ? 'light' : 'dark'))
  }

  return (
    <div className="mac-showcase">
      <div className="mac-showcase-bar">
        <div className="mac-showcase-tabs" role="tablist" aria-label="Dante for Mac screenshots">
          {VIEWS.map((view, idx) => {
            const selected = view.id === activeId
            return (
              <button
                key={view.id}
                ref={(el) => {
                  tabRefs.current[view.id] = el
                }}
                id={`showcase-tab-${view.id}`}
                type="button"
                role="tab"
                aria-selected={selected}
                aria-controls={`showcase-panel-${view.id}`}
                tabIndex={selected ? 0 : -1}
                className={selected ? 'on' : ''}
                onClick={() => setActiveId(view.id)}
                onKeyDown={(e) => handleTabKeyDown(e, idx)}
              >
                {view.label}
              </button>
            )
          })}
        </div>

        <button
          type="button"
          className="mac-showcase-mode"
          onClick={toggleAppearance}
          aria-label={
            appearance === 'dark'
              ? 'Switch screenshot preview to Light Mode'
              : 'Switch screenshot preview to Dark Mode'
          }
        >
          {appearance === 'dark' ? 'Light preview' : 'Dark preview'}
        </button>
      </div>

      {VIEWS.map((view) => {
        const active = view.id === activeId
        const isHero = view.id === 'notch'
        const isSummary = view.id === 'summary'

        return (
          <figure
            key={view.id}
            id={`showcase-panel-${view.id}`}
            role="tabpanel"
            aria-labelledby={`showcase-tab-${view.id}`}
            hidden={!active}
            className={`mac-showcase-panel${isSummary ? ' summary' : ''}`}
          >
            <div className="mac-showcase-frame">
              {appearance === 'auto' ? (
                <picture>
                  <source
                    media="(prefers-color-scheme: dark)"
                    srcSet={`${view.dark1x} 1x, ${view.dark2x} 2x`}
                    type="image/webp"
                  />
                  <img
                    src={view.light1x}
                    srcSet={`${view.light1x} 1x, ${view.light2x} 2x`}
                    alt={view.alt}
                    width={view.width}
                    height={view.height}
                    loading={isHero ? 'eager' : 'lazy'}
                    decoding={isHero ? 'sync' : 'async'}
                    fetchPriority={isHero ? 'high' : undefined}
                  />
                </picture>
              ) : (
                <img
                  src={appearance === 'dark' ? view.dark1x : view.light1x}
                  srcSet={
                    appearance === 'dark'
                      ? `${view.dark1x} 1x, ${view.dark2x} 2x`
                      : `${view.light1x} 1x, ${view.light2x} 2x`
                  }
                  alt={view.alt}
                  width={view.width}
                  height={view.height}
                  loading={isHero ? 'eager' : 'lazy'}
                  decoding={isHero ? 'sync' : 'async'}
                  fetchPriority={isHero ? 'high' : undefined}
                />
              )}
            </div>
            <figcaption className="mac-showcase-cap">{view.caption}</figcaption>
          </figure>
        )
      })}
    </div>
  )
}
