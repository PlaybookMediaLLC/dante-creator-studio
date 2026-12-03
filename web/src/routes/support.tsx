import { breadcrumbScript } from '../data/seo'
import { createFileRoute, Link } from '@tanstack/react-router'
import { BandFrame } from '../components/layout/BandFrame'
import { SITE } from '../data/site'

export const Route = createFileRoute('/support')({
  head: () => ({
    meta: [
      { title: `Support & Troubleshooting — ${SITE.name}` },
      {
        name: 'description',
        content:
          'Setup help, macOS permissions troubleshooting, and direct email support for Dante for Creators.',
      },
      { property: 'og:title', content: `Support & Troubleshooting — ${SITE.name}` },
      {
        property: 'og:description',
        content:
          'Setup help, macOS permissions troubleshooting, and direct email support for Dante for Creators.',
      },
      { property: 'og:url', content: `${SITE.origin}/support` },
    ],
    links: [{ rel: 'canonical', href: `${SITE.origin}/support` }],
    scripts: [breadcrumbScript([{ name: 'Home', path: '/' }, { name: 'Support', path: '/support' }])],
  }),
  component: SupportPage,
})

export function SupportPage() {
  return (
    <>
      <BandFrame variant="plain">
        <div className="subpage-hero">
          <p className="eyebrow">Support · {SITE.company}</p>
          <h1>Need a hand with your studio setup?</h1>
          <p className="lede">
            Direct email support, quick troubleshooting steps, and GitHub issue
            tracking for Dante for Creators on Mac.
          </p>
          <div className="cta">
            <a className="btn btn-ink" href={`mailto:${SITE.supportEmail}`}>
              Email support
            </a>
            <Link className="btn btn-raised" to="/docs">
              Read Creator Guide
            </Link>
          </div>
        </div>
      </BandFrame>

      <BandFrame>
        <div className="pad prose is-left">
          <h2>Common Setup Fixes</h2>
          <h3>Microphone or Speech Recognition not tracking on Mac</h3>
          <p>
            Open <strong>System Settings → Privacy &amp; Security</strong> and
            confirm <strong>Dante</strong> is enabled under both{' '}
            <em>Microphone</em> and <em>Speech Recognition</em>. If you switched
            USB or wireless microphones mid-session, re-select your input device
            in <strong>Settings → Guidance → Audio &amp; pacing</strong>.
          </p>

          <h3>Remote Connection or Director Mode not connecting</h3>
          <p>
            Ensure both devices are on the same Wi-Fi subnet (not isolated guest
            Wi-Fi) and that <em>Local Network</em> permission is granted to
            Dante in macOS Privacy &amp; Security settings.
          </p>

          <h3>Verifying the Apple-notarized macOS download</h3>
          <p>
            Every official <code>.dmg</code> on GitHub Releases is signed with
            our Apple Developer ID and notarized by Apple. You can inspect any
            installed copy locally with{' '}
            <code>spctl --assess --type execute --verbose /Applications/Dante.app</code>.
          </p>

          <h2>Report a Bug or Request a Feature</h2>
          <p>
            Open a detailed report on{' '}
            <a
              href={`${SITE.githubUrl}/issues`}
              target="_blank"
              rel="noreferrer"
            >
              GitHub Issues
            </a>{' '}
            or email{' '}
            <a href={`mailto:${SITE.supportEmail}`}>{SITE.supportEmail}</a>{' '}
            directly.
          </p>
        </div>
      </BandFrame>
    </>
  )
}
