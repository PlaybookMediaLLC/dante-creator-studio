import { Link } from '@tanstack/react-router'
import { ECOSYSTEM_BADGES } from '../../data/site'
import { ArrowRightIcon } from '../icons/Icons'
import { BandFrame } from '../layout/BandFrame'
import { useDownloadModal } from '../layout/DownloadContext'
import { LiveStudioWindow } from './LiveStudioWindow'

function EcoGlyph({ kind }: { kind: (typeof ECOSYSTEM_BADGES)[number]['kind'] }) {
  switch (kind) {
    case 'youtube':
      return (
        <svg viewBox="0 0 20 20" fill="currentColor" aria-hidden="true">
          <rect x="2" y="4.5" width="16" height="11" rx="3" fill="none" stroke="currentColor" strokeWidth="1.6" />
          <path d="M8.5 7.5 13 10l-4.5 2.5V7.5Z" />
        </svg>
      )
    case 'fcp':
      return (
        <svg viewBox="0 0 20 20" fill="none" stroke="currentColor" strokeWidth="1.6" aria-hidden="true">
          <rect x="3" y="4" width="14" height="12" rx="2.5" />
          <path d="M3 8h14M7 4l2 4M12 4l2 4" />
        </svg>
      )
    case 'resolve':
      return (
        <svg viewBox="0 0 20 20" fill="none" stroke="currentColor" strokeWidth="1.6" aria-hidden="true">
          <circle cx="10" cy="6.2" r="2.7" />
          <circle cx="6.5" cy="12.5" r="2.7" />
          <circle cx="13.5" cy="12.5" r="2.7" />
        </svg>
      )
    case 'obs':
      return (
        <svg viewBox="0 0 20 20" fill="none" stroke="currentColor" strokeWidth="1.6" aria-hidden="true">
          <circle cx="10" cy="10" r="7.2" />
          <circle cx="10" cy="10" r="2.4" />
        </svg>
      )
    case 'apple':
      return (
        <svg viewBox="0 0 20 20" fill="none" stroke="currentColor" strokeWidth="1.6" aria-hidden="true">
          <rect x="4.5" y="4.5" width="11" height="11" rx="2.5" />
          <path d="M8 2v2.5M12 2v2.5M8 15.5V18M12 15.5V18M2 8h2.5M2 12h2.5M15.5 8H18M15.5 12H18" />
        </svg>
      )
    case 'deck':
      return (
        <svg viewBox="0 0 20 20" fill="none" stroke="currentColor" strokeWidth="1.6" aria-hidden="true">
          <rect x="3" y="4" width="5.5" height="5" rx="1.2" />
          <rect x="11.5" y="4" width="5.5" height="5" rx="1.2" />
          <rect x="3" y="11" width="5.5" height="5" rx="1.2" />
          <rect x="11.5" y="11" width="5.5" height="5" rx="1.2" />
        </svg>
      )
  }
}

export function HeroSection() {
  const { openDownload, release } = useDownloadModal()

  return (
    <BandFrame variant="hero">
      <div className="hero-head">
        <Link className="badge" to="/changelog">
          <span className="badge-new">New</span>
          <span className="badge-txt">
            v{release.version} · Signed &amp; Apple Notarized + Pro Studio Suite
          </span>
          <ArrowRightIcon />
        </Link>

        <h1>
          Stay on script.
          <br />
          Never lose eye contact.
        </h1>

        <p className="hero-lede">
          Native teleprompter for Mac, iPhone, and iPad — with Smart Follow
          voice tracking, 100% offline local AI models, and zero-relink NLE
          exports. Free forever.
        </p>

        <div className="cta">
          <button
            type="button"
            className="btn dark"
            onClick={openDownload}
          >
            Download for Mac
          </button>
          <a className="btn light cta-pricing" href="#pricing">
            See what’s included
          </a>
          <Link className="btn light cta-ios" to="/ios">
            For iPhone &amp; iPad
          </Link>
        </div>

        <div className="used-by">
          <p>Built natively for your creator workflow</p>
          <div className="used-logos">
            {ECOSYSTEM_BADGES.map((item) => (
              <span
                key={item.name}
                className="eco-logo"
                style={{ '--eco-accent': item.accent } as React.CSSProperties}
              >
                <EcoGlyph kind={item.kind} />
                <span>{item.name}</span>
              </span>
            ))}
          </div>
        </div>
      </div>

      <div className="stage">
        <div className="screens">
          <figure>
            <LiveStudioWindow />
          </figure>
        </div>
      </div>
    </BandFrame>
  )
}
