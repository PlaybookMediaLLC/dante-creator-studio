import { Link } from '@tanstack/react-router'
import { CheckCircleIcon } from '../icons/Icons'
import { BandFrame } from '../layout/BandFrame'

export function IosShowcaseSection() {
  return (
    <BandFrame id="ios">
      <div className="cols">
        <div className="pad">
          <p className="eyebrow">Dante for iPhone &amp; iPad</p>
          <h2>
            Your studio,
            <br />
            in your pocket
          </h2>
          <p className="lede">
            Film crisp vertical or horizontal takes anywhere with a
            presenter-only teleprompter positioned right beside the camera lens
            — or pair as a wireless remote for your Mac.
          </p>

          <ul className="ticks">
            <li>
              <CheckCircleIcon />
              <span>
                Presenter-only camera recording — script never appears in saved
                Photos videos
              </span>
            </li>
            <li>
              <CheckCircleIcon />
              <span>
                Smart Follow voice tracking &amp; tap-to-scroll fallback built
                for on-location shoots
              </span>
            </li>
            <li>
              <CheckCircleIcon />
              <span>
                Bonjour LAN Studio Remote to control your Mac teleprompter over
                local Wi-Fi
              </span>
            </li>
            <li>
              <CheckCircleIcon />
              <span>
                Private iCloud Script Library sync across Mac, iPhone, and iPad
              </span>
            </li>
          </ul>

          <div className="cta">
            <Link className="btn dark" to="/ios">
              Explore iPhone &amp; iPad
            </Link>
            <Link className="btn light" to="/docs">
              Setup Guide
            </Link>
          </div>
        </div>

        <div className="art ios-art">
          <p className="ios-works">Works with iPhone, iPad &amp; Mac Studio Remote</p>
          <div className="ios-stage">
            <div className="ios-device">
              <img
                src="/images/screenshots/ios-light-home.webp"
                alt="Dante for Creators on iPhone showing Script Home and Creator Presets"
                loading="lazy"
                width={220}
                height={476}
              />
            </div>
            <div className="ios-device secondary">
              <img
                src="/images/screenshots/ios-dark-remote.webp"
                alt="Dante for Creators on iPhone showing wireless LAN Studio Remote"
                loading="lazy"
                width={205}
                height={444}
              />
            </div>
          </div>
        </div>
      </div>
    </BandFrame>
  )
}
