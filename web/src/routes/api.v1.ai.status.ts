import { createFileRoute } from '@tanstack/react-router'
import { proxyGoApiRequest, resolveGoApiOrigin } from '../server/apiProxy'
import { handleGeminiProxyStatus } from '../server/geminiProxy'

export const Route = createFileRoute('/api/v1/ai/status')({
  server: {
    handlers: {
      GET: async ({ request, context }) => {
        if (resolveGoApiOrigin({ context })) {
          return proxyGoApiRequest(request, { context })
        }
        return handleGeminiProxyStatus(request)
      },
    },
  },
})
