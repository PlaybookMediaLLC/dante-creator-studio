import { createFileRoute } from '@tanstack/react-router'
import { handleGeminiProxyStatus } from '../server/geminiProxy'

export const Route = createFileRoute('/api/v1/ai/status')({
  server: {
    handlers: {
      GET: async ({ request }) => handleGeminiProxyStatus(request),
    },
  },
})
