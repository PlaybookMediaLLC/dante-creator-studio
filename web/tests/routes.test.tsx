import { readFileSync, readdirSync, statSync } from 'node:fs'
import { join } from 'node:path'
import { cleanup, render } from '@testing-library/react'
import { afterEach, describe, expect, it, vi } from 'vitest'
import { EveryCreatorSection } from '../src/components/features/EveryCreatorSection'
import { FeaturesBento } from '../src/components/features/FeaturesBento'
import { FreeEditionsSection } from '../src/components/sections/FreeEditionsSection'
import { IosShowcaseSection } from '../src/components/sections/IosShowcaseSection'
import { TrustSection } from '../src/components/sections/TrustSection'
import { FOOTER_COLUMNS, HEADER_LINKS } from '../src/data/navigation'
import { Route as CompareRoute } from '../src/routes/compare/$'
import { Route as DocsRoute } from '../src/routes/docs/index'
import { Route as IosRoute } from '../src/routes/ios'
import { Route as LlmsRoute } from '../src/routes/llms[.]txt'
import { Route as PrivacyRoute } from '../src/routes/privacy'
import { Route as SitemapRoute } from '../src/routes/sitemap[.]xml'
import { Route as SupportRoute } from '../src/routes/support'

const DocsPage = DocsRoute.options.component as React.ComponentType
const IosPage = IosRoute.options.component as React.ComponentType
const PrivacyPage = PrivacyRoute.options.component as React.ComponentType
const SupportPage = SupportRoute.options.component as React.ComponentType

vi.mock('@tanstack/react-router', async (importOriginal) => {
  const actual = await importOriginal<typeof import('@tanstack/react-router')>()
  return {
    ...actual,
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
  }
})

afterEach(() => {
  cleanup()
})

function collectSourceFiles(dir: string): string[] {
  const results: string[] = []
  for (const entry of readdirSync(dir)) {
    const full = join(dir, entry)
    if (statSync(full).isDirectory()) {
      results.push(...collectSourceFiles(full))
    } else if (full.endsWith('.ts') || full.endsWith('.tsx')) {
      results.push(full)
    }
  }
  return results
}

describe('Server route handlers (/compare/*, /sitemap.xml, /llms.txt)', () => {
  it('returns 301 Location / on GET and HEAD for retired /compare/* routes', async () => {
    const handlers = (CompareRoute.options as {
      server: { handlers: { GET: () => Response; HEAD: () => Response } }
    }).server.handlers

    for (const method of ['GET', 'HEAD'] as const) {
      const res = handlers[method]()
      expect(res.status).toBe(301)
      expect(res.headers.get('Location')).toBe('/')
      expect(res.headers.get('Cache-Control')).toContain('max-age=86400')
    }
  })

  it('serves sitemap.xml with canonical URLs and zero /compare/ paths', async () => {
    const handlers = (SitemapRoute.options as unknown as {
      server: { handlers: { GET: () => Promise<Response> | Response } }
    }).server.handlers
    const res = await handlers.GET()
    expect(res.status).toBe(200)
    expect(res.headers.get('Content-Type')).toContain('application/xml')
    const xml = await res.text()
    expect(xml).toContain('https://creators.usedante.app/')
    expect(xml).toContain('https://creators.usedante.app/docs')
    expect(xml).toContain('https://creators.usedante.app/changelog')
    expect(xml).not.toContain('/compare/')
  })

  it('serves llms.txt with accurate availability, roadmap, and zero /compare/ paths', async () => {
    const handlers = (LlmsRoute.options as unknown as {
      server: { handlers: { GET: () => Promise<Response> | Response } }
    }).server.handlers
    const res = await handlers.GET()
    expect(res.status).toBe(200)
    expect(res.headers.get('Content-Type')).toContain('text/plain')
    const text = await res.text()
    expect(text).toContain('creators.usedante.app')
    expect(text).toContain('coming soon')
    expect(text).toContain('Coming later')
    expect(text).not.toContain('/compare/')
  })

  it('sets strict HSTS and CSP headers (without unsafe-eval) on the root HTML document route', async () => {
    const { Route: RootRoute } = await import('../src/routes/__root')
    const headersFn = RootRoute.options.headers as (() => Record<string, string>) | undefined
    expect(typeof headersFn).toBe('function')
    const headers = headersFn!()
    expect(headers['Strict-Transport-Security']).toContain('max-age=63072000')
    expect(headers['X-Frame-Options']).toBe('DENY')
    expect(headers['X-Content-Type-Options']).toBe('nosniff')
    const csp = headers['Content-Security-Policy'] ?? ''
    expect(csp).toContain("default-src 'self'")
    expect(csp).toContain("base-uri 'none'")
    expect(csp).toContain("object-src 'none'")
    expect(csp).toContain("frame-ancestors 'none'")
    expect(csp).not.toContain('unsafe-eval')
    expect(csp).not.toContain('upgrade-insecure-requests')
  })
})

describe('Hash-link integrity & rendered-DOM content guards', () => {
  it('resolves every internal navigation hash link to a real id in web/src', () => {
    const srcDir = join(__dirname, '..', 'src')
    const combinedSrc = collectSourceFiles(srcDir)
      .map((f) => readFileSync(f, 'utf8'))
      .join('\n')

    const navHashes = [
      ...HEADER_LINKS,
      ...FOOTER_COLUMNS.flatMap((c) => c.links),
    ]
      .filter((item) => !item.external && item.hash)
      .map((item) => item.hash!)

    expect(navHashes.length).toBeGreaterThan(0)
    for (const hash of navHashes) {
      const idPattern = new RegExp(`id=["'\`]${hash}["'\`]`)
      expect(combinedSrc, `Missing id="${hash}" for navigation hash link`).toMatch(idPattern)
    }
  })

  it('keeps rendered shipping sections and legal pages free of retired or unshipped claims', () => {
    const { container } = render(
      <>
        <FeaturesBento />
        <EveryCreatorSection />
        <TrustSection />
        <IosShowcaseSection />
        <FreeEditionsSection />
        <PrivacyPage />
        <SupportPage />
        <DocsPage />
        <IosPage />
      </>,
    )

    // Remove the explicit "Coming later" roadmap block before scanning shipping copy.
    container.querySelector('#roadmap')?.remove()
    const renderedText = container.textContent ?? ''

    for (const banned of [
      /handoff pack/i,
      /stream deck/i,
      /\bicloud\b/i,
      /app sandbox/i,
      /on-device recognition is preferred/i,
      /browser remote/i,
      /lan director/i,
      /remote connection/i,
      /director mode/i,
    ]) {
      expect(renderedText).not.toMatch(banned)
    }

    expect(container.querySelector('.table-wrap table')).not.toBeNull()
    expect(renderedText).toContain('Browser Monitor')
    expect(renderedText).toContain('Director Console')
    expect(renderedText).toContain('Settings → Connections → Browser Monitor')
  })

  it('uses consolidated 5-category Settings paths and preserves all Creator Guide anchors', () => {
    const docsSrc = readFileSync(
      join(__dirname, '..', 'src', 'routes', 'docs', 'index.tsx'),
      'utf8',
    )
    const supportSrc = readFileSync(
      join(__dirname, '..', 'src', 'components', 'pages', 'SupportPageContent.tsx'),
      'utf8',
    )
    const privacySrc = readFileSync(
      join(__dirname, '..', 'src', 'components', 'pages', 'PrivacyPageContent.tsx'),
      'utf8',
    )
    const combined = `${docsSrc}\n${supportSrc}\n${privacySrc}`

    for (const anchor of [
      'quick-start',
      'studio-workflow',
      'external-display',
      'smart-follow',
      'local-ai',
      'presets',
      'lan-remote',
      'obs',
      'exports',
      'shortcuts',
    ]) {
      expect(docsSrc).toContain(`id="${anchor}"`)
    }

    for (const legacyPath of [
      'Settings → Guidance',
      'Settings → Remote',
      'Settings → Director',
      'Settings → OBS Studio',
      'Settings → External Display',
      'Settings → Speech Models',
      'Settings → About &amp; Reset',
      'Settings → Speech Synthesis',
    ]) {
      expect(combined).not.toContain(legacyPath)
    }

    expect(docsSrc).toContain('Settings → Prompter → External Display')
    expect(docsSrc).toContain('Settings → Voice → Smart Follow')
    expect(docsSrc).toContain('Settings → Connections → Browser Monitor')
    expect(docsSrc).toContain('Settings → Connections → Director Console')
    expect(docsSrc).toContain('Settings → Connections → OBS Studio')
    expect(docsSrc).toContain('Settings → Shortcuts &amp; Hardware')
  })

  it('documents Import from URL in Creator Guide §6, shortcuts table, and Privacy Policy', () => {
    const docs = render(<DocsPage />)
    const docsText = docs.container.textContent ?? ''
    expect(docsText).toContain('Import from URL')
    expect(docsText).toContain('⇧⌘U')
    expect(docsText).toContain('Clean Full Text')
    expect(docsText).toContain('Talking Points')
    cleanup()

    const privacy = render(<PrivacyPage />)
    const privacyText = privacy.container.textContent ?? ''
    expect(privacyText).toContain('Article & Newsletter URL Imports')
    expect(privacyText).toContain('cookieless')
    expect(privacyText).toContain('No URL persistence')
    expect(privacyText).toContain('Optional Google Gemini AI Features')
    expect(privacyText).toContain('disabled by default')
    expect(privacyText).toContain('kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly')
    expect(privacyText).toContain('Allow Visual Uploads')
    cleanup()

    const docsRe = render(<DocsPage />)
    const docsReText = docsRe.container.textContent ?? ''
    expect(docsReText).toContain('Thumbnail Studio Pro')
    expect(docsReText).toContain('Approval Dashboard')
    expect(docsReText).toContain('approval-summary.html')
  })
})
