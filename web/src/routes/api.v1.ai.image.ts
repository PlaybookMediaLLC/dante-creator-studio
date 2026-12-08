import { createFileRoute } from '@tanstack/react-router'
import { handleGeminiProxyForward } from '../server/geminiProxy'

export const Route = createFileRoute('/api/v1/ai/image')({
  server: {
    handlers: {
      POST: async ({ request }) => handleGeminiProxyForward(request, 'image'),
    },
  },
})
