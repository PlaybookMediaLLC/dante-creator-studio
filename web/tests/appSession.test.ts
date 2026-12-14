import { describe, expect, it, vi } from 'vitest'
import {
  resolveBillingPageData,
  resolveInitialStudioSession,
  resolveOrgPageData,
  resolveOverviewPageData,
  resolveSecurityPageData,
  resolveStudioPageData,
} from '../src/server/appSession'

const TEST_ENV = {
  env: {
    DANTE_AUTH_ORIGIN: 'https://auth.usedante.app',
    DANTE_GO_API_ORIGIN: 'https://api.usedante.app',
  },
}

function makeAuthReq(path = '/app/studio') {
  return new Request(`https://creators.usedante.app${path}`, {
    headers: { cookie: 'better-auth.session_token=valid-token-123' },
  })
}

function jsonRes(body: unknown, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { 'Content-Type': 'application/json' },
  })
}

function mockBaseAuth(url: string): Response | null {
  if (url.endsWith('/api/auth/get-session')) {
    return jsonRes({
      user: {
        id: 'usr_1',
        email: 'alex@studio.local',
        name: 'Alex Mercer',
        emailVerified: true,
        twoFactorEnabled: false,
      },
      session: {
        id: 'ses_1',
        activeOrganizationId: null,
      },
    })
  }
  if (url.endsWith('/api/auth/organization/list')) {
    return jsonRes([{ id: 'org_flagship', name: 'Flagship Studio', slug: 'flagship-studio' }])
  }
  if (url.endsWith('/api/auth/token')) {
    return jsonRes({ token: 'eyJ.mock.jwt' })
  }
  return null
}

describe('resolveInitialStudioSession (SSR zero-flash session + sidebar scripts hydration)', () => {
  it('returns signed-out without calling upstream when no Better Auth session cookie is present', async () => {
    const fetchSpy = vi.spyOn(globalThis, 'fetch')
    try {
      const req = new Request('https://creators.usedante.app/app/studio', {
        headers: { cookie: 'theme=dark' },
      })
      const res = await resolveInitialStudioSession(req)
      expect(res).toEqual({
        hydrated: true,
        session: null,
        organizations: [],
        activeOrgId: null,
        recentScripts: [],
        scriptCount: 0,
        scriptsHydrated: true,
      })
      expect(fetchSpy).not.toHaveBeenCalled()
    } finally {
      fetchSpy.mockRestore()
    }
  })

  it('hydrates authenticated session, active org, and top-3 sidebar scripts from Better Auth + Go API', async () => {
    const fetchMock = vi.fn(async (input: RequestInfo | URL, init?: RequestInit) => {
      const url = typeof input === 'string' ? input : input instanceof URL ? input.toString() : input.url
      const base = mockBaseAuth(url)
      if (base) return base
      if (url.startsWith('https://api.usedante.app/v1/sync')) {
        const authHdr = new Headers(init?.headers).get('authorization')
        expect(authHdr).toBe('Bearer eyJ.mock.jwt')
        return jsonRes({
          records: [
            { id: 's1', kind: 'script', payload: { id: 's1', title: 'Script 1', project: 'Main', body: 'Hello one', targetWpm: 150 } },
            { id: 's2', kind: 'script', payload: { id: 's2', title: 'Script 2', project: 'Shorts', body: 'Hello two', targetWPM: 160 } },
            { id: 's3', kind: 'script', payload: { id: 's3', title: 'Script 3', project: 'Main', body: 'Hello three', target_wpm: 140 } },
            { id: 's4', kind: 'script', payload: { id: 's4', title: 'Script 4', project: 'Archive', body: 'Hello four' } },
          ],
        })
      }
      return new Response('not found', { status: 404 })
    })
    const prevFetch = globalThis.fetch
    globalThis.fetch = fetchMock as unknown as typeof fetch
    try {
      const res = await resolveInitialStudioSession(makeAuthReq(), TEST_ENV)
      expect(res.hydrated).toBe(true)
      expect(res.session?.user.email).toBe('alex@studio.local')
      expect(res.organizations).toHaveLength(1)
      expect(res.activeOrgId).toBe('org_flagship')
      expect(res.scriptsHydrated).toBe(true)
      expect(res.scriptCount).toBe(4)
      expect(res.recentScripts).toEqual([
        { id: 's1', title: 'Script 1', project: 'Main', excerpt: 'Hello one', wpm: 150 },
        { id: 's2', title: 'Script 2', project: 'Shorts', excerpt: 'Hello two', wpm: 160 },
        { id: 's3', title: 'Script 3', project: 'Main', excerpt: 'Hello three', wpm: 140 },
      ])
    } finally {
      globalThis.fetch = prevFetch
    }
  })

  it('falls back to unhydrated (workspace skeleton) when auth upstream returns 503', async () => {
    const prevFetch = globalThis.fetch
    globalThis.fetch = vi.fn(async () => new Response('down', { status: 503 })) as unknown as typeof fetch
    try {
      const res = await resolveInitialStudioSession(makeAuthReq(), TEST_ENV)
      expect(res).toEqual({
        hydrated: false,
        session: null,
        organizations: [],
        activeOrgId: null,
        recentScripts: [],
        scriptCount: 0,
        scriptsHydrated: false,
      })
    } finally {
      globalThis.fetch = prevFetch
    }
  })
})

describe('child-route SSR page data resolvers', () => {
  it('fast-paths signed-out requests with 0 upstream calls across all 5 resolvers', async () => {
    const fetchSpy = vi.spyOn(globalThis, 'fetch')
    try {
      const req = new Request('https://creators.usedante.app/app/studio')
      const [studio, overview, billing, security, org] = await Promise.all([
        resolveStudioPageData(req, TEST_ENV),
        resolveOverviewPageData(req, TEST_ENV),
        resolveBillingPageData(req, TEST_ENV),
        resolveSecurityPageData(req, TEST_ENV),
        resolveOrgPageData(req, TEST_ENV),
      ])
      expect(studio.hydrated).toBe(false)
      expect(overview.hydrated).toBe(false)
      expect(billing.hydrated).toBe(false)
      expect(security.hydrated).toBe(false)
      expect(org.hydrated).toBe(false)
      expect(fetchSpy).not.toHaveBeenCalled()
    } finally {
      fetchSpy.mockRestore()
    }
  })

  it('hydrates Studio, Overview, Billing, Security, and Org page data in parallel', async () => {
    const fetchMock = vi.fn(async (input: RequestInfo | URL) => {
      const url = typeof input === 'string' ? input : input instanceof URL ? input.toString() : input.url
      const base = mockBaseAuth(url)
      if (base) return base
      if (url.startsWith('https://api.usedante.app/v1/sync')) return jsonRes({ records: [{ id: 's1' }] })
      if (url.startsWith('https://api.usedante.app/v1/reviews')) return jsonRes([{ id: 'r1', status: 'pending' }])
      if (url === 'https://api.usedante.app/v1/ai/status') return jsonRes({ tier: 'studio' })
      if (url.startsWith('https://api.usedante.app/v1/billing/status')) return jsonRes({ tier: 'studio', billingCycle: 'annual' })
      if (url === 'https://api.usedante.app/v1/orgs/org_flagship/security') return jsonRes({ enforce_local_only_media: true })
      if (url.endsWith('/api/auth/passkey/list-user-passkeys')) return jsonRes([{ id: 'pk_1', name: 'MacBook Pro' }])
      if (url.endsWith('/api/auth/list-sessions')) return jsonRes([{ id: 'ses_1' }])
      if (url.endsWith('/api/auth/multi-session/list-device-sessions')) return jsonRes([])
      if (url.endsWith('/api/auth/api-key/list')) return jsonRes([{ id: 'key_1' }])
      if (url.includes('/api/auth/organization/get-full-organization')) return jsonRes({ id: 'org_flagship', members: [] })
      if (url.includes('/api/auth/organization/list-teams')) return jsonRes({ teams: [{ id: 'tm_1', name: 'Editors' }] })
      if (url === 'https://api.usedante.app/v1/orgs/org_flagship/brand-kits') return jsonRes({ brandKits: [{ id: 'bk_1' }] })
      if (url === 'https://api.usedante.app/v1/orgs/org_flagship/audit-logs') return jsonRes({ entries: [{ id: 'al_1' }] })
      if (url.endsWith('/api/auth/sso/providers')) return jsonRes({ providers: [] })
      return new Response('not found', { status: 404 })
    })
    const prevFetch = globalThis.fetch
    globalThis.fetch = fetchMock as unknown as typeof fetch
    try {
      const studio = await resolveStudioPageData(makeAuthReq('/app/studio'), TEST_ENV)
      expect(studio).toEqual({
        hydrated: true,
        orgId: 'org_flagship',
        syncData: { records: [{ id: 's1' }] },
      })

      const overview = await resolveOverviewPageData(makeAuthReq('/app'), TEST_ENV)
      expect(overview).toEqual({
        hydrated: true,
        orgId: 'org_flagship',
        syncData: { records: [{ id: 's1' }] },
        reviewData: [{ id: 'r1', status: 'pending' }],
        aiData: { tier: 'studio' },
      })

      const billing = await resolveBillingPageData(makeAuthReq('/app/billing'), TEST_ENV)
      expect(billing).toEqual({
        hydrated: true,
        orgId: 'org_flagship',
        aiData: { tier: 'studio' },
        billingData: { tier: 'studio', billingCycle: 'annual' },
      })

      const security = await resolveSecurityPageData(makeAuthReq('/app/security'), TEST_ENV)
      expect(security).toEqual({
        hydrated: true,
        orgId: 'org_flagship',
        ndaData: { enforce_local_only_media: true },
        passkeysData: [{ id: 'pk_1', name: 'MacBook Pro' }],
        sessionsData: [{ id: 'ses_1' }],
        multiSessionsData: [],
      })

      const org = await resolveOrgPageData(makeAuthReq('/app/org'), TEST_ENV)
      expect(org).toEqual({
        hydrated: true,
        orgId: 'org_flagship',
        apiKeysData: [{ id: 'key_1' }],
        fullOrgData: { id: 'org_flagship', members: [] },
        teamsData: { teams: [{ id: 'tm_1', name: 'Editors' }] },
        brandKitsData: { brandKits: [{ id: 'bk_1' }] },
        auditLogsData: { entries: [{ id: 'al_1' }] },
        ssoProvidersData: { providers: [] },
      })
    } finally {
      globalThis.fetch = prevFetch
    }
  })
})
