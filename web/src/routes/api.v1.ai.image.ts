import { createFileRoute } from '@tanstack/react-router'
import { proxyGoApiRequest, resolveGoApiOrigin } from '../server/apiProxy'
import { handleGeminiProxyForward } from '../server/geminiProxy'

export const Route = createFileRoute('/api/v1/ai/image')({
  server: {
    handlers: {
      POST: async ({ request, context }) => {
        if (resolveGoApiOrigin({ context })) {
          return proxyGoApiRequest(request, { context })
        }
        return handleGeminiProxyForward(request, 'image')
      },
    },
  },
})
