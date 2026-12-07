import { cleanup, render, screen } from '@testing-library/react'
import { afterEach, describe, expect, it, vi } from 'vitest'
import { CHANGELOG_RELEASES, formatReleaseDate } from '../src/data/changelog'
import { NotFoundPage } from '../src/router'
import { Route as CompareRoute } from '../src/routes/compare/$'
import { Route as LlmsRoute } from '../src/routes/llms[.]txt'
import { Route as RobotsRoute } from '../src/routes/robots[.]txt'
import { Route as SitemapRoute } from '../src/routes/sitemap[.]xml'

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

describe('GP-10 Frontend UX, Security Headers & Route Edge Cases', () => {
  it('serves /robots.txt, /sitemap.xml, /llms.txt, and /compare/* with X-Content-Type-Options: nosniff', async () => {
    const robotsHandlers = (
      RobotsRoute.options as unknown as { server: { handlers: { GET: () => Promise<Response> } } }
    ).server.handlers
    const robotsRes = await robotsHandlers.GET()
    expect(robotsRes.status).toBe(200)
    expect(robotsRes.headers.get('X-Content-Type-Options')).toBe('nosniff')
    expect(await robotsRes.text()).toContain('Sitemap: https://creators.usedante.app/sitemap.xml')

    const sitemapHandlers = (
      SitemapRoute.options as unknown as { server: { handlers: { GET: () => Promise<Response> } } }
    ).server.handlers
    const sitemapRes = await sitemapHandlers.GET()
    expect(sitemapRes.headers.get('X-Content-Type-Options')).toBe('nosniff')

    const llmsHandlers = (
      LlmsRoute.options as unknown as { server: { handlers: { GET: () => Promise<Response> } } }
    ).server.handlers
    const llmsRes = await llmsHandlers.GET()
    expect(llmsRes.headers.get('X-Content-Type-Options')).toBe('nosniff')

    const compareHandlers = (
      CompareRoute.options as unknown as { server: { handlers: { GET: () => Response } } }
    ).server.handlers
    const compareRes = compareHandlers.GET()
    expect(compareRes.status).toBe(301)
    expect(compareRes.headers.get('X-Content-Type-Options')).toBe('nosniff')
  })

  it('renders accessible 404 NotFoundPage with recovery navigation', () => {
    render(<NotFoundPage />)
    expect(screen.getByRole('heading', { level: 1 })).toBeTruthy()
    const links = screen.getAllByRole('link')
    expect(links.some((l) => l.getAttribute('href') === '/')).toBe(true)
  })

  it('formats UTC release dates deterministically across timezone boundaries and strips internal tooling bullets from live CHANGELOG.md', () => {
    expect(formatReleaseDate('2026-12-07')).toBe('December 7, 2026')
    expect(formatReleaseDate('2026-01-01')).toBe('January 1, 2026')

    const allPublicBullets = CHANGELOG_RELEASES.flatMap((r) => r.sections.flatMap((s) => s.entries))
    expect(allPublicBullets.some((e) => e.toLowerCase().startsWith('web,tooling:'))).toBe(false)
    expect(allPublicBullets.some((e) => e.toLowerCase().startsWith('tooling:'))).toBe(false)
  })
})
