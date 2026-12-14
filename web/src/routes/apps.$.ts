import { createFileRoute } from '@tanstack/react-router'
import { hasUnsafePathTraversal } from '../server/urlPolicy'

const CANONICAL_ORIGIN = 'https://creators.usedante.app'
const ASCII_CTRL_OR_SPACE_RE = /[\u0000-\u0020\u007f]/

export function buildAppsRedirectLocation(
  splat: string | undefined,
  requestUrl: string,
): string {
  const rawSplat = splat ?? ''
  if (ASCII_CTRL_OR_SPACE_RE.test(rawSplat) || rawSplat.includes('\\')) {
    return '/app'
  }

  let parsedReq: URL | null = null
  try {
    parsedReq = new URL(requestUrl)
  } catch {
    parsedReq = null
  }
  if (parsedReq && hasUnsafePathTraversal(requestUrl, parsedReq.pathname)) {
    return '/app'
  }

  const trimmedSplat = rawSplat.replace(/^\/+/, '')
  if (
    trimmedSplat.length > 0 &&
    hasUnsafePathTraversal(`/app/${trimmedSplat}`, `/app/${trimmedSplat}`)
  ) {
    return '/app'
  }

  const search = parsedReq?.search ?? ''
  if (ASCII_CTRL_OR_SPACE_RE.test(search)) {
    return '/app'
  }

  const candidatePath = trimmedSplat ? `/app/${trimmedSplat}` : '/app'
  const candidate = `${candidatePath}${search}`

  try {
    const verified = new URL(candidate, CANONICAL_ORIGIN)
    if (verified.origin !== CANONICAL_ORIGIN) {
      return '/app'
    }
    if (verified.pathname !== '/app' && !verified.pathname.startsWith('/app/')) {
      return '/app'
    }
    if (hasUnsafePathTraversal(candidate, verified.pathname)) {
      return '/app'
    }
    return `${verified.pathname}${verified.search}`
  } catch {
    return '/app'
  }
}

function redirectToApp(request: Request, splat: string | undefined): Response {
  const location = buildAppsRedirectLocation(splat, request.url)
  return new Response(null, {
    status: 302,
    headers: {
      Location: location,
      'Cache-Control': 'no-store',
      'X-Content-Type-Options': 'nosniff',
      'X-Robots-Tag': 'noindex, nofollow',
    },
  })
}

export const Route = createFileRoute('/apps/$')({
  server: {
    handlers: {
      GET: async ({ request, params }) => redirectToApp(request, params._splat),
      HEAD: async ({ request, params }) => redirectToApp(request, params._splat),
    },
  },
})
