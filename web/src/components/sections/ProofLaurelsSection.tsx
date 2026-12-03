import { Link } from '@tanstack/react-router'
import { SITE } from '../../data/site'
import { ArrowRightIcon, WreathSvg } from '../icons/Icons'
import { BandFrame } from '../layout/BandFrame'

const ENGINEERING_LAURELS = [
  { metric: 'Offline', label: 'Optional speech models on Mac' },
  { metric: 'Universal', label: 'Apple Silicon · Intel' },
  { metric: '$0', label: 'Free · no paywalls' },
]

export function ProofLaurelsSection() {
  return (
    <BandFrame id="built">
      <div className="pad center">
        <p className="eyebrow">Engineered for Apple hardware</p>
        <h2>
          Native speed from script
          <br />
          to editor markers
        </h2>

        <div className="laurels">
          {ENGINEERING_LAURELS.map((item) => (
            <div key={item.label} className="laurel">
              <WreathSvg />
              <span>
                <b>{item.metric}</b>
                <small>{item.label}</small>
              </span>
              <WreathSvg flip />
            </div>
          ))}
        </div>

        <div className="proof-more">
          <p>
            Follow every release, speech-tracking benchmark, and roadmap pillar
            openly on GitHub.
          </p>
          <div className="cta" style={{ justifyContent: 'center', marginTop: 12 }}>
            <Link className="btn btn-raised" to="/changelog">
              <span>View release notes</span>
              <ArrowRightIcon />
            </Link>
            <a
              className="btn btn-raised"
              href={SITE.wikiUrl}
              target="_blank"
              rel="noreferrer"
            >
              <span>Strategic Roadmap Wiki</span>
              <ArrowRightIcon />
            </a>
          </div>
        </div>
      </div>
    </BandFrame>
  )
}
