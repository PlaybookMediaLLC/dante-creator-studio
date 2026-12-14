import { createFileRoute } from '@tanstack/react-router'
import { proxyGoApiRequest } from '../server/apiProxy'

export const Route = createFileRoute('/api/v1/$')({
  server: {
    handlers: {
      GET: async ({ request, context }) => proxyGoApiRequest(request, { context }),
      HEAD: async ({ request, context }) => proxyGoApiRequest(request, { context }),
      OPTIONS: async ({ request, context }) => proxyGoApiRequest(request, { context }),
      POST: async ({ request, context }) => proxyGoApiRequest(request, { context }),
      PUT: async ({ request, context }) => proxyGoApiRequest(request, { context }),
      PATCH: async ({ request, context }) => proxyGoApiRequest(request, { context }),
      DELETE: async ({ request, context }) => proxyGoApiRequest(request, { context }),
    },
  },
})
