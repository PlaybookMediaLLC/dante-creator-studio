import { createFileRoute, Link, Outlet, redirect } from '@tanstack/react-router'
import { hasUnsafePathTraversal } from '../server/urlPolicy'

const CANONICAL_ORIGIN = 'https://creators.usedante.app'
const ASCII_CTRL_OR_SPACE_RE = /[\u0000-\u0020\u007f]/

export function buildSafeAppTarget(
  pathname: string,
  search: string,
  rawRequestUrl?: string,
): string {
  if (rawRequestUrl && hasUnsafePathTraversal(rawRequestUrl, pathname)) {
    return '/app'
  }
  if (ASCII_CTRL_OR_SPACE_RE.test(pathname) || ASCII_CTRL_OR_SPACE_RE.test(search)) {
    return '/app'
  }
  const rawTail = pathname.replace(/^\/apps\/?/, '')
  if (
    rawTail.includes('\\') ||
    rawTail.startsWith('/') ||
    hasUnsafePathTraversal(`/app/${rawTail}`, `/app/${rawTail}`)
  ) {
    return '/app'
  }

  const candidatePath = rawTail ? `/app/${rawTail}` : '/app'
  const safeSearch = search.startsWith('?') ? search : search ? `?${search}` : ''
  const candidate = `${candidatePath}${safeSearch}`

  try {
    const parsed = new URL(candidate, CANONICAL_ORIGIN)
    if (parsed.origin !== CANONICAL_ORIGIN) {
      return '/app'
    }
    if (parsed.pathname !== '/app' && !parsed.pathname.startsWith('/app/')) {
      return '/app'
    }
    if (hasUnsafePathTraversal(candidate, parsed.pathname)) {
      return '/app'
    }
    return `${parsed.pathname}${parsed.search}`
  } catch {
    return '/app'
  }
}

function redirectAppsRoot(request: Request): Response {
  let pathname = '/apps'
  let search = ''
  try {
    const parsed = new URL(request.url)
    pathname = parsed.pathname
    search = parsed.search
  } catch {
    pathname = '/apps'
    search = ''
  }
  return new Response(null, {
    status: 302,
    headers: {
      Location: buildSafeAppTarget(pathname, search, request.url),
      'Cache-Control': 'no-store',
      'X-Content-Type-Options': 'nosniff',
      'X-Robots-Tag': 'noindex, nofollow',
    },
  })
}

export const Route = createFileRoute('/apps')({
  server: {
    handlers: {
      GET: async ({ request }) => redirectAppsRoot(request),
      HEAD: async ({ request }) => redirectAppsRoot(request),
    },
  },
  beforeLoad: ({ location }) => {
    const target = buildSafeAppTarget(location.pathname, location.searchStr ?? '')
    throw redirect({ href: target })
  },
  head: () => ({
    meta: [
      { title: 'Redirecting to Dante Studio — Dante for Creators' },
      { name: 'robots', content: 'noindex, nofollow' },
    ],
  }),
  component: AppsAliasShell,
})

function AppsAliasShell() {
  return (
    <section className="band">
      <div className="frame">
        <div className="pad center">
          <p className="eyebrow">Redirecting</p>
          <h1>Opening Dante Studio</h1>
          <p className="lede" style={{ marginInline: 'auto' }}>
            Taking you to the authenticated workspace at{' '}
            <Link to="/app">/app</Link>.
          </p>
          <Outlet />
        </div>
      </div>
    </section>
  )
}
