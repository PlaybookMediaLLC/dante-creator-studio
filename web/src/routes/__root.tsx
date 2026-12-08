import { useCallback, useMemo, useRef, useState } from 'react'
import {
  createRootRoute,
  HeadContent,
  Outlet,
  Scripts,
} from '@tanstack/react-router'
import { DownloadContext } from '../components/layout/DownloadContext'
import { DownloadModal } from '../components/layout/DownloadModal'
import { SiteFooter } from '../components/layout/SiteFooter'
import { SiteHeader } from '../components/layout/SiteHeader'
import { safeJsonLd } from '../data/seo'
import { FALLBACK_RELEASE, SITE } from '../data/site'
import { getLatestRelease } from '../server/releases'
import interLatinFontUrl from '@fontsource-variable/inter/files/inter-latin-standard-normal.woff2?url'
import appCssUrl from '../styles/index.css?url'

function buildSiteSchemas(version: string, dmgUrl: string) {
  return [
    {
      '@context': 'https://schema.org',
      '@type': 'Organization',
      name: SITE.company,
      url: SITE.origin,
      logo: `${SITE.origin}/apple-touch-icon.png`,
      email: SITE.supportEmail,
      sameAs: [SITE.githubUrl],
    },
    {
      '@context': 'https://schema.org',
      '@type': 'WebSite',
      name: SITE.name,
      url: SITE.origin,
    },
    {
      '@context': 'https://schema.org',
      '@type': 'SoftwareApplication',
      name: SITE.name,
      operatingSystem: 'macOS 15.0 or later',
      applicationCategory: 'MultimediaApplication',
      applicationSubCategory: 'Teleprompter',
      description: SITE.appDescription,
      url: SITE.origin,
      downloadUrl: dmgUrl,
      softwareVersion: version,
      image: `${SITE.origin}/apple-touch-icon.png`,
      offers: {
        '@type': 'Offer',
        price: '0',
        priceCurrency: 'USD',
      },
    },
  ]
}

export const Route = createRootRoute({
  staleTime: 10 * 60 * 1000,
  headers: () => ({
    'Cache-Control': 'public, max-age=0, s-maxage=300, stale-while-revalidate=3600',
    'X-Content-Type-Options': 'nosniff',
    'Referrer-Policy': 'strict-origin-when-cross-origin',
    'X-Frame-Options': 'DENY',
    'Strict-Transport-Security': 'max-age=63072000; includeSubDomains',
    // CDN-cached SSR responses cannot use per-request nonces for pre-paint theme/hydration scripts,
    // so `'unsafe-inline'` is scoped alongside strict `default-src 'self'`, `object-src 'none'`, `base-uri 'none'`, and no `'unsafe-eval'`.
    // HTTPS upgrades are enforced in production by Cloudflare Edge + HSTS without breaking local HTTP workerd previews.
    'Content-Security-Policy':
      "default-src 'self'; base-uri 'none'; object-src 'none'; frame-ancestors 'none'; form-action 'self'; img-src 'self' data:; font-src 'self'; style-src 'self' 'unsafe-inline'; script-src 'self' 'unsafe-inline'",
  }),
  loader: async () => {
    const release = await getLatestRelease()
    return { release }
  },
  head: ({ loaderData }) => {
    const release = loaderData?.release ?? FALLBACK_RELEASE
    const schemas = buildSiteSchemas(release.version, release.dmgUrl)
    return {
      meta: [
        { charSet: 'utf-8' },
        { name: 'viewport', content: 'width=device-width, initial-scale=1' },
        { name: 'description', content: SITE.description },
        { name: 'theme-color', media: '(prefers-color-scheme: light)', content: '#ffffff' },
        { name: 'theme-color', media: '(prefers-color-scheme: dark)', content: '#0a0a0a' },
        { property: 'og:type', content: 'website' },
        { property: 'og:site_name', content: SITE.name },
        { property: 'og:image', content: `${SITE.origin}/og-image.png` },
        { property: 'og:image:width', content: '1200' },
        { property: 'og:image:height', content: '630' },
        {
          property: 'og:image:alt',
          content: 'Dante for Creators teleprompter snapped beneath the MacBook notch on macOS',
        },
        { name: 'twitter:card', content: 'summary_large_image' },
      ],
      links: [
        {
          rel: 'preload',
          as: 'font',
          type: 'font/woff2',
          href: interLatinFontUrl,
          crossOrigin: 'anonymous',
        },
        { rel: 'stylesheet', href: appCssUrl },
        { rel: 'icon', type: 'image/svg+xml', href: '/favicon.svg' },
        { rel: 'apple-touch-icon', href: '/apple-touch-icon.png' },
        { rel: 'alternate', type: 'text/plain', title: 'LLM summary', href: '/llms.txt' },
      ],
      scripts: [
        {
          // Pre-paint theme initializer prevents wrong-theme flash before hydration.
          children:
            "try{var t=localStorage.getItem('dante-theme');if(t==='light'||t==='dark'){document.documentElement.dataset.theme=t;}}catch(e){}",
        },
        ...schemas.map((schema) => ({
          type: 'application/ld+json',
          children: safeJsonLd(schema),
        })),
      ],
    }
  },
  component: RootDocument,
})

function RootDocument() {
  const { release } = Route.useLoaderData()
  const [isOpen, setIsOpen] = useState(false)
  const returnFocusRef = useRef<HTMLElement | null>(null)

  const openDownload = useCallback(() => {
    returnFocusRef.current =
      document.activeElement instanceof HTMLElement ? document.activeElement : null
    setIsOpen(true)
  }, [])
  const closeDownload = useCallback(() => setIsOpen(false), [])

  const ctx = useMemo(
    () => ({ release, isOpen, openDownload, closeDownload, returnFocusRef }),
    [release, isOpen, openDownload, closeDownload],
  )

  return (
    <html lang="en" suppressHydrationWarning>
      <head>
        <HeadContent />
      </head>
      <body>
        <DownloadContext.Provider value={ctx}>
          <div className="page-shell" inert={isOpen}>
            <a href="#top" className="skip-link">
              Skip to main content
            </a>
            <SiteHeader />
            <main id="top" tabIndex={-1}>
              <Outlet />
            </main>
            <SiteFooter />
          </div>
          <DownloadModal />
        </DownloadContext.Provider>
        <Scripts />
      </body>
    </html>
  )
}
