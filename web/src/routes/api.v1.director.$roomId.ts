import { createFileRoute } from '@tanstack/react-router'
import { proxyDirectorRoomRequest, resolveGoApiOrigin } from '../server/apiProxy'
import { handleDirectorRoomRequest } from '../server/directorRoomDO'

export const Route = createFileRoute('/api/v1/director/$roomId')({
  server: {
    handlers: {
      GET: async ({ request, params, context }) => {
        if (resolveGoApiOrigin({ context })) {
          return proxyDirectorRoomRequest(request, params.roomId, { context })
        }
        return handleDirectorRoomRequest(request, params.roomId)
      },
      POST: async ({ request, params, context }) => {
        if (resolveGoApiOrigin({ context })) {
          return proxyDirectorRoomRequest(request, params.roomId, { context })
        }
        return handleDirectorRoomRequest(request, params.roomId)
      },
      DELETE: async ({ request, params, context }) => {
        if (resolveGoApiOrigin({ context })) {
          return proxyDirectorRoomRequest(request, params.roomId, { context })
        }
        return handleDirectorRoomRequest(request, params.roomId)
      },
    },
  },
})
