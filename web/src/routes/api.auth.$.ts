import { createFileRoute } from '@tanstack/react-router'
import {
  type ApiProxyOptions,
  type AuthHandlerLike,
  dispatchBetterAuthRequest,
} from '../server/apiProxy'

export type { AuthHandlerLike }

/**
 * Handles `/api/auth/*` requests with mandatory `X-Content-Type-Options: nosniff`
 * (`ARCH-004`) and default `Cache-Control: no-store`, preserving multi-value
 * `Set-Cookie` headers.
 */
export async function handleAuthRouteRequest(
  request: Request,
  authInstance?: AuthHandlerLike,
  options?: ApiProxyOptions,
): Promise<Response> {
  return dispatchBetterAuthRequest(request, authInstance, options)
}

export const Route = createFileRoute('/api/auth/$')({
  server: {
    handlers: {
      GET: async ({ request, context }) => handleAuthRouteRequest(request, undefined, { context }),
      HEAD: async ({ request, context }) => handleAuthRouteRequest(request, undefined, { context }),
      OPTIONS: async ({ request, context }) =>
        handleAuthRouteRequest(request, undefined, { context }),
      POST: async ({ request, context }) => handleAuthRouteRequest(request, undefined, { context }),
      PUT: async ({ request, context }) => handleAuthRouteRequest(request, undefined, { context }),
      PATCH: async ({ request, context }) => handleAuthRouteRequest(request, undefined, { context }),
      DELETE: async ({ request, context }) =>
        handleAuthRouteRequest(request, undefined, { context }),
    },
  },
})
