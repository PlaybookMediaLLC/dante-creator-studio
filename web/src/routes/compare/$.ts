import { createFileRoute } from '@tanstack/react-router'

// Competitor comparison pages were retired. Permanently redirect any old
// /compare/* link (search results, bookmarks, inbound links) to the home page.
const redirectHome = () =>
  new Response(null, {
    status: 301,
    headers: {
      Location: '/',
      'Cache-Control': 'public, max-age=86400',
      'X-Content-Type-Options': 'nosniff',
    },
  })

export const Route = createFileRoute('/compare/$')({
  server: {
    handlers: {
      GET: redirectHome,
      HEAD: redirectHome,
    },
  },
})
