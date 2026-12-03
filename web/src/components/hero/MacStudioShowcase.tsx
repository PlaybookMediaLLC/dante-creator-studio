import { useRef, useState } from 'react'

interface ShowcaseView {
  id: 'notch' | 'editor' | 'summary'
  label: string
  caption: string
  alt: string
  lightSrc: string
  lightSrcSet?: string
  darkSrc: string
  darkSrcSet?: string
  sizes?: string
  width: number
  height: number
}

const FULL_SIZES = '(max-width: 768px) calc(100vw - 64px), 1140px'

const VIEWS: ShowcaseView[] = [
  {
    id: 'notch',
    label: 'Notch Prompter',
    caption: 'Real macOS capture: teleprompter snapped directly beneath the MacBook notch with live Smart Follow voice tracking.',
    alt: 'Dante for Creators on macOS with the teleprompter overlay snapped beneath the MacBook camera notch over the studio script editor',
    lightSrc: '/images/screenshots/mac-notch-light@2x.webp',
    lightSrcSet: '/images/screenshots/mac-notch-light.webp 720w, /images/screenshots/mac-notch-light@2x.webp 1180w',
    darkSrc: '/images/screenshots/mac-notch-dark@2x.webp',
    darkSrcSet: '/images/screenshots/mac-notch-dark.webp 720w, /images/screenshots/mac-notch-dark@2x.webp 1180w',
    sizes: FULL_SIZES,
    width: 1180,
    height: 772,
  },
  {
    id: 'editor',
    label: 'Script Editor',
    caption: 'Real macOS capture: multi-page script workspace with Creator Presets, read-time estimates, and inline [bracket] cues.',
    alt: 'Dante for Creators macOS script editor showing YouTube Studio preset, pages sidebar, and stage cues',
    lightSrc: '/images/screenshots/mac-editor-light@2x.webp',
    lightSrcSet: '/images/screenshots/mac-editor-light.webp 720w, /images/screenshots/mac-editor-light@2x.webp 1180w',
    darkSrc: '/images/screenshots/mac-editor-dark@2x.webp',
    darkSrcSet: '/images/screenshots/mac-editor-dark.webp 720w, /images/screenshots/mac-editor-dark@2x.webp 1180w',
    sizes: FULL_SIZES,
    width: 1180,
    height: 772,
  },
  {
    id: 'summary',
    label: 'Take Summary',
    caption: 'Real macOS capture: instant post-take summary with duration, speaking WPM, retake count, and one-click caption & marker exports.',
    alt: 'Dante for Creators macOS Take Complete summary showing duration, speaking pace, retakes, and .SRT and .FCPXML export buttons',
    lightSrc: '/images/screenshots/mac-take-summary-light.webp',
    darkSrc: '/images/screenshots/mac-take-summary-dark.webp',
    width: 560,
    height: 332,
  },
]

export function MacStudioShowcase() {
  const [activeId, setActiveId] = useState<ShowcaseView['id']>('notch')
  const [appearance, setAppearance] = useState<'light' | 'dark'>('light')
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

  return (
    <div className="mac-showcase well">
      <div className="mac-showcase-bar">
        <div className="segmented mac-showcase-tabs" role="tablist" aria-label="Dante for Mac screenshots">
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
          className="btn btn-raised btn-sm mac-showcase-mode"
          onClick={() => setAppearance((prev) => (prev === 'dark' ? 'light' : 'dark'))}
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
        const isDark = appearance === 'dark'

        return (
          <figure
            key={view.id}
            id={`showcase-panel-${view.id}`}
            role="tabpanel"
            aria-labelledby={`showcase-tab-${view.id}`}
            tabIndex={active ? 0 : -1}
            hidden={!active}
            className={`mac-showcase-panel${isSummary ? ' summary' : ''}`}
          >
            <div className="mac-showcase-frame tile">
              <img
                src={isDark ? view.darkSrc : view.lightSrc}
                srcSet={isDark ? view.darkSrcSet : view.lightSrcSet}
                sizes={view.sizes}
                alt={view.alt}
                width={view.width}
                height={view.height}
                loading={isHero ? 'eager' : 'lazy'}
                decoding={isHero ? 'sync' : 'async'}
                fetchPriority={isHero ? 'high' : undefined}
              />
            </div>
            <figcaption className="mac-showcase-cap">{view.caption}</figcaption>
          </figure>
        )
      })}
    </div>
  )
}
