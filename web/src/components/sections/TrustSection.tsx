import { useRef, useState } from 'react'
import { Link } from '@tanstack/react-router'
import {
  BoltIcon,
  CpuIcon,
  EyeOffIcon,
  ShieldIcon,
  WifiIcon,
} from '../icons/Icons'
import { BandFrame } from '../layout/BandFrame'

type TrustKey = 'notarized' | 'offline' | 'screenshare' | 'lan' | 'native'

interface TrustItem {
  key: TrustKey
  label: string
  title: string
  caption: string
  icon: 'shield' | 'cpu' | 'eye' | 'wifi' | 'bolt'
}

const TRUST_ITEMS: TrustItem[] = [
  {
    key: 'notarized',
    label: 'Signed & notarized by Apple',
    title: 'Developer ID signed & Apple notarized',
    caption:
      'Every macOS release is signed with a Developer ID certificate, built with the Hardened Runtime, notarized by Apple, and stapled before shipping.',
    icon: 'shield',
  },
  {
    key: 'offline',
    label: 'Scripts stay on your Mac',
    title: 'No accounts, no telemetry',
    caption:
      'Scripts are stored locally, and optional offline speech models keep microphone audio on your Mac. Dante has no account system, analytics, or script server.',
    icon: 'cpu',
  },
  {
    key: 'screenshare',
    label: 'Hidden from screen shares by default',
    title: 'Left out of screen capture',
    caption:
      'Dante excludes its overlay window from macOS screen capture, so viewers and recordings see your desktop without the script. Always do a quick test with your capture setup.',
    icon: 'eye',
  },
  {
    key: 'lan',
    label: 'Local Wi-Fi remote & director sync',
    title: 'Direct local-network pairing',
    caption:
      'Open Browser Monitor or Director Console from any phone, tablet, or producer browser on your studio Wi-Fi — script text stays on your local network.',
    icon: 'wifi',
  },
  {
    key: 'native',
    label: 'Native SwiftUI on Apple Silicon',
    title: 'Native responsiveness',
    caption:
      'Built natively in SwiftUI with no Electron wrapper. Offline speech models use Metal acceleration on Apple Silicon.',
    icon: 'bolt',
  },
]

function TrustIcon({ icon }: { icon: TrustItem['icon'] }) {
  switch (icon) {
    case 'shield':
      return <ShieldIcon />
    case 'cpu':
      return <CpuIcon />
    case 'eye':
      return <EyeOffIcon />
    case 'wifi':
      return <WifiIcon />
    case 'bolt':
      return <BoltIcon />
  }
}

export function TrustSection() {
  const [active, setActive] = useState<TrustKey>('notarized')
  const tabRefs = useRef<Record<TrustKey, HTMLButtonElement | null>>({
    notarized: null,
    offline: null,
    screenshare: null,
    lan: null,
    native: null,
  })
  const handleTabKeyDown = (e: React.KeyboardEvent, idx: number) => {
    let nextIdx = idx
    if (e.key === 'ArrowDown' || e.key === 'ArrowRight')
      nextIdx = (idx + 1) % TRUST_ITEMS.length
    else if (e.key === 'ArrowUp' || e.key === 'ArrowLeft')
      nextIdx = (idx - 1 + TRUST_ITEMS.length) % TRUST_ITEMS.length
    else if (e.key === 'Home') nextIdx = 0
    else if (e.key === 'End') nextIdx = TRUST_ITEMS.length - 1
    else return

    e.preventDefault()
    const next = TRUST_ITEMS[nextIdx]!
    setActive(next.key)
    tabRefs.current[next.key]?.focus()
  }

  return (
    <BandFrame id="trust">
      <div className="cols">
        <div className="art">
          {TRUST_ITEMS.map((pane) => (
            <div
              key={pane.key}
              id={`trust-panel-${pane.key}`}
              role="tabpanel"
              aria-labelledby={`trust-tab-${pane.key}`}
              hidden={pane.key !== active}
              className="tpane"
            >
              {pane.key === 'notarized' && (
                <div className="gatekeeper-dlg" aria-hidden="true">
                  <img
                    src="/images/dante-icon-108.webp"
                    alt=""
                    width={52}
                    height={52}
                  />
                  <h4>“Dante” is verified by Apple</h4>
                  <p>
                    Developer ID signed, built with the Hardened Runtime, and
                    notarized by Apple after a check for malicious software.
                  </p>
                  <div className="gk-btns">
                    <span>Cancel</span>
                    <span className="primary">Open</span>
                  </div>
                </div>
              )}

              {pane.key === 'offline' && (
                <div className="xl-win" aria-hidden="true">
                  <div className="xl-top">
                    <span>Local processing</span>
                    <span className="xl-tag">No telemetry</span>
                  </div>
                  <div className="xl-list">
                    <div className="xl-row on">
                      <span>Audio with offline model</span>
                      <strong>On your Mac</strong>
                    </div>
                    <div className="xl-row">
                      <span>Script Library Storage</span>
                      <span>Local</span>
                    </div>
                    <div className="xl-row">
                      <span>Developer Analytics Servers</span>
                      <span>None</span>
                    </div>
                  </div>
                </div>
              )}

              {pane.key === 'screenshare' && (
                <div className="shield-stage" aria-hidden="true">
                  <div className="shield-badge">
                    <EyeOffIcon />
                    <span>Hidden from screen capture</span>
                  </div>
                  <p style={{ margin: '14px 0 0', fontSize: 13, color: 'var(--muted)' }}>
                    Dante asks macOS to exclude the teleprompter window from screen
                    capture. Capture tools vary, so do a quick test recording first.
                  </p>
                </div>
              )}

              {pane.key === 'lan' && (
                <div className="qr-card" aria-hidden="true">
                  <div className="qr-grid">
                    {Array.from({ length: 25 }).map((_, idx) => (
                      <i
                        key={idx}
                        className={
                          [3, 7, 11, 13, 17, 21].includes(idx) ? 'off' : ''
                        }
                      />
                    ))}
                  </div>
                  <strong style={{ display: 'block', fontSize: 14 }}>
                    Local Wi-Fi Director Console
                  </strong>
                  <span style={{ fontSize: 12, color: 'var(--muted)' }}>
                    Open in any browser on your LAN — no cloud relay
                  </span>
                </div>
              )}

              {pane.key === 'native' && (
                <div className="speed-gauge" aria-hidden="true">
                  <svg viewBox="0 0 170 170">
                    <circle className="track" cx="85" cy="85" r="74" />
                    <circle className="arc" cx="85" cy="85" r="74" />
                  </svg>
                  <div className="speed-read">
                    <b>100%</b>
                    <small>Native SwiftUI</small>
                  </div>
                </div>
              )}

              <div className="tpane-caption">
                <p className="tpane-title">{pane.title}</p>
                <p>{pane.caption}</p>
              </div>
            </div>
          ))}
        </div>

        <div className="pad">
          <p className="eyebrow">Why you can trust it</p>
          <h2>
            Your scripts are yours.
            <br />
            Full stop.
          </h2>
          <p className="lede">
            Your scripts and settings stay on your own hardware. There is no
            account to create and no Dante server in the middle.
          </p>

          <ul
            className="tlist"
            role="tablist"
            aria-orientation="vertical"
            aria-label="Privacy and security guarantees"
          >
            {TRUST_ITEMS.map((item, idx) => (
              <li key={item.key} role="presentation">
                <button
                  ref={(el) => {
                    tabRefs.current[item.key] = el
                  }}
                  id={`trust-tab-${item.key}`}
                  type="button"
                  role="tab"
                  aria-selected={item.key === active}
                  aria-controls={`trust-panel-${item.key}`}
                  tabIndex={item.key === active ? 0 : -1}
                  className={item.key === active ? 'on' : ''}
                  onClick={() => setActive(item.key)}
                  onKeyDown={(e) => handleTabKeyDown(e, idx)}
                >
                  <TrustIcon icon={item.icon} />
                  <span>{item.label}</span>
                </button>
              </li>
            ))}
          </ul>

          <div className="cta">
            <Link className="btn btn-raised" to="/privacy">
              Read the privacy policy
            </Link>
          </div>
        </div>
      </div>
    </BandFrame>
  )
}
