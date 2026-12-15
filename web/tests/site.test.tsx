import { cleanup, fireEvent, render, screen } from '@testing-library/react'
import { afterEach, describe, expect, it, vi } from 'vitest'
import { EveryCreatorSection } from '../src/components/features/EveryCreatorSection'
import { MacStudioShowcase } from '../src/components/hero/MacStudioShowcase'
import { SiteFooter } from '../src/components/layout/SiteFooter'
import { THEME_STORAGE_KEY, ThemeToggle } from '../src/components/layout/ThemeToggle'
import { buildBreadcrumbSchema, safeJsonLd } from '../src/data/seo'
import { DownloadContext } from '../src/components/layout/DownloadContext'
import { DownloadModal, isIosDevice } from '../src/components/layout/DownloadModal'
import { TrustSection } from '../src/components/sections/TrustSection'
import {
  CHANGELOG_RELEASES,
  cleanEntry,
  isPublicEntry,
  parseChangelog,
  releaseAnchor,
} from '../src/data/changelog'
import {
  ALL_FEATURE_CATEGORIES,
  CREATOR_PRESETS,
  FAQ_ITEMS,
  TOTAL_FEATURE_COUNT,
} from '../src/data/features'
import { FOOTER_COLUMNS, HEADER_LINKS } from '../src/data/navigation'
import {
  ECOSYSTEM_BADGES,
  EDITORIAL_PILLARS,
  FALLBACK_RELEASE,
  PLATFORMS,
  ROADMAP_ITEMS,
  SITE,
} from '../src/data/site'
import {
  _resetReleaseCacheForTests,
  fetchLatestRelease,
  formatMegabytes,
  mapGitHubRelease,
  sanitizeGitHubUrl,
} from '../src/server/releases'

vi.mock('@tanstack/react-router', () => ({
  Link: ({
    to,
    hash,
    children,
    ...rest
  }: {
    to: string
    hash?: string
    children: React.ReactNode
    [key: string]: unknown
  }) => (
    <a href={hash ? `${to}#${hash}` : to} {...rest}>
      {children}
    </a>
  ),
}))

class ResizeObserverStub {
  observe() {}
  disconnect() {}
  unobserve() {}
}

globalThis.ResizeObserver = ResizeObserverStub as unknown as typeof ResizeObserver

afterEach(() => {
  cleanup()
  _resetReleaseCacheForTests()
  delete document.documentElement.dataset.theme
  window.localStorage.clear()
})

describe('Site configuration, navigation & release metadata', () => {
  it('targets creators.usedante.app with Mac available and iPhone & iPad coming soon', () => {
    expect(SITE.origin).toBe('https://creators.usedante.app')
    expect(SITE.supportEmail).toBe('support@playbookinteractivemedia.com')
    expect(SITE.githubUrl).toBe('https://github.com/PlaybookMediaLLC/dante-creator-studio')
    expect(SITE.releasesUrl.startsWith(SITE.githubUrl)).toBe(true)
    expect(PLATFORMS.map((p) => [p.id, p.status])).toEqual([
      ['mac', 'available'],
      ['ios', 'coming-soon'],
    ])
    expect(PLATFORMS[0]!.price).toBe('$0')
  })

  it('keeps internal navigation paths free of raw hash fragments', () => {
    const allInternal = [
      ...HEADER_LINKS,
      ...FOOTER_COLUMNS.flatMap((c) => c.links),
    ].filter((item) => !item.external)

    for (const item of allInternal) {
      expect(item.to.includes('#')).toBe(false)
    }
  })

  it('maps GitHub release payloads, sanitizes untrusted URLs, and falls back safely', () => {
    const mapped = mapGitHubRelease({
      tag_name: 'v1.6.1',
      html_url: 'https://github.com/PlaybookMediaLLC/textream/releases/tag/v1.6.1',
      assets: [
        {
          name: 'Dante-for-Creators-macOS-universal.dmg',
          browser_download_url:
            'https://github.com/PlaybookMediaLLC/textream/releases/download/v1.6.1/Dante-for-Creators-macOS-universal.dmg',
          size: 18 * 1024 * 1024,
        },
      ],
    })
    expect(mapped.version).toBe('1.6.1')
    expect(mapped.sizeLabel).toBe('18.0 MB · Universal macOS')

    const mappedArm64 = mapGitHubRelease({
      tag_name: 'v1.26.0',
      html_url: 'https://github.com/PlaybookMediaLLC/dante-creator-studio/releases/tag/v1.26.0',
      assets: [
        {
          name: 'Dante-for-Creators-macOS-arm64.dmg',
          browser_download_url:
            'https://github.com/PlaybookMediaLLC/dante-creator-studio/releases/download/v1.26.0/Dante-for-Creators-macOS-arm64.dmg',
          size: 16 * 1024 * 1024,
        },
      ],
    })
    expect(mappedArm64.sizeLabel).toBe('16.0 MB · Apple Silicon macOS')

    // Reject javascript: or untrusted host URLs
    expect(
      sanitizeGitHubUrl('javascript:alert(1)', FALLBACK_RELEASE.dmgUrl),
    ).toBe(FALLBACK_RELEASE.dmgUrl)
    expect(
      sanitizeGitHubUrl('https://evil.example.com/app.dmg', FALLBACK_RELEASE.dmgUrl),
    ).toBe(FALLBACK_RELEASE.dmgUrl)

    expect(formatMegabytes(0)).toBe(FALLBACK_RELEASE.sizeLabel)
    expect(mapGitHubRelease({ tag_name: '<script>alert(1)</script>' }).version).toBe(
      FALLBACK_RELEASE.version,
    )
  })

  it('caches GitHub API responses, backs off on 403/429 errors, and coalesces concurrent calls', async () => {
    const okFetch = vi.fn(async () =>
      new Response(
        JSON.stringify({
          tag_name: 'v1.6.2',
          html_url: 'https://github.com/PlaybookMediaLLC/textream/releases/tag/v1.6.2',
          assets: [
            {
              name: 'Dante.dmg',
              browser_download_url:
                'https://github.com/PlaybookMediaLLC/textream/releases/download/v1.6.2/Dante.dmg',
              size: 20 * 1024 * 1024,
            },
          ],
        }),
        { status: 200 },
      ),
    )

    // Coalesce 2 concurrent calls into 1 outbound request
    const [first, second] = await Promise.all([
      fetchLatestRelease(okFetch as unknown as typeof fetch),
      fetchLatestRelease(okFetch as unknown as typeof fetch),
    ])
    expect(first.version).toBe('1.6.2')
    expect(second.version).toBe('1.6.2')
    expect(okFetch).toHaveBeenCalledTimes(1)

    // Cache hit avoids extra outbound call
    const third = await fetchLatestRelease(okFetch as unknown as typeof fetch)
    expect(third.version).toBe('1.6.2')
    expect(okFetch).toHaveBeenCalledTimes(1)

    // Failure backs off and caches fallback cleanly
    _resetReleaseCacheForTests()
    const rateLimitedFetch = vi.fn(async () => new Response('rate limited', { status: 403 }))
    const fb1 = await fetchLatestRelease(rateLimitedFetch as unknown as typeof fetch)
    const fb2 = await fetchLatestRelease(rateLimitedFetch as unknown as typeof fetch)
    expect(fb1.version).toBe(FALLBACK_RELEASE.version)
    expect(fb2.version).toBe(FALLBACK_RELEASE.version)
    expect(rateLimitedFetch).toHaveBeenCalledTimes(1)
  })

  it('derives the feature count from the categories and ships FAQs', () => {
    const totalFeatures = ALL_FEATURE_CATEGORIES.reduce(
      (sum, group) => sum + group.items.length,
      0,
    )
    expect(TOTAL_FEATURE_COUNT).toBe(totalFeatures)
    expect(CREATOR_PRESETS).toHaveLength(4)
    expect(FAQ_ITEMS.length).toBeGreaterThanOrEqual(8)
  })

  it('keeps Creator Preset target pace in lock-step with CreatorPreset.swift', async () => {
    const { existsSync, readFileSync } = await import('node:fs')
    const { dirname, join } = await import('node:path')
    // Walk up from this file so the test works from any cwd and inside nested StrykerJS sandboxes.
    let dir = __dirname
    let swiftPath = join(__dirname, '..', '..', 'Textream', 'Shared', 'CreatorPreset.swift')
    for (let i = 0; i < 8; i += 1) {
      const candidate = join(dir, 'Textream', 'Shared', 'CreatorPreset.swift')
      if (existsSync(candidate)) {
        swiftPath = candidate
        break
      }
      const parent = dirname(dir)
      if (parent === dir) break
      dir = parent
    }
    const swift = readFileSync(swiftPath, 'utf8')
    const swiftWpm = [...swift.matchAll(/targetWPM:\s*(\d+)/g)].map((m) => Number(m[1]))
    expect(swiftWpm).toHaveLength(4)
    expect(CREATOR_PRESETS.map((p) => p.targetWpm)).toEqual(swiftWpm)
  })

  it('never advertises roadmap or retired claims as shipping features', () => {
    const shipping = JSON.stringify({
      CHANGELOG_RELEASES,
      ALL_FEATURE_CATEGORIES,
      CREATOR_PRESETS,
      FAQ_ITEMS,
      EDITORIAL_PILLARS,
      ECOSYSTEM_BADGES,
      PLATFORMS,
      SITE,
    })
    for (const claim of [
      /handoff pack/i,
      /stream deck/i,
      /icloud/i,
      /app sandbox/i,
      /\/compare\//i,
    ]) {
      expect(shipping).not.toMatch(claim)
    }
    expect(ROADMAP_ITEMS.map((item) => item.title).join(' ')).toMatch(/Stream Deck/)
  })

  it('parses CHANGELOG.md into link-free, Mac-only releases', () => {
    expect(CHANGELOG_RELEASES.length).toBeGreaterThan(10)
    expect(CHANGELOG_RELEASES[0]!.version).toMatch(/^\d+\.\d+\.\d+$/)
    expect(releaseAnchor('1.9.4')).toBe('v1-9-4')
    expect(isPublicEntry('**web:** restore appcast proxy')).toBe(false)
    expect(isPublicEntry('**sync:** add iCloud CloudKit script synchronization')).toBe(false)
    expect(isPublicEntry('prepare Dante for Universal App Store release')).toBe(false)
    expect(isPublicEntry('**retake:** add smart retake recovery')).toBe(true)
    expect(isPublicEntry('**macos:** modernize Settings')).toBe(true)
    expect(CHANGELOG_RELEASES.some((r) => r.version === '1.0.0')).toBe(true)
    for (const release of CHANGELOG_RELEASES) {
      expect(release.isoDate).toMatch(/^\d{4}-\d{2}-\d{2}$/)
      for (const entry of release.sections.flatMap((s) => s.entries)) {
        expect(entry).not.toMatch(/\]\(|https?:\/\//)
      }
    }

    expect(
      cleanEntry(
        '**web:** restore appcast ([#91](https://example.com/91)) ([cd61c0f](https://example.com/c))',
      ),
    ).toBe('web: restore appcast')
    expect(cleanEntry('**ui:** new workspace, closes #3B5FEF #456AF6')).toBe('ui: new workspace')

    const parsed = parseChangelog(
      '# [2.0.0](https://x/compare) (2027-01-02)\n\n### Features\n\n* new thing\n* **ci:** internal\n\n## 1.0.1 (2026-01-01)\n\n### Bug Fixes\n\n* **web:** site only\n',
    )
    expect(parsed).toEqual([
      { version: '2.0.0', isoDate: '2027-01-02', sections: [{ heading: 'Features', entries: ['new thing'] }] },
      { version: '1.0.1', isoDate: '2026-01-01', sections: [] },
    ])
  })

  it('self-hosts Inter Variable (opsz+wght) and Geist Mono Variable with zero external font CDNs or stale serif tokens', async () => {
    const { readFileSync, readdirSync } = await import('node:fs')
    const { join } = await import('node:path')
    const stylesDir = join(process.cwd(), 'src', 'styles')
    const cssFiles = readdirSync(stylesDir).filter((f) => f.endsWith('.css'))
    const combinedCss = cssFiles.map((f) => readFileSync(join(stylesDir, f), 'utf8')).join('\n')

    expect(combinedCss).toContain('@fontsource-variable/inter/standard.css')
    expect(combinedCss).toContain('@fontsource-variable/geist-mono')
    expect(combinedCss).not.toContain('fonts.googleapis.com')
    expect(combinedCss).not.toContain('fonts.gstatic.com')
    expect(combinedCss).not.toContain('--serif')
    expect(combinedCss.toLowerCase()).not.toContain('garamond')
    expect(combinedCss).not.toContain('PP Neue Montreal')

    const indexCss = readFileSync(join(stylesDir, 'index.css'), 'utf8')
    expect(indexCss.indexOf('./polish.css')).toBeGreaterThan(-1)
    expect(indexCss.indexOf('./polish.css')).toBeLessThan(indexCss.indexOf('./tokens.css'))

    // CSS Color 5 light-dark() only accepts <color>, never <gradient>/<image>.
    expect(combinedCss).not.toMatch(/light-dark\(\s*(linear|radial|conic)-gradient\(/i)
  })
})

describe('Interactive UI & accessibility behaviors', () => {
  it('switches TrustSection panes via click and ArrowDown while keeping all aria-controls targets in DOM', () => {
    render(<TrustSection />)
    const tabs = screen.getAllByRole('tab')
    for (const tab of tabs) {
      const targetId = tab.getAttribute('aria-controls')
      expect(targetId).toBeTruthy()
      expect(document.getElementById(targetId!)).toBeTruthy()
    }

    const firstTab = screen.getByRole('tab', { name: /Signed & notarized by Apple/i })
    expect(document.getElementById('trust-panel-notarized')?.hidden).toBe(false)
    expect(document.getElementById('trust-panel-offline')?.hidden).toBe(true)

    fireEvent.keyDown(firstTab, { key: 'ArrowDown' })
    expect(document.getElementById('trust-panel-offline')?.hidden).toBe(false)
    expect(document.getElementById('trust-panel-notarized')?.hidden).toBe(true)

    fireEvent.click(screen.getByRole('tab', { name: /Hidden from screen shares/i }))
    expect(document.getElementById('trust-panel-screenshare')?.hidden).toBe(false)
  })

  it('switches Creator Presets via keyboard, keeps all aria-controls targets in DOM, and toggles feature drawer', () => {
    render(<EveryCreatorSection />)
    const tabs = screen.getAllByRole('tab')
    for (const tab of tabs) {
      const targetId = tab.getAttribute('aria-controls')
      expect(targetId).toBeTruthy()
      expect(document.getElementById(targetId!)).toBeTruthy()
    }

    const ytTab = screen.getByRole('tab', { name: 'YouTube' })
    expect(document.getElementById('preset-panel-youtube')?.hidden).toBe(false)
    expect(document.getElementById('preset-panel-shorts')?.hidden).toBe(true)

    fireEvent.keyDown(ytTab, { key: 'ArrowRight' })
    expect(document.getElementById('preset-panel-shorts')?.hidden).toBe(false)

    const toggle = screen.getByRole('button', {
      name: `See all ${TOTAL_FEATURE_COUNT} studio features`,
    })
    const drawer = document.getElementById('all-features-list')
    expect(drawer?.hidden).toBe(true)
    fireEvent.click(toggle)
    expect(drawer?.hidden).toBe(false)
  })

  it('renders real macOS screenshots with responsive WebP srcSet, keyboard tabs, and dark/light preview in MacStudioShowcase', () => {
    render(<MacStudioShowcase />)
    for (const tab of screen.getAllByRole('tab')) {
      const targetId = tab.getAttribute('aria-controls')
      expect(targetId).toBeTruthy()
      expect(document.getElementById(targetId!)).toBeTruthy()
    }

    const notchPanel = document.getElementById('showcase-panel-notch')
    const editorPanel = document.getElementById('showcase-panel-editor')
    const summaryPanel = document.getElementById('showcase-panel-summary')
    expect(notchPanel?.hidden).toBe(false)
    expect(editorPanel?.hidden).toBe(true)
    expect(summaryPanel?.hidden).toBe(true)

    const heroImg = notchPanel?.querySelector('img')
    expect(heroImg?.getAttribute('src')).toBe('/images/screenshots/mac-notch-light@2x.webp')
    expect(heroImg?.getAttribute('srcset')).toContain('mac-notch-light.webp 720w')
    expect(heroImg?.getAttribute('srcset')).toContain('mac-notch-light@2x.webp 1180w')

    // Keyboard navigation: ArrowRight -> Script Editor, End -> Take Summary
    const notchTab = screen.getByRole('tab', { name: 'Notch Prompter' })
    fireEvent.keyDown(notchTab, { key: 'ArrowRight' })
    expect(editorPanel?.hidden).toBe(false)
    expect(notchPanel?.hidden).toBe(true)

    fireEvent.keyDown(screen.getByRole('tab', { name: 'Script Editor' }), { key: 'End' })
    expect(summaryPanel?.hidden).toBe(false)

    const modeBtn = screen.getByRole('button', { name: /Switch screenshot preview to Dark Mode/i })
    fireEvent.click(modeBtn)
    expect(screen.getByRole('button', { name: /Switch screenshot preview to Light Mode/i })).toBeTruthy()
    expect(summaryPanel?.querySelector('img')?.getAttribute('src')).toBe(
      '/images/screenshots/mac-take-summary-dark.webp',
    )
  })

  it('closes the SiteFooter Platforms popover on Escape and outside click, and builds BreadcrumbList schema', () => {
    const { container } = render(<SiteFooter />)
    const details = container.querySelector('details.langs') as HTMLDetailsElement
    expect(details).toBeTruthy()

    details.open = true
    fireEvent.keyDown(window, { key: 'Escape' })
    expect(details.open).toBe(false)

    details.open = true
    fireEvent.pointerDown(document.body)
    expect(details.open).toBe(false)

    const schema = buildBreadcrumbSchema([
      { name: 'Home', path: '/' },
      { name: 'Creator Guide', path: '/docs' },
    ])
    expect(schema['@type']).toBe('BreadcrumbList')
    expect(schema.itemListElement).toHaveLength(2)
    expect(schema.itemListElement[1]!.item).toBe('https://creators.usedante.app/docs')
    expect(safeJsonLd({ html: '</script>&' })).not.toContain('</script>')
  })

  it('traps focus, restores focus on close, and closes on Escape in DownloadModal', () => {
    const closeDownload = vi.fn()
    const trigger = document.createElement('button')
    document.body.appendChild(trigger)
    trigger.focus()

    const { rerender } = render(
      <DownloadContext.Provider
        value={{
          release: FALLBACK_RELEASE,
          isOpen: true,
          openDownload: vi.fn(),
          closeDownload,
        }}
      >
        <DownloadModal />
      </DownloadContext.Provider>,
    )

    expect(screen.getByRole('heading', { level: 2, name: 'Download Dante for Mac' })).toBeTruthy()
    expect(screen.getByText('macOS 15 Sequoia or later')).toBeTruthy()
    expect(screen.queryByText(/Viewing on iPhone or iPad\?/i)).toBeNull()

    // Direct .dmg download must not open a blank tab; GitHub release notes link still opens in a new tab.
    const dmgLink = screen.getByRole('link', { name: /Download v[\d.]+ for Mac \(\.dmg\)/i })
    expect(dmgLink.getAttribute('target')).toBeNull()
    const notesLink = screen.getByRole('link', { name: /View release notes/i })
    expect(notesLink.getAttribute('target')).toBe('_blank')

    // Shift+Tab from the first focusable element (Close button) wraps to the last focusable link.
    const closeBtn = screen.getByRole('button', { name: 'Close download dialog' })
    const supportLink = screen.getByRole('link', { name: SITE.supportEmail })
    expect(document.activeElement).toBe(closeBtn)
    fireEvent.keyDown(window, { key: 'Tab', shiftKey: true })
    expect(document.activeElement).toBe(supportLink)

    // Tab from the last focusable link wraps back to the Close button.
    fireEvent.keyDown(window, { key: 'Tab' })
    expect(document.activeElement).toBe(closeBtn)

    fireEvent.keyDown(window, { key: 'Escape' })
    expect(closeDownload).toHaveBeenCalledTimes(1)

    rerender(
      <DownloadContext.Provider
        value={{
          release: FALLBACK_RELEASE,
          isOpen: false,
          openDownload: vi.fn(),
          closeDownload,
        }}
      >
        <DownloadModal />
      </DownloadContext.Provider>,
    )
    expect(document.activeElement).toBe(trigger)
    trigger.remove()
  })

  it('restores focus via returnFocusRef even when inert blurs activeElement before modal mount', () => {
    const trigger = document.createElement('button')
    document.body.appendChild(trigger)
    trigger.focus()

    // Simulate RootDocument capturing activeElement synchronously inside openDownload,
    // followed by inert blurring activeElement back to document.body before modal useEffect runs.
    const returnFocusRef = { current: document.activeElement as HTMLElement | null }
    trigger.blur()
    expect(document.activeElement).toBe(document.body)

    const { rerender } = render(
      <DownloadContext.Provider
        value={{
          release: FALLBACK_RELEASE,
          isOpen: true,
          openDownload: vi.fn(),
          closeDownload: vi.fn(),
          returnFocusRef,
        }}
      >
        <DownloadModal />
      </DownloadContext.Provider>,
    )

    rerender(
      <DownloadContext.Provider
        value={{
          release: FALLBACK_RELEASE,
          isOpen: false,
          openDownload: vi.fn(),
          closeDownload: vi.fn(),
          returnFocusRef,
        }}
      >
        <DownloadModal />
      </DownloadContext.Provider>,
    )

    expect(document.activeElement).toBe(trigger)
    trigger.remove()
  })

  it('detects iPhone/iPad visitors and shows macOS-only guidance in DownloadModal', () => {
    expect(isIosDevice('Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X)', 'iPhone', 5)).toBe(true)
    expect(isIosDevice('Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)', 'MacIntel', 5)).toBe(true)
    expect(isIosDevice('Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)', 'MacIntel', 0)).toBe(false)

    const uaSpy = vi.spyOn(window.navigator, 'userAgent', 'get').mockReturnValue(
      'Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X)',
    )
    try {
      render(
        <DownloadContext.Provider
          value={{
            release: FALLBACK_RELEASE,
            isOpen: true,
            openDownload: vi.fn(),
            closeDownload: vi.fn(),
          }}
        >
          <DownloadModal />
        </DownloadContext.Provider>,
      )
      expect(screen.getByText(/Viewing on iPhone or iPad\?/i)).toBeTruthy()
      expect(screen.getByText(/Dante for Mac is free on macOS/i)).toBeTruthy()
    } finally {
      uaSpy.mockRestore()
    }
  })

  it('switches System, Light, and Dark themes via radiogroup click/keyboard and persists to localStorage', () => {
    render(<ThemeToggle />)
    const systemRadio = screen.getByRole('radio', { name: 'System' })
    const lightRadio = screen.getByRole('radio', { name: 'Light' })
    const darkRadio = screen.getByRole('radio', { name: 'Dark' })

    expect(systemRadio.getAttribute('aria-checked')).toBe('true')
    expect(document.documentElement.dataset.theme).toBeUndefined()

    fireEvent.click(darkRadio)
    expect(darkRadio.getAttribute('aria-checked')).toBe('true')
    expect(document.documentElement.dataset.theme).toBe('dark')
    expect(window.localStorage.getItem(THEME_STORAGE_KEY)).toBe('dark')

    fireEvent.keyDown(darkRadio, { key: 'ArrowLeft' })
    expect(lightRadio.getAttribute('aria-checked')).toBe('true')
    expect(document.documentElement.dataset.theme).toBe('light')
    expect(window.localStorage.getItem(THEME_STORAGE_KEY)).toBe('light')

    fireEvent.keyDown(lightRadio, { key: 'End' })
    expect(darkRadio.getAttribute('tabindex')).toBe('0')
    expect(lightRadio.getAttribute('tabindex')).toBe('-1')

    fireEvent.keyDown(darkRadio, { key: 'Home' })
    expect(document.documentElement.dataset.theme).toBeUndefined()
    expect(window.localStorage.getItem(THEME_STORAGE_KEY)).toBe('system')
  })

  it('syncs multiple ThemeToggle instances and keeps working when localStorage throws', () => {
    window.localStorage.setItem(THEME_STORAGE_KEY, 'dark')
    const { unmount } = render(
      <>
        <ThemeToggle className="desktop-only" />
        <ThemeToggle className="mobile-only" />
      </>,
    )
    const darkRadios = screen.getAllByRole('radio', { name: 'Dark' })
    expect(darkRadios).toHaveLength(2)
    expect(darkRadios[0]!.getAttribute('aria-checked')).toBe('true')
    expect(darkRadios[1]!.getAttribute('aria-checked')).toBe('true')
    expect(document.documentElement.dataset.theme).toBe('dark')

    // Simulate restricted storage (private browsing): clicking Light must still work in memory
    const getSpy = vi.spyOn(Storage.prototype, 'getItem').mockImplementation(() => {
      throw new Error('SecurityError')
    })
    const setSpy = vi.spyOn(Storage.prototype, 'setItem').mockImplementation(() => {
      throw new Error('QuotaExceededError')
    })
    try {
      const lightRadios = screen.getAllByRole('radio', { name: 'Light' })
      fireEvent.click(lightRadios[0]!)
      expect(lightRadios[0]!.getAttribute('aria-checked')).toBe('true')
      expect(lightRadios[1]!.getAttribute('aria-checked')).toBe('true')
      expect(document.documentElement.dataset.theme).toBe('light')
    } finally {
      getSpy.mockRestore()
      setSpy.mockRestore()
      unmount()
    }
  })

  it('keeps DanteAppLinks.swift pointed at live creators.usedante.app routes', async () => {
    const { existsSync, readFileSync } = await import('node:fs')
    const { dirname, join } = await import('node:path')
    let dir = __dirname
    let swiftPath = join(__dirname, '..', '..', 'Textream', 'Shared', 'DanteAppLinks.swift')
    for (let i = 0; i < 8; i += 1) {
      const candidate = join(dir, 'Textream', 'Shared', 'DanteAppLinks.swift')
      if (existsSync(candidate)) {
        swiftPath = candidate
        break
      }
      const parent = dirname(dir)
      if (parent === dir) break
      dir = parent
    }
    const swift = readFileSync(swiftPath, 'utf8')
    expect(swift).toContain('https://creators.usedante.app/')
    expect(swift).toContain('https://creators.usedante.app/privacy')
    expect(swift).toContain('https://creators.usedante.app/support')
    expect(swift).not.toContain('playbookmediallc.github.io/textream')
  })
})
