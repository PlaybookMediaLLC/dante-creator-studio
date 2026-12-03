import { useEffect, useState } from 'react'
import { Link } from '@tanstack/react-router'
import { HEADER_LINKS } from '../../data/navigation'
import { SITE } from '../../data/site'
import { DanteMark } from '../icons/Icons'
import { useDownloadModal } from './DownloadContext'
import { ThemeToggle } from './ThemeToggle'

export function SiteHeader() {
  const [scrolled, setScrolled] = useState(false)
  const [menuOpen, setMenuOpen] = useState(false)
  const { openDownload } = useDownloadModal()

  useEffect(() => {
    const onScroll = () => setScrolled(window.scrollY > 4)
    onScroll()
    window.addEventListener('scroll', onScroll, { passive: true })
    return () => window.removeEventListener('scroll', onScroll)
  }, [])

  useEffect(() => {
    if (!menuOpen) return
    const onKey = (e: KeyboardEvent) => {
      if (e.key === 'Escape') setMenuOpen(false)
    }
    window.addEventListener('keydown', onKey)
    return () => window.removeEventListener('keydown', onKey)
  }, [menuOpen])

  return (
    <header
      id="nav"
      className={`top${scrolled ? ' scrolled' : ''}${menuOpen ? ' open' : ''}`}
    >
      <div className="wrap top-in">
        <Link className="brand" to="/" onClick={() => setMenuOpen(false)}>
          <span className="brand-mark" aria-hidden="true">
            <DanteMark />
          </span>
          <span>{SITE.shortName}</span>
        </Link>

        <nav className="links" aria-label="Sections" id="sections">
          {HEADER_LINKS.map((item) => (
            <Link
              key={item.label}
              to={item.to}
              hash={item.hash}
              onClick={() => setMenuOpen(false)}
            >
              {item.label}
            </Link>
          ))}
          <ThemeToggle className="mobile-only" />
        </nav>

        <div className="top-cta">
          <ThemeToggle className="desktop-only" />
          <Link className="btn btn-raised" to="/docs" onClick={() => setMenuOpen(false)}>
            Docs
          </Link>
          <button
            type="button"
            className="btn btn-ink"
            onClick={() => {
              setMenuOpen(false)
              openDownload()
            }}
          >
            Download
          </button>
          <button
            type="button"
            className="menu-btn"
            aria-label={menuOpen ? 'Close navigation menu' : 'Open navigation menu'}
            aria-expanded={menuOpen}
            aria-controls="sections"
            onClick={() => setMenuOpen((prev) => !prev)}
          >
            <span />
            <span />
          </button>
        </div>
      </div>
    </header>
  )
}
