import { createFileRoute } from '@tanstack/react-router'
import type { D1DatabaseLike } from '../server/aiQuotaLedger'
import { proxyGoApiRequest, resolveGoApiOrigin } from '../server/apiProxy'
import {
  D1ApprovalReviewStore,
  handleReviewTokenRequest,
  InMemoryApprovalReviewStore,
} from '../server/approvalReview'

const fallbackMemoryStore = new InMemoryApprovalReviewStore()

function resolveReviewStore(): D1ApprovalReviewStore | InMemoryApprovalReviewStore {
  const procEnv =
    typeof process !== 'undefined'
      ? (process.env as unknown as { DB?: D1DatabaseLike })
      : undefined
  if (procEnv?.DB) {
    return new D1ApprovalReviewStore(procEnv.DB)
  }
  return fallbackMemoryStore
}

export const Route = createFileRoute('/api/v1/reviews/$token')({
  server: {
    handlers: {
      GET: async ({ request, params, context }) => {
        if (resolveGoApiOrigin({ context })) {
          return proxyGoApiRequest(request, { context })
        }
        return handleReviewTokenRequest(request, params.token, resolveReviewStore())
      },
      POST: async ({ request, params, context }) => {
        if (resolveGoApiOrigin({ context })) {
          return proxyGoApiRequest(request, { context })
        }
        return handleReviewTokenRequest(request, params.token, resolveReviewStore())
      },
      DELETE: async ({ request, params, context }) => {
        if (resolveGoApiOrigin({ context })) {
          return proxyGoApiRequest(request, { context })
        }
        return handleReviewTokenRequest(request, params.token, resolveReviewStore())
      },
    },
  },
})
