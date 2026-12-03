import { Link } from '@tanstack/react-router'
import { PLATFORMS, ROADMAP_ITEMS } from '../../data/site'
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
            <p className="eyebrow">Pricing &amp; availability</p>
            <h2>
              Free. Mac today,
              <br />
              iPhone &amp; iPad soon.
            </h2>
          </div>
          <p className="lede">
            No subscriptions, no watermarks, no accounts, and no locked pro
            features. Dante for Mac is a free direct download; the iPhone and
            iPad app is coming to the App Store.
          </p>
        </div>

        <div className="grid grid-2 plans">
          {PLATFORMS.map((platform) => {
            const available = platform.status === 'available'
            return (
              <article
                key={platform.id}
                className={`card plan${available ? ' is-featured' : ' soon'}`}
              >
                <div className="plan-head">
                  <h3>{platform.name}</h3>
                  <span className={`badge${available ? ' badge-ink' : ''}`}>{platform.badge}</span>
                </div>

                <div className="amt">
                  <b>{platform.price}</b>
                  <span>{platform.cadence}</span>
                </div>

                <p className="sub">{platform.subtitle}</p>

                <ul className="ticks small">
                  {platform.features.map((feat) => (
                    <li key={feat}>
                      <CheckCircleIcon />
                      <span>{feat}</span>
                    </li>
                  ))}
                </ul>

                {available ? (
                  <button type="button" className="btn btn-ink btn-block" onClick={openDownload}>
                    Download for Mac
                  </button>
                ) : (
                  <Link className="btn btn-raised btn-block" to="/ios">
                    Preview iPhone &amp; iPad
                  </Link>
                )}
              </article>
            )
          })}
        </div>

        <p className="pay-note">
          <ShieldIcon />
          <span>Signed &amp; Apple notarized</span>
          <span>·</span>
          <Link to="/privacy">No telemetry · Privacy Policy</Link>
          <span>·</span>
          <Link to="/support">Free creator support</Link>
        </p>

        <div className="roadmap" id="roadmap">
          <h3>Coming later</h3>
          <p>Planned work that isn’t shipping yet. Dates aren’t promised.</p>
          <ul>
            {ROADMAP_ITEMS.map((item) => (
              <li key={item.title}>
                <b>{item.title}</b>
                <span>{item.detail}</span>
              </li>
            ))}
          </ul>
        </div>
      </div>
    </BandFrame>
  )
}
