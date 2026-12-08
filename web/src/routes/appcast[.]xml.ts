import { createFileRoute } from '@tanstack/react-router'
import { fetchSparkleAppcast } from '../server/appcast'

async function handleAppcastRequest(includeBody: boolean): Promise<Response> {
  const result = await fetchSparkleAppcast()
  if (!result.ok || !result.xml) {
    return new Response(
      includeBody ? 'Sparkle appcast feed is temporarily unavailable.\n' : null,
      {
        status: result.status,
        headers: {
          'Content-Type': 'text/plain; charset=utf-8',
          'Cache-Control': 'public, max-age=60',
          'X-Content-Type-Options': 'nosniff',
          'Content-Security-Policy': "default-src 'none'; sandbox",
          'Strict-Transport-Security': 'max-age=63072000; includeSubDomains',
        },
      },
    )
  }

  const cacheControl =
    result.source === 'stale'
      ? 'public, max-age=60, s-maxage=60, stale-while-revalidate=60'
      : 'public, max-age=300, s-maxage=300, stale-while-revalidate=300'

  return new Response(includeBody ? result.xml : null, {
    status: 200,
    headers: {
      'Content-Type': 'application/rss+xml; charset=utf-8',
      'Cache-Control': cacheControl,
      'X-Content-Type-Options': 'nosniff',
      'Content-Security-Policy': "default-src 'none'; sandbox",
      'Strict-Transport-Security': 'max-age=63072000; includeSubDomains',
    },
  })
}

export const Route = createFileRoute('/appcast.xml')({
  server: {
    handlers: {
      GET: async () => handleAppcastRequest(true),
      HEAD: async () => handleAppcastRequest(false),
    },
  },
})
