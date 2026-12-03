import { useEffect, useRef } from 'react'
import { Link } from '@tanstack/react-router'
import { FOOTER_COLUMNS } from '../../data/navigation'
import { SITE } from '../../data/site'
import { ChevronDownIcon, DanteMark } from '../icons/Icons'
import { BandFrame } from './BandFrame'
import { useDownloadModal } from './DownloadContext'

export function SiteFooter() {
  const { release, openDownload } = useDownloadModal()
  const popoverRef = useRef<HTMLDetailsElement>(null)

  const closePopover = () => {
    if (popoverRef.current) {
      popoverRef.current.open = false
    }
  }

  useEffect(() => {
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === 'Escape' && popoverRef.current?.open) {
        popoverRef.current.open = false
        popoverRef.current.querySelector('summary')?.focus()
      }
    }
    const onPointerDown = (e: PointerEvent) => {
      if (
        popoverRef.current?.open &&
        e.target instanceof Node &&
        !popoverRef.current.contains(e.target)
      ) {
        popoverRef.current.open = false
      }
    }
    window.addEventListener('keydown', onKeyDown)
    document.addEventListener('pointerdown', onPointerDown)
    return () => {
      window.removeEventListener('keydown', onKeyDown)
      document.removeEventListener('pointerdown', onPointerDown)
    }
  }, [])

  return (
    <BandFrame as="footer" className="foot">
      <div className="pad foot-in">
        <div className="foot-brand">
          <Link className="brand" to="/">
            <span className="brand-mark" aria-hidden="true">
              <DanteMark />
            </span>
            <span>{SITE.name}</span>
          </Link>
          <p>© 2026 {SITE.company}</p>
        </div>

        <nav className="foot-links" aria-label="Dante for Creators pages">
          {FOOTER_COLUMNS.map((col) => (
            <div key={col.heading}>
              <p className="foot-heading">{col.heading}</p>
              <ul>
                {col.links.map((item) => (
                  <li key={item.label}>
                    {item.external ? (
                      <a href={item.to} target="_blank" rel="noreferrer">
                        {item.label}
                      </a>
                    ) : (
                      <Link to={item.to} hash={item.hash}>
                        {item.label}
                      </Link>
                    )}
                  </li>
                ))}
              </ul>
            </div>
          ))}
        </nav>
      </div>

      <div className="foot-base">
        <a href={`mailto:${SITE.supportEmail}`}>{SITE.supportEmail}</a>
        <span className="foot-legal">
          <Link to="/privacy">Privacy Policy</Link>
          <Link to="/support">Support</Link>
          <Link to="/changelog" className="foot-version">
            <span className="tag-version">v{release.version}</span>
          </Link>
          <details ref={popoverRef} className="langs">
            <summary>
              <span>Platforms</span>
              <ChevronDownIcon />
            </summary>
            <ul className="menu">
              <li>
                <button
                  type="button"
                  className="menu-item"
                  aria-current="true"
                  onClick={() => {
                    closePopover()
                    openDownload()
                  }}
                >
                  macOS 15+ (Universal)
                </button>
              </li>
              <li>
                <Link to="/ios" className="menu-item" onClick={closePopover}>
                  iPhone &amp; iPad (coming soon)
                </Link>
              </li>
              <li>
                <Link to="/docs" className="menu-item" onClick={closePopover}>
                  Creator Guide
                </Link>
              </li>
              <li>
                <a
                  className="menu-item"
                  href={SITE.releasesUrl}
                  target="_blank"
                  rel="noreferrer"
                  onClick={closePopover}
                >
                  All GitHub Releases
                </a>
              </li>
            </ul>
          </details>
        </span>
      </div>
    </BandFrame>
  )
}
