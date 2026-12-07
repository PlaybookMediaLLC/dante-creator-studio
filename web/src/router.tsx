import { createRouter, Link } from '@tanstack/react-router'
import { routeTree } from './routeTree.gen'

export function NotFoundPage() {
  return (
    <section className="band">
      <title>Page Not Found — Dante for Creators</title>
      <meta name="robots" content="noindex" />
      <div className="frame">
        <div className="pad center">
          <p className="eyebrow">404 · Page not found</p>
          <h1>That page isn’t on the script.</h1>
          <p className="lede" style={{ marginInline: 'auto' }}>
            The page you requested doesn’t exist on creators.usedante.app. Head
            back home or open the Creator Guide.
          </p>
          <div className="cta" style={{ justifyContent: 'center' }}>
            <Link className="btn btn-ink" to="/">
              Back to Home
            </Link>
            <Link className="btn btn-raised" to="/docs">
              Creator Guide
            </Link>
          </div>
        </div>
      </div>
    </section>
  )
}

export function getRouter() {
  return createRouter({
    routeTree,
    scrollRestoration: true,
    defaultNotFoundComponent: NotFoundPage,
  })
}

declare module '@tanstack/react-router' {
  interface Register {
    router: ReturnType<typeof getRouter>
  }
}
