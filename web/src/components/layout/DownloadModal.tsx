import { useEffect, useRef, useState } from 'react'
import { Link } from '@tanstack/react-router'
import { SITE } from '../../data/site'
import { DownloadIcon, ExternalLinkIcon } from '../icons/Icons'
import { useDownloadModal } from './DownloadContext'

const FOCUSABLE_SELECTOR =
  'a[href], button:not([disabled]), input:not([disabled]), [tabindex]:not([tabindex="-1"])'

export function isIosDevice(
  userAgent = typeof navigator !== 'undefined' ? navigator.userAgent : '',
  platform = typeof navigator !== 'undefined' ? navigator.platform : '',
  maxTouchPoints = typeof navigator !== 'undefined' ? navigator.maxTouchPoints : 0,
): boolean {
  if (/iPhone|iPad|iPod/i.test(userAgent)) return true
  return platform === 'MacIntel' && maxTouchPoints > 1
}

export function DownloadModal() {
  const { isOpen, closeDownload, release, returnFocusRef } = useDownloadModal()
  const [onIos, setOnIos] = useState(false)
  const cardRef = useRef<HTMLDivElement>(null)
  const closeBtnRef = useRef<HTMLButtonElement>(null)
  const fallbackFocusRef = useRef<HTMLElement | null>(null)

  useEffect(() => {
    setOnIos(isIosDevice())
  }, [])

  useEffect(() => {
    if (!isOpen) return

    if (!returnFocusRef?.current) {
      fallbackFocusRef.current =
        document.activeElement instanceof HTMLElement ? document.activeElement : null
    }
    document.body.classList.add('dl-open')
    closeBtnRef.current?.focus()

    const onKey = (e: KeyboardEvent) => {
      if (e.key === 'Escape') {
        e.preventDefault()
        closeDownload()
        return
      }
      if (e.key !== 'Tab' || !cardRef.current) return

      const focusables = Array.from(
        cardRef.current.querySelectorAll<HTMLElement>(FOCUSABLE_SELECTOR),
      )
      if (focusables.length === 0) return

      const first = focusables[0]!
      const last = focusables[focusables.length - 1]!
      if (e.shiftKey && document.activeElement === first) {
        e.preventDefault()
        last.focus()
      } else if (!e.shiftKey && document.activeElement === last) {
        e.preventDefault()
        first.focus()
      }
    }

    window.addEventListener('keydown', onKey)
    return () => {
      document.body.classList.remove('dl-open')
      window.removeEventListener('keydown', onKey)
      const target = returnFocusRef?.current ?? fallbackFocusRef.current
      if (returnFocusRef) returnFocusRef.current = null
      fallbackFocusRef.current = null
      target?.focus()
    }
  }, [isOpen, closeDownload, returnFocusRef])

  return (
    <div
      className="dl"
      role="dialog"
      aria-modal="true"
      aria-labelledby="dl-title"
      hidden={!isOpen}
    >
      <div className="dl-back" onClick={closeDownload} />
      <div ref={cardRef} className="dl-card">
        <button
          ref={closeBtnRef}
          type="button"
          className="dl-x"
          aria-label="Close download dialog"
          onClick={closeDownload}
        >
          ×
        </button>

        <img
          className="dl-tile-icon"
          src="/images/dante-icon-108.webp"
          alt="Dante for Creators icon"
          width={54}
          height={54}
        />

        <h2 id="dl-title">Download Dante for Mac</h2>
        <p className="dl-lede">
          Signed with a Developer ID and notarized by Apple. Free — no
          account, watermark, or subscription required.
        </p>

        {onIos && (
          <p className="dl-ios-note" role="note">
            <strong>Viewing on iPhone or iPad?</strong> Dante for Mac is free on
            macOS; the iPhone &amp; iPad app is coming soon to the App Store.
          </p>
        )}

        <div className="dl-actions">
          <a className="btn dark wide" href={release.dmgUrl}>
            <DownloadIcon />
            <span>Download v{release.version} for Mac (.dmg)</span>
          </a>
          <a
            className="btn light wide"
            href={release.releaseUrl}
            target="_blank"
            rel="noreferrer"
          >
            <ExternalLinkIcon />
            <span>View release notes &amp; checksums on GitHub</span>
          </a>
        </div>

        <div className="dl-meta">
          <span>macOS 15 Sequoia or later</span>
          <span>·</span>
          <span>{release.sizeLabel}</span>
          <span>·</span>
          <span>Apple Notarized</span>
        </div>

        <p className="dl-alt">
          Dante for iPhone &amp; iPad is{' '}
          <Link to="/ios" onClick={closeDownload}>
            coming soon to the App Store
          </Link>
          . New to Dante? Read the{' '}
          <Link to="/docs" onClick={closeDownload}>
            Creator Guide
          </Link>
          .
        </p>
        <p className="dl-alt">
          Need help?{' '}
          <a href={`mailto:${SITE.supportEmail}`}>{SITE.supportEmail}</a>
        </p>
      </div>
    </div>
  )
}
