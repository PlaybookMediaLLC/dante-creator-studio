import { Link } from '@tanstack/react-router'
import { COMPARISONS } from '../../data/features'
import { FREE_EDITIONS } from '../../data/site'
import { CheckCircleIcon, ShieldIcon } from '../icons/Icons'
import { BandFrame } from '../layout/BandFrame'
import { useDownloadModal } from '../layout/DownloadContext'

export function FreeEditionsSection() {
  const { openDownload } = useDownloadModal()

  return (
    <BandFrame id="pricing">
      <div className="pad">
        <div className="head-row">
          <div>
            <p className="eyebrow">Pricing</p>
            <h2>
              Every feature,
              <br />
              100% free
            </h2>
          </div>
          <p className="lede">
            No subscriptions, no watermarks, no accounts, and no locked pro
            features. Download Dante for Mac, iPhone, and iPad free and start
            filming in minutes.
          </p>
        </div>

        <div className="grid three plans">
          {FREE_EDITIONS.map((edition) => (
            <article
              key={edition.id}
              className={`card plan${edition.highlighted ? ' feature' : ''}`}
            >
              {edition.pills && (
                <div className="pills">
                  <span className="best">{edition.pills.best}</span>
                  <span className="offer">{edition.pills.offer}</span>
                </div>
              )}

              <div className="plan-head">
                <h3>{edition.name}</h3>
                {edition.badge && <span className="tag">{edition.badge}</span>}
              </div>

              <div className="amt">
                <b>{edition.price}</b>
                <span>{edition.cadence}</span>
              </div>

              <p className="sub">{edition.subtitle}</p>

              <ul className="ticks small">
                {edition.features.map((feat) => (
                  <li key={feat}>
                    <CheckCircleIcon />
                    <span>{feat}</span>
                  </li>
                ))}
              </ul>

              {edition.ctaKind === 'download' ? (
                <button
                  type="button"
                  className={`btn wide ${edition.highlighted ? 'dark' : 'light'}`}
                  onClick={openDownload}
                >
                  {edition.ctaLabel}
                </button>
              ) : (
                <Link className="btn wide light" to="/ios">
                  {edition.ctaLabel}
                </Link>
              )}
            </article>
          ))}
        </div>

        <p className="pay-note">
          <ShieldIcon />
          <span>Signed &amp; Apple notarized</span>
          <span>·</span>
          <Link to="/privacy">Zero telemetry &amp; Privacy Policy</Link>
          <span>·</span>
          <Link to="/support">Free creator support</Link>
        </p>

        <h3 id="compare" className="vs-head">
          Still deciding? See how Dante compares.
        </h3>
        <div className="grid three vs">
          {COMPARISONS.map((comp) => (
            <Link
              key={comp.slug}
              className="card pic vs-card"
              to="/compare/$competitor"
              params={{ competitor: comp.slug }}
            >
              <div className={`visual vs-box ${comp.bgClass}`} aria-hidden="true">
                <b>{comp.cardTitle}</b>
              </div>
              <h3>{comp.cardTitle}</h3>
              <p>{comp.cardSummary}</p>
            </Link>
          ))}
        </div>
      </div>
    </BandFrame>
  )
}
