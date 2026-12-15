import { createServerFn } from '@tanstack/react-start'
import { getRequest, setResponseHeader } from '@tanstack/react-start/server'
import { hasBetterAuthSessionCookie, proxyBetterAuthRequest, proxyGoApiRequest } from './apiProxy'

export interface InitialAuthUser {
  id: string
  email: string
  name: string
  image: string | null
  emailVerified: boolean
  twoFactorEnabled: boolean
}

export interface InitialAuthSessionMeta {
  id: string
  activeOrganizationId: string | null
  activeTeamId: string | null
  expiresAt: string | null
  ipAddress: string | null
  userAgent: string | null
}

export interface InitialAuthSessionState {
  user: InitialAuthUser
  session: InitialAuthSessionMeta
}

export interface InitialOrganizationSummary {
  id: string
  name: string
  slug: string
  role?: string
  seatLimit?: number
  memberCount?: number
}

export interface InitialSidebarScript {
  id: string
  title: string
  project: string
  excerpt: string
  wpm: number
}

export interface InitialStudioSession {
  hydrated: boolean
  session: InitialAuthSessionState | null
  organizations: InitialOrganizationSummary[]
  activeOrgId: string | null
  recentScripts: InitialSidebarScript[]
  scriptCount: number
  scriptsHydrated: boolean
}

export type JsonValue =
  | string
  | number
  | boolean
  | null
  | JsonValue[]
  | { [key: string]: JsonValue | undefined }

export interface StudioPageData {
  hydrated: boolean
  orgId: string | null
  syncData: JsonValue
}

export interface OverviewPageData {
  hydrated: boolean
  orgId: string | null
  syncData: JsonValue
  reviewData: JsonValue
  aiData: JsonValue
}

export interface BillingPageData {
  hydrated: boolean
  orgId: string | null
  aiData: JsonValue
  billingData: JsonValue
}

export interface SecurityPageData {
  hydrated: boolean
  orgId: string | null
  ndaData: JsonValue
  passkeysData: JsonValue
  sessionsData: JsonValue
  multiSessionsData: JsonValue
}

export interface OrgPageData {
  hydrated: boolean
  orgId: string | null
  apiKeysData: JsonValue
  fullOrgData: JsonValue
  teamsData: JsonValue
  brandKitsData: JsonValue
  auditLogsData: JsonValue
  ssoProvidersData: JsonValue
}

const UNHYDRATED_SESSION: InitialStudioSession = {
  hydrated: false,
  session: null,
  organizations: [],
  activeOrgId: null,
  recentScripts: [],
  scriptCount: 0,
  scriptsHydrated: false,
}

const SIGNED_OUT_SESSION: InitialStudioSession = {
  hydrated: true,
  session: null,
  organizations: [],
  activeOrgId: null,
  recentScripts: [],
  scriptCount: 0,
  scriptsHydrated: true,
}

const TIMEOUT_MS = 4000

function asObj(value: unknown): Record<string, unknown> | null {
  return typeof value === 'object' && value !== null && !Array.isArray(value)
    ? (value as Record<string, unknown>)
    : null
}

function str(rec: Record<string, unknown> | null, ...keys: string[]): string | undefined {
  for (const key of keys) {
    const v = rec?.[key]
    if (typeof v === 'string' && v.trim()) return v.trim()
  }
  return undefined
}

function num(rec: Record<string, unknown> | null, ...keys: string[]): number | undefined {
  for (const key of keys) {
    const v = rec?.[key]
    if (typeof v === 'number' && Number.isFinite(v)) return v
  }
  return undefined
}

function parseSessionPayload(payload: unknown): InitialAuthSessionState | null {
  const rec = asObj(payload)
  const u = asObj(rec?.user)
  const s = asObj(rec?.session)
  const id = str(u, 'id')
  const email = str(u, 'email')
  if (!id || !email) return null
  return {
    user: {
      id,
      email,
      name: str(u, 'name') ?? email,
      image: str(u, 'image') ?? null,
      emailVerified: u?.emailVerified === true,
      twoFactorEnabled: Boolean(u?.twoFactorEnabled),
    },
    session: {
      id: str(s, 'id') ?? 'active',
      activeOrganizationId: str(s, 'activeOrganizationId') ?? null,
      activeTeamId: str(s, 'activeTeamId') ?? null,
      expiresAt: str(s, 'expiresAt') ?? null,
      ipAddress: str(s, 'ipAddress') ?? null,
      userAgent: str(s, 'userAgent') ?? null,
    },
  }
}

function parseOrganizationsPayload(payload: unknown): InitialOrganizationSummary[] {
  const rec = asObj(payload)
  const list = Array.isArray(payload)
    ? payload
    : Array.isArray(rec?.organizations)
      ? rec.organizations
      : Array.isArray(rec?.data)
        ? rec.data
        : []
  const out: InitialOrganizationSummary[] = []
  for (const item of list) {
    const r = asObj(item)
    const id = str(r, 'id')
    const name = str(r, 'name')
    if (id && name) {
      out.push({
        id,
        name,
        slug: str(r, 'slug') ?? id,
        role: str(r, 'role'),
        seatLimit: num(r, 'seatLimit'),
        memberCount: num(r, 'memberCount'),
      })
    }
  }
  return out
}

function parseSidebarScripts(payload: unknown): {
  recentScripts: InitialSidebarScript[]
  scriptCount: number
} {
  const rec = asObj(payload)
  const raw = Array.isArray(rec?.records)
    ? rec.records
    : Array.isArray(rec?.scripts)
      ? rec.scripts
      : []
  const items: InitialSidebarScript[] = []
  for (const entry of raw) {
    const e = asObj(entry)
    if (!e || (e.kind && e.kind !== 'script')) continue
    const p = asObj(e.payload) ?? e
    const body = typeof p.body === 'string' ? p.body.replace(/\s+/g, ' ').trim() : ''
    items.push({
      id: str(p, 'id') ?? str(e, 'id') ?? String(items.length),
      title: str(p, 'title') ?? 'Untitled Script',
      project: str(p, 'project') ?? 'Studio',
      excerpt: body || 'Ready for Smart Follow',
      wpm: num(p, 'targetWpm', 'targetWPM', 'target_wpm') ?? 145,
    })
  }
  return { recentScripts: items.slice(0, 3), scriptCount: items.length }
}

interface ResolvedAuthContext {
  kind: 'ok'
  request: Request
  cookie: string
  session: InitialAuthSessionState
  organizations: InitialOrganizationSummary[]
  activeOrgId: string | null
  jwt: string | null
}

type AuthLookupResult =
  | ResolvedAuthContext
  | { kind: 'signed_out' }
  | { kind: 'unhydrated' }

function makeSubRequest(request: Request, cookie: string, path: string): Request {
  const headers: Record<string, string> = { cookie, accept: 'application/json' }
  const cfIp = request.headers.get('cf-connecting-ip')?.trim()
  if (cfIp) headers['cf-connecting-ip'] = cfIp
  return new Request(new URL(path, request.url), { method: 'GET', headers })
}

async function fetchAuthJson(
  auth: ResolvedAuthContext,
  path: string,
  context?: unknown,
): Promise<{ ok: boolean; data: JsonValue }> {
  try {
    const res = await proxyBetterAuthRequest(makeSubRequest(auth.request, auth.cookie, path), {
      context,
      timeoutMs: TIMEOUT_MS,
    })
    if (!res.ok) return { ok: false, data: null }
    return { ok: true, data: ((await res.json().catch(() => null)) as JsonValue) ?? null }
  } catch {
    return { ok: false, data: null }
  }
}

async function fetchGoJson(
  auth: ResolvedAuthContext,
  path: string,
  context?: unknown,
): Promise<{ ok: boolean; data: JsonValue }> {
  try {
    const res = await proxyGoApiRequest(makeSubRequest(auth.request, auth.cookie, path), {
      context,
      timeoutMs: TIMEOUT_MS,
      resolveSessionJwt: () => auth.jwt,
    })
    if (!res.ok) return { ok: false, data: null }
    return { ok: true, data: ((await res.json().catch(() => null)) as JsonValue) ?? null }
  } catch {
    return { ok: false, data: null }
  }
}

async function resolveAuthContext(
  request: Request | null,
  context?: unknown,
): Promise<AuthLookupResult> {
  if (!request) return { kind: 'unhydrated' }
  const cookie = request.headers.get('cookie')
  if (!cookie || !hasBetterAuthSessionCookie(cookie)) {
    return { kind: 'signed_out' }
  }

  try {
    const sessionRes = await proxyBetterAuthRequest(
      makeSubRequest(request, cookie, '/api/auth/get-session'),
      { context, timeoutMs: TIMEOUT_MS },
    )
    if (sessionRes.status === 401 || sessionRes.status === 403) {
      return { kind: 'signed_out' }
    }
    if (!sessionRes.ok) {
      return { kind: 'unhydrated' }
    }
    const session = parseSessionPayload(await sessionRes.json().catch(() => null))
    if (!session) {
      return { kind: 'signed_out' }
    }

    const [orgRes, tokenRes] = await Promise.all([
      proxyBetterAuthRequest(makeSubRequest(request, cookie, '/api/auth/organization/list'), {
        context,
        timeoutMs: TIMEOUT_MS,
      }).catch(() => null),
      proxyBetterAuthRequest(makeSubRequest(request, cookie, '/api/auth/token'), {
        context,
        timeoutMs: TIMEOUT_MS,
      }).catch(() => null),
    ])

    const organizations =
      orgRes?.ok ? parseOrganizationsPayload(await orgRes.json().catch(() => null)) : []
    const tokenBody =
      tokenRes?.ok ? asObj(await tokenRes.json().catch(() => null)) : null
    const jwt = str(tokenBody, 'token') ?? null
    const activeOrgId = session.session.activeOrganizationId ?? organizations[0]?.id ?? null

    return {
      kind: 'ok',
      request,
      cookie,
      session,
      organizations,
      activeOrgId,
      jwt,
    }
  } catch {
    return { kind: 'unhydrated' }
  }
}

function withNoStoreRequest<T>(
  resolver: (request: Request | null, context?: unknown) => Promise<T>,
) {
  return async ({ context }: { context?: unknown }): Promise<T> => {
    try {
      setResponseHeader('Cache-Control', 'private, no-store')
    } catch {
      // Outside HTTP response context (e.g. unit tests).
    }
    let request: Request | null = null
    try {
      request = getRequest()
    } catch {
      request = null
    }
    return resolver(request, context)
  }
}

export async function resolveInitialStudioSession(
  request: Request | null,
  context?: unknown,
): Promise<InitialStudioSession> {
  const auth = await resolveAuthContext(request, context)
  if (auth.kind === 'signed_out') return SIGNED_OUT_SESSION
  if (auth.kind === 'unhydrated') return UNHYDRATED_SESSION

  const q = auth.activeOrgId ? `?orgId=${encodeURIComponent(auth.activeOrgId)}` : ''
  const syncRes = await fetchGoJson(auth, `/api/v1/sync${q}`, context)
  const sidebar = syncRes.ok
    ? parseSidebarScripts(syncRes.data)
    : { recentScripts: [], scriptCount: 0 }

  return {
    hydrated: true,
    session: auth.session,
    organizations: auth.organizations,
    activeOrgId: auth.activeOrgId,
    recentScripts: sidebar.recentScripts,
    scriptCount: sidebar.scriptCount,
    scriptsHydrated: syncRes.ok,
  }
}

export async function resolveStudioPageData(
  request: Request | null,
  context?: unknown,
): Promise<StudioPageData> {
  const auth = await resolveAuthContext(request, context)
  if (auth.kind !== 'ok') return { hydrated: false, orgId: null, syncData: null }

  const q = auth.activeOrgId ? `?orgId=${encodeURIComponent(auth.activeOrgId)}` : ''
  const syncRes = await fetchGoJson(auth, `/api/v1/sync${q}`, context)
  return {
    hydrated: syncRes.ok,
    orgId: auth.activeOrgId,
    syncData: syncRes.data,
  }
}

export async function resolveOverviewPageData(
  request: Request | null,
  context?: unknown,
): Promise<OverviewPageData> {
  const auth = await resolveAuthContext(request, context)
  if (auth.kind !== 'ok') {
    return { hydrated: false, orgId: null, syncData: null, reviewData: null, aiData: null }
  }

  const q = auth.activeOrgId ? `?orgId=${encodeURIComponent(auth.activeOrgId)}` : ''
  const [syncRes, reviewRes, aiRes] = await Promise.all([
    fetchGoJson(auth, `/api/v1/sync${q}`, context),
    fetchGoJson(auth, `/api/v1/reviews${q}`, context),
    fetchGoJson(auth, '/api/v1/ai/status', context),
  ])
  return {
    hydrated: syncRes.ok || reviewRes.ok || aiRes.ok,
    orgId: auth.activeOrgId,
    syncData: syncRes.data,
    reviewData: reviewRes.data,
    aiData: aiRes.data,
  }
}

export async function resolveBillingPageData(
  request: Request | null,
  context?: unknown,
): Promise<BillingPageData> {
  const auth = await resolveAuthContext(request, context)
  if (auth.kind !== 'ok') {
    return { hydrated: false, orgId: null, aiData: null, billingData: null }
  }

  const q = auth.activeOrgId ? `?orgId=${encodeURIComponent(auth.activeOrgId)}` : ''
  const [aiRes, billingRes] = await Promise.all([
    fetchGoJson(auth, '/api/v1/ai/status', context),
    fetchGoJson(auth, `/api/v1/billing/status${q}`, context),
  ])
  return {
    hydrated: billingRes.ok || aiRes.ok,
    orgId: auth.activeOrgId,
    aiData: aiRes.data,
    billingData: billingRes.data,
  }
}

export async function resolveSecurityPageData(
  request: Request | null,
  context?: unknown,
): Promise<SecurityPageData> {
  const auth = await resolveAuthContext(request, context)
  if (auth.kind !== 'ok') {
    return {
      hydrated: false,
      orgId: null,
      ndaData: null,
      passkeysData: null,
      sessionsData: null,
      multiSessionsData: null,
    }
  }

  const enc = auth.activeOrgId ? encodeURIComponent(auth.activeOrgId) : ''
  const [ndaRes, passkeysRes, sessionsRes, multiSessionsRes] = await Promise.all([
    enc ? fetchGoJson(auth, `/api/v1/orgs/${enc}/security`, context) : Promise.resolve(null),
    fetchAuthJson(auth, '/api/auth/passkey/list-user-passkeys', context),
    fetchAuthJson(auth, '/api/auth/list-sessions', context),
    fetchAuthJson(auth, '/api/auth/multi-session/list-device-sessions', context),
  ])
  return {
    hydrated: Boolean(passkeysRes.ok || sessionsRes.ok || ndaRes?.ok),
    orgId: auth.activeOrgId,
    ndaData: ndaRes?.data ?? null,
    passkeysData: passkeysRes.data,
    sessionsData: sessionsRes.data,
    multiSessionsData: multiSessionsRes.data,
  }
}

export async function resolveOrgPageData(
  request: Request | null,
  context?: unknown,
): Promise<OrgPageData> {
  const auth = await resolveAuthContext(request, context)
  if (auth.kind !== 'ok') {
    return {
      hydrated: false,
      orgId: null,
      apiKeysData: null,
      fullOrgData: null,
      teamsData: null,
      brandKitsData: null,
      auditLogsData: null,
      ssoProvidersData: null,
    }
  }

  const enc = auth.activeOrgId ? encodeURIComponent(auth.activeOrgId) : ''
  const [apiKeysRes, fullOrgRes, teamsRes, brandKitsRes, auditLogsRes, ssoProvidersRes] =
    await Promise.all([
      fetchAuthJson(auth, '/api/auth/api-key/list', context),
      enc
        ? fetchAuthJson(auth, `/api/auth/organization/get-full-organization?organizationId=${enc}`, context)
        : Promise.resolve(null),
      enc
        ? fetchAuthJson(auth, `/api/auth/organization/list-teams?organizationId=${enc}`, context)
        : Promise.resolve(null),
      enc ? fetchGoJson(auth, `/api/v1/orgs/${enc}/brand-kits`, context) : Promise.resolve(null),
      enc ? fetchGoJson(auth, `/api/v1/orgs/${enc}/audit-logs`, context) : Promise.resolve(null),
      enc ? fetchAuthJson(auth, '/api/auth/sso/providers', context) : Promise.resolve(null),
    ])

  return {
    hydrated: Boolean(apiKeysRes.ok || fullOrgRes?.ok || teamsRes?.ok || brandKitsRes?.ok),
    orgId: auth.activeOrgId,
    apiKeysData: apiKeysRes.data,
    fullOrgData: fullOrgRes?.data ?? null,
    teamsData: teamsRes?.data ?? null,
    brandKitsData: brandKitsRes?.data ?? null,
    auditLogsData: auditLogsRes?.data ?? null,
    ssoProvidersData: ssoProvidersRes?.data ?? null,
  }
}

export const getInitialStudioSession = createServerFn({ method: 'GET' }).handler(
  withNoStoreRequest(resolveInitialStudioSession),
)

export const getStudioPageData = createServerFn({ method: 'GET' }).handler(
  withNoStoreRequest(resolveStudioPageData),
)

export const getOverviewPageData = createServerFn({ method: 'GET' }).handler(
  withNoStoreRequest(resolveOverviewPageData),
)

export const getBillingPageData = createServerFn({ method: 'GET' }).handler(
  withNoStoreRequest(resolveBillingPageData),
)

export const getSecurityPageData = createServerFn({ method: 'GET' }).handler(
  withNoStoreRequest(resolveSecurityPageData),
)

export const getOrgPageData = createServerFn({ method: 'GET' }).handler(
  withNoStoreRequest(resolveOrgPageData),
)
