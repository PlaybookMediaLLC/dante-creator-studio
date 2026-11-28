import { createFileRoute } from '@tanstack/react-router'
import { COMPARISONS } from '../data/features'
import { SITE } from '../data/site'

const STATIC_PATHS = [
  '/',
  '/ios',
  '/docs',
  '/privacy',
  '/support',
  '/changelog',
  ...COMPARISONS.map((c) => `/compare/${c.slug}`),
]

export const Route = createFileRoute('/sitemap.xml')({
  server: {
    handlers: {
      GET: async () => {
        const urls = STATIC_PATHS.map(
          (path) => `  <url><loc>${SITE.origin}${path}</loc></url>`,
        ).join('\n')
        const xml = `<?xml version="1.0" encoding="UTF-8"?>\n<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">\n${urls}\n</urlset>\n`
        return new Response(xml, {
          headers: {
            'Content-Type': 'application/xml; charset=utf-8',
            'Cache-Control': 'public, max-age=3600',
          },
        })
      },
    },
  },
})
