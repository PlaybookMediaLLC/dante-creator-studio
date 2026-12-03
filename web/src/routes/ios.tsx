import { breadcrumbScript } from '../data/seo'
import { createFileRoute, Link } from '@tanstack/react-router'
import { CheckCircleIcon } from '../components/icons/Icons'
import { BandFrame } from '../components/layout/BandFrame'
import { FinalCtaBand } from '../components/sections/FinalCtaBand'
import { SITE } from '../data/site'

export const Route = createFileRoute('/ios')({
  head: () => ({
    meta: [
      { title: `Dante for iPhone & iPad — ${SITE.name}` },
      {
        name: 'description',
        content:
          'Coming soon to the App Store: presenter-only camera recording beside the lens, Smart Follow voice tracking, Creator Presets, and a local-Wi-Fi Studio Remote for Dante on Mac.',
      },
      { property: 'og:title', content: `Dante for iPhone & iPad — ${SITE.name}` },
      {
        property: 'og:description',
        content:
          'Dante for iPhone & iPad is coming soon to the App Store. Dante for Mac is available now as a free direct download.',
      },
      { property: 'og:url', content: `${SITE.origin}/ios` },
    ],
    links: [{ rel: 'canonical', href: `${SITE.origin}/ios` }],
    scripts: [breadcrumbScript([{ name: 'Home', path: '/' }, { name: 'iPhone & iPad', path: '/ios' }])],
  }),
  component: IosPage,
})

const IOS_SCREENS = [
  {
    src: '/images/screenshots/ios-light-home.webp',
    title: 'Studio Home & Format Presets',
    caption: 'Switch between YouTube, Shorts/Reels, Podcast, and Keynote setups in one tap.',
  },
  {
    src: '/images/screenshots/ios-dark-composer.webp',
    title: 'Multi-Page Script Composer',
    caption: 'Write multi-page scripts with [bracket] stage cues and live read-time estimates.',
  },
  {
    src: '/images/screenshots/ios-dark-remote.webp',
    title: 'Wireless LAN Studio Remote',
    caption: 'Find and control Dante on your Mac over local Wi-Fi — no cloud accounts.',
  },
  {
    src: '/images/screenshots/ios-light-library.webp',
    title: 'Creator Script Library',
    caption: 'Keep your scripts organized on device, ready for the next take.',
  },
]

export function IosPage() {
  return (
    <>
      <BandFrame variant="plain">
        <div className="subpage-hero">
          <p className="eyebrow">iOS &amp; iPadOS 26+ · Coming soon to the App Store</p>
          <h1>Your teleprompter studio, in your pocket.</h1>
          <p className="lede">
            Dante for iPhone &amp; iPad is in the works. It films straight to
            Photos with a presenter-only teleprompter beside your camera lens, and
            it can control Dante on Mac over local Wi-Fi. It is not on the App
            Store yet — Dante for Mac is available today.
          </p>
          <div className="cta">
            <Link className="btn dark" to="/docs" hash="lan-remote">
              Use Browser Monitor from any browser
            </Link>
            <Link className="btn light" to="/">
              Back to Overview
            </Link>
          </div>
        </div>
      </BandFrame>

      <BandFrame>
        <div className="pad">
          <div className="head-row">
            <div>
              <p className="eyebrow">Mobile Interface</p>
              <h2>Designed natively for iPhone &amp; iPad</h2>
            </div>
            <p className="lede">
              Every screen adapts cleanly across Light and Dark modes, portrait
              and landscape capture, and beam-splitter glass rigs.
            </p>
          </div>

          <div className="grid two">
            {IOS_SCREENS.map((screen) => (
              <article key={screen.title} className="card pic">
                <div
                  className="visual"
                  style={{
                    background: 'var(--panel)',
                    display: 'grid',
                    placeItems: 'center',
                    padding: 20,
                  }}
                >
                  <img
                    src={screen.src}
                    alt={screen.title}
                    width={480}
                    height={1043}
                    loading="lazy"
                    decoding="async"
                    style={{
                      maxHeight: '100%',
                      width: 'auto',
                      borderRadius: 20,
                      boxShadow: '0 16px 36px -12px rgba(0,0,0,0.28)',
                    }}
                  />
                </div>
                <h3>{screen.title}</h3>
                <p>{screen.caption}</p>
              </article>
            ))}
          </div>

          <ul className="ticks" style={{ marginTop: 40, maxWidth: '62ch' }}>
            <li>
              <CheckCircleIcon />
              <span>
                Presenter-only camera overlay ensures your teleprompter script
                never appears in exported videos.
              </span>
            </li>
            <li>
              <CheckCircleIcon />
              <span>
                Mirror mode supports physical beam-splitter glass hoods on both
                iPhone and iPad.
              </span>
            </li>
            <li>
              <CheckCircleIcon />
              <span>
                Planned to launch free, with no watermarks, no recording time
                caps, and no accounts.
              </span>
            </li>
          </ul>
        </div>
      </BandFrame>

      <FinalCtaBand />
    </>
  )
}
