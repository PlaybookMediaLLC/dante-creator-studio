// SPDX-License-Identifier: Apache-2.0
// Hardened loopback HTTP client for seeding Dante Cloud via real dante-auth & dante-api endpoints.

import { execFile } from 'node:child_process'
import { promisify } from 'node:util'
import {
  assertAllOriginsSafe,
  assertOriginResolvesToLoopback,
  validateLoopbackDatabaseUrl,
} from './safety.mjs'

const execFileAsync = promisify(execFile)
const SAFE_LOCAL_SEED_EMAIL_RE = /^[a-z0-9._-]+@studio\.local$/i

/**
 * Extracts and merges Set-Cookie headers from a Fetch Response into a cookie jar Map.
 * Parses cookie attributes strictly after the first `;` so values containing `max-age=0`
 * or `Max-Age=01` do not falsely delete cookies.
 * @param {Response} res
 * @param {Map<string, string>} jar
 */
export function mergeSetCookies(res, jar) {
  /** @type {Headers & { getSetCookie?: () => string[] }} */
  const headers = res.headers
  const rawList =
    typeof headers.getSetCookie === 'function'
      ? headers.getSetCookie()
      : headers.get('set-cookie')
        ? [/** @type {string} */ (headers.get('set-cookie'))]
        : []

  for (const line of rawList) {
    const segments = line.split(';')
    const first = segments[0]?.trim() ?? ''
    const eq = first.indexOf('=')
    if (eq <= 0) continue
    const name = first.slice(0, eq).trim()
    const val = first.slice(eq + 1).trim()
    if (!name) continue

    const attrs = segments.slice(1).map((s) => s.trim().toLowerCase())
    const isZeroMaxAge = attrs.some((attr) => /^max-age\s*=\s*(?:0|-\d+)$/.test(attr))
    if (val === '' || isZeroMaxAge) {
      jar.delete(name)
    } else {
      jar.set(name, val)
    }
  }
}

/**
 * Serializes a cookie jar Map into an HTTP Cookie header value.
 * @param {Map<string, string>} jar
 * @returns {string}
 */
export function serializeCookies(jar) {
  return Array.from(jar.entries())
    .map(([k, v]) => `${k}=${v}`)
    .join('; ')
}

/**
 * Formats an actionable error detail from either Better Auth (`message`/`code`) or Go (`error`/`message`).
 * @param {{ status: number, data: any, rawText?: string }} res
 * @returns {string}
 */
export function formatApiError(res) {
  const parts = [`HTTP ${res.status}`]
  if (typeof res.data?.code === 'string' && res.data.code) parts.push(res.data.code)
  if (typeof res.data?.error === 'string' && res.data.error) parts.push(res.data.error)
  if (typeof res.data?.message === 'string' && res.data.message) parts.push(res.data.message)
  if (parts.length === 1 && res.rawText) {
    parts.push(res.rawText.slice(0, 160).replace(/\s+/g, ' ').trim())
  }
  return parts.join(' — ')
}

/**
 * Safely parses JSON from an HTTP response without throwing on non-JSON bodies.
 * @param {Response} res
 * @returns {Promise<{ ok: boolean, status: number, data: any, rawText: string }>}
 */
async function readResponse(res) {
  const rawText = await res.text()
  let data = null
  if (rawText) {
    try {
      data = JSON.parse(rawText)
    } catch {
      data = null
    }
  }
  return { ok: res.ok, status: res.status, data, rawText }
}

/**
 * Default local-dev-only helper that marks synthetic `@studio.local` accounts as
 * `emailVerified = true` in the local Docker Compose PostgreSQL database (or an
 * explicitly provided loopback `--database-url`) so Better Auth's mandatory
 * `requireEmailVerificationOnInvitation: true` security check passes cleanly
 * without weakening production auth policy.
 *
 * @param {string} email
 * @param {{ databaseUrl?: string | null }} [opts]
 * @returns {Promise<boolean>}
 */
export async function defaultVerifyLocalStudioEmail(email, opts = {}) {
  const normalized = String(email || '').trim().toLowerCase()
  if (!SAFE_LOCAL_SEED_EMAIL_RE.test(normalized)) {
    throw new Error(
      `SAFETY BLOCK: refusing to auto-verify non-synthetic email "${email}" (only *@studio.local is permitted).`,
    )
  }

  // SAFE_LOCAL_SEED_EMAIL_RE strictly restricts characters to [a-z0-9._-] + @studio.local.
  const sql = `UPDATE "user" SET "emailVerified" = true WHERE lower(email) = '${normalized}';`

  if (opts.databaseUrl) {
    const check = validateLoopbackDatabaseUrl(opts.databaseUrl)
    if (!check.ok) {
      throw new Error(check.error)
    }
    await execFileAsync('psql', [check.url, '-v', 'ON_ERROR_STOP=1', '-c', sql], {
      timeout: 10_000,
    })
    return true
  }

  try {
    await execFileAsync(
      'docker',
      [
        'compose',
        'exec',
        '-T',
        'postgres',
        'psql',
        '-U',
        'dante',
        '-d',
        'dante_cloud',
        '-v',
        'ON_ERROR_STOP=1',
        '-c',
        sql,
      ],
      { timeout: 10_000 },
    )
    return true
  } catch {
    return false
  }
}

/**
 * @typedef {{
 *   webOrigin: string
 *   authOrigin: string
 *   apiOrigin: string
 *   databaseUrl?: string | null
 *   fetchImpl?: typeof fetch
 *   dnsLookupImpl?: (hostname: string, opts: { all: true }) => Promise<Array<{ address: string }>>
 *   verifyLocalEmailImpl?: (email: string) => Promise<boolean>
 *   timeoutMs?: number
 * }} DanteSeedClientConfig
 */

export class DanteSeedClient {
  /**
   * @param {DanteSeedClientConfig} config
   */
  constructor(config) {
    // Defense-in-depth: validate origins even when DanteSeedClient is constructed directly.
    const safe = assertAllOriginsSafe({
      webOrigin: config.webOrigin,
      authOrigin: config.authOrigin,
      apiOrigin: config.apiOrigin,
    })
    this.webOrigin = safe.webOrigin
    this.authOrigin = safe.authOrigin
    this.apiOrigin = safe.apiOrigin
    this.databaseUrl = config.databaseUrl ?? null
    if (this.databaseUrl) {
      const dbCheck = validateLoopbackDatabaseUrl(this.databaseUrl)
      if (!dbCheck.ok) {
        throw new Error(dbCheck.error)
      }
    }
    this.fetchImpl = config.fetchImpl ?? globalThis.fetch
    this.dnsLookupImpl = config.dnsLookupImpl
    this.verifyLocalEmailImpl =
      config.verifyLocalEmailImpl ??
      ((email) => defaultVerifyLocalStudioEmail(email, { databaseUrl: this.databaseUrl }))
    this.timeoutMs = config.timeoutMs ?? 15_000
  }

  /**
   * @param {string} url
   * @param {RequestInit} [init]
   */
  async _fetchWithTimeout(url, init = {}) {
    const controller = new AbortController()
    const timer = setTimeout(() => controller.abort(), this.timeoutMs)
    try {
      return await this.fetchImpl(url, {
        ...init,
        redirect: 'manual',
        signal: controller.signal,
      })
    } finally {
      clearTimeout(timer)
    }
  }

  /**
   * Verifies DNS loopback safety for all origins, then checks local dante-auth (`/readyz`),
   * dante-api (`/readyz`), and optional Vite web server health.
   * Requires strict 2xx on backend readiness probes (never accepts 3xx redirects as healthy).
   */
  async checkHealth() {
    await Promise.all([
      assertOriginResolvesToLoopback(this.webOrigin, this.dnsLookupImpl),
      assertOriginResolvesToLoopback(this.authOrigin, this.dnsLookupImpl),
      assertOriginResolvesToLoopback(this.apiOrigin, this.dnsLookupImpl),
    ])

    const check = async (name, url, allowRedirect = false) => {
      try {
        const res = await this._fetchWithTimeout(url, { method: 'GET' })
        const healthy = allowRedirect
          ? res.status >= 200 && res.status < 400
          : res.status >= 200 && res.status < 300
        return { name, url, healthy, status: res.status }
      } catch (err) {
        return {
          name,
          url,
          healthy: false,
          status: 0,
          error: err instanceof Error ? err.message : String(err),
        }
      }
    }

    const [authReady, api, web] = await Promise.all([
      check('dante-auth', `${this.authOrigin}/readyz`, false),
      check('dante-api', `${this.apiOrigin}/readyz`, false),
      check('vite-web', `${this.webOrigin}/`, true),
    ])

    return { auth: authReady, api, web }
  }

  /**
   * Executes an authenticated JSON request against dante-auth using a cookie jar.
   * @param {Map<string, string>} jar
   * @param {string} method
   * @param {string} path
   * @param {Record<string, unknown>} [body]
   */
  async authRequest(jar, method, path, body) {
    /** @type {Record<string, string>} */
    const headers = {
      Origin: this.webOrigin,
      Accept: 'application/json',
    }
    const cookie = serializeCookies(jar)
    if (cookie) headers.Cookie = cookie
    if (body !== undefined) headers['Content-Type'] = 'application/json'

    const res = await this._fetchWithTimeout(`${this.authOrigin}${path}`, {
      method,
      headers,
      body: body !== undefined ? JSON.stringify(body) : undefined,
    })
    mergeSetCookies(res, jar)
    return readResponse(res)
  }

  /**
   * Executes a request against dante-api (authenticated when jwt is supplied).
   * @param {string | null} jwt
   * @param {string} method
   * @param {string} path
   * @param {Record<string, unknown>} [body]
   */
  async apiRequest(jwt, method, path, body) {
    /** @type {Record<string, string>} */
    const headers = {
      Origin: this.webOrigin,
      Accept: 'application/json',
    }
    if (jwt) headers.Authorization = `Bearer ${jwt}`
    if (body !== undefined) headers['Content-Type'] = 'application/json'

    const res = await this._fetchWithTimeout(`${this.apiOrigin}${path}`, {
      method,
      headers,
      body: body !== undefined ? JSON.stringify(body) : undefined,
    })
    return readResponse(res)
  }

  /**
   * Idempotently ensures a Better Auth email+password user exists and returns an
   * authenticated session cookie jar + user ID.
   * Tries sign-in FIRST to avoid hitting Better Auth's tighter `/sign-up/email` rate limit
   * and HIBP checks on idempotent re-runs, then falls back to sign-up on 401/404.
   * @param {{ name: string, email: string, password: string }} input
   * @returns {Promise<{ userId: string, email: string, name: string, created: boolean, jar: Map<string, string> }>}
   */
  async ensureUser(input) {
    const signInJar = new Map()
    const signIn = await this.authRequest(signInJar, 'POST', '/api/auth/sign-in/email', {
      email: input.email,
      password: input.password,
    })

    if (signIn.ok && signIn.data?.user?.id) {
      return {
        userId: String(signIn.data.user.id),
        email: input.email,
        name: String(signIn.data.user.name || input.name),
        created: false,
        jar: signInJar,
      }
    }

    // Only fall back to sign-up if the user wasn't found / credentials didn't match;
    // surface 429/5xx errors directly instead of masking them.
    if (signIn.status !== 401 && signIn.status !== 404 && signIn.status !== 400) {
      throw new Error(`Failed to sign in user ${input.email}: ${formatApiError(signIn)}`)
    }

    const signUpJar = new Map()
    const signUp = await this.authRequest(signUpJar, 'POST', '/api/auth/sign-up/email', {
      name: input.name,
      email: input.email,
      password: input.password,
    })

    if (signUp.ok && signUp.data?.user?.id) {
      return {
        userId: String(signUp.data.user.id),
        email: input.email,
        name: input.name,
        created: true,
        jar: signUpJar,
      }
    }

    throw new Error(
      `Failed to ensure user ${input.email} (signIn: ${formatApiError(signIn)}; signUp: ${formatApiError(signUp)})`,
    )
  }

  /**
   * Sets active Better Auth organization for the session cookie jar.
   * @param {Map<string, string>} jar
   * @param {string} organizationId
   */
  async setActiveOrganization(jar, organizationId) {
    const res = await this.authRequest(jar, 'POST', '/api/auth/organization/set-active', {
      organizationId,
    })
    if (!res.ok) {
      throw new Error(
        `Failed to set active organization ${organizationId}: ${formatApiError(res)}`,
      )
    }
  }

  /**
   * Mints an ES256 JWT from Better Auth `/api/auth/token` scoped to the session's active org.
   * @param {Map<string, string>} jar
   * @returns {Promise<string>}
   */
  async mintJwt(jar) {
    const res = await this.authRequest(jar, 'GET', '/api/auth/token')
    if (!res.ok || typeof res.data?.token !== 'string' || !res.data.token) {
      throw new Error(`Failed to mint ES256 JWT from /api/auth/token: ${formatApiError(res)}`)
    }
    return res.data.token
  }

  /**
   * Lists organizations visible to the authenticated Better Auth user.
   * Throws on non-2xx instead of silently returning an empty list.
   * @param {Map<string, string>} jar
   * @returns {Promise<Array<{ id: string, name: string, slug: string }>>}
   */
  async listAuthOrganizations(jar) {
    const res = await this.authRequest(jar, 'GET', '/api/auth/organization/list')
    if (!res.ok) {
      throw new Error(`Failed to list Better Auth organizations: ${formatApiError(res)}`)
    }
    if (Array.isArray(res.data)) return res.data
    if (Array.isArray(res.data?.organizations)) return res.data.organizations
    return []
  }

  /**
   * Explicitly triggers external organization reconciliation on Go dante-api (`GET /v1/orgs`).
   * @param {string} jwt
   */
  async reconcileGoOrganizations(jwt) {
    const res = await this.apiRequest(jwt, 'GET', '/v1/orgs')
    if (!res.ok) {
      throw new Error(`Failed to reconcile organizations with Go dante-api: ${formatApiError(res)}`)
    }
    return res.data
  }

  /**
   * Idempotently ensures a Better Auth organization exists by slug and returns its ID.
   * @param {Map<string, string>} jar
   * @param {{ name: string, slug: string }} orgSpec
   * @returns {Promise<{ id: string, name: string, slug: string, created: boolean }>}
   */
  async ensureOrganization(jar, orgSpec) {
    const existingList = await this.listAuthOrganizations(jar)
    const found = existingList.find((o) => o.slug === orgSpec.slug)
    if (found?.id) {
      return {
        id: String(found.id),
        name: String(found.name),
        slug: String(found.slug),
        created: false,
      }
    }

    const createRes = await this.authRequest(jar, 'POST', '/api/auth/organization/create', {
      name: orgSpec.name,
      slug: orgSpec.slug,
    })
    if (createRes.ok && createRes.data?.id) {
      return {
        id: String(createRes.data.id),
        name: String(createRes.data.name || orgSpec.name),
        slug: String(createRes.data.slug || orgSpec.slug),
        created: true,
      }
    }

    // Handle race / already-exists by re-listing once
    if (createRes.status === 400 || createRes.status === 409) {
      const retryList = await this.listAuthOrganizations(jar)
      const retryFound = retryList.find((o) => o.slug === orgSpec.slug)
      if (retryFound?.id) {
        return {
          id: String(retryFound.id),
          name: String(retryFound.name),
          slug: String(retryFound.slug),
          created: false,
        }
      }
    }

    throw new Error(
      `Failed to create organization "${orgSpec.slug}": ${formatApiError(createRes)}`,
    )
  }

  /**
   * Idempotently ensures a Better Auth organization member is invited & accepted,
   * automatically verifying synthetic `@studio.local` dev accounts in local Postgres
   * if Better Auth enforces `requireEmailVerificationOnInvitation: true`, and verifies
   * membership in Go dante-api. Never silently swallows HTTP errors.
   *
   * @param {Map<string, string>} ownerJar
   * @param {Map<string, string>} memberJar
   * @param {string} orgId
   * @param {{ userId: string, email: string, name: string, role: string }} member
   * @param {string} ownerJwt
   */
  async ensureOrganizationMember(ownerJar, memberJar, orgId, member, ownerJwt) {
    const fullOrg = await this.authRequest(
      ownerJar,
      'GET',
      `/api/auth/organization/get-full-organization?organizationId=${encodeURIComponent(orgId)}`,
    )
    if (!fullOrg.ok) {
      throw new Error(
        `Failed to load organization ${orgId} members from dante-auth: ${formatApiError(fullOrg)}`,
      )
    }

    const existingMembers = Array.isArray(fullOrg.data?.members) ? fullOrg.data.members : []
    const alreadyInAuth = existingMembers.some(
      (m) => m.userId === member.userId || m.user?.email === member.email,
    )

    let addedToAuth = false
    if (!alreadyInAuth) {
      const inviteRes = await this.authRequest(
        ownerJar,
        'POST',
        '/api/auth/organization/invite-member',
        {
          email: member.email,
          role: member.role === 'owner' ? 'admin' : member.role,
          organizationId: orgId,
          resend: true,
        },
      )
      const invitationId = inviteRes.data?.id || inviteRes.data?.invitation?.id
      if (!inviteRes.ok || !invitationId) {
        throw new Error(
          `Failed to invite ${member.email} into org ${orgId}: ${formatApiError(inviteRes)}`,
        )
      }

      let acceptRes = await this.authRequest(
        memberJar,
        'POST',
        '/api/auth/organization/accept-invitation',
        { invitationId },
      )

      // Better Auth enforces requireEmailVerificationOnInvitation: true. For local
      // synthetic @studio.local dev accounts, mark emailVerified in local Postgres and retry once.
      if (acceptRes.status === 403) {
        const verified = await this.verifyLocalEmailImpl(member.email)
        if (!verified) {
          throw new Error(
            `Invitation acceptance for ${member.email} requires email verification (${formatApiError(acceptRes)}), and local Postgres auto-verification was unavailable. Pass --database-url or run via docker compose.`,
          )
        }
        // Re-sign-in / refresh session so Better Auth loads the updated emailVerified flag cleanly
        acceptRes = await this.authRequest(
          memberJar,
          'POST',
          '/api/auth/organization/accept-invitation',
          { invitationId },
        )
      }

      if (!acceptRes.ok) {
        throw new Error(
          `Failed to accept org invitation for ${member.email} in org ${orgId}: ${formatApiError(acceptRes)}`,
        )
      }
      addedToAuth = true
    }

    // Verify Go dante-api membership (Better Auth's member.added webhook auto-expands seat_limit
    // on Go when accept-invitation succeeds; check Go /v1/orgs/{orgId}/members and upsert if missing).
    const goMembersRes = await this.apiRequest(
      ownerJwt,
      'GET',
      `/v1/orgs/${encodeURIComponent(orgId)}/members`,
    )
    if (!goMembersRes.ok) {
      throw new Error(
        `Failed to list Go dante-api members for org ${orgId}: ${formatApiError(goMembersRes)}`,
      )
    }
    const goMembers = Array.isArray(goMembersRes.data?.members) ? goMembersRes.data.members : []
    const inGo = goMembers.some(
      (m) => m.user_id === member.userId || String(m.email || '').toLowerCase() === member.email.toLowerCase(),
    )
    if (!inGo) {
      const upsertRes = await this.apiRequest(
        ownerJwt,
        'POST',
        `/v1/orgs/${encodeURIComponent(orgId)}/members`,
        {
          user_id: member.userId,
          email: member.email,
          display_name: member.name,
          role: member.role,
        },
      )
      if (!upsertRes.ok) {
        throw new Error(
          `Failed to sync member ${member.email} into Go dante-api org ${orgId}: ${formatApiError(upsertRes)}`,
        )
      }
    }

    return { addedToAuth }
  }

  /**
   * Idempotently ensures a Better Auth Team exists inside an organization and assigns members.
   * Throws on any non-2xx error instead of silently returning an empty team ID.
   * @param {Map<string, string>} ownerJar
   * @param {string} orgId
   * @param {string} teamName
   * @param {string[]} memberUserIds
   */
  async ensureTeam(ownerJar, orgId, teamName, memberUserIds) {
    const listRes = await this.authRequest(
      ownerJar,
      'GET',
      `/api/auth/organization/list-teams?organizationId=${encodeURIComponent(orgId)}`,
    )
    if (!listRes.ok) {
      throw new Error(`Failed to list teams for org ${orgId}: ${formatApiError(listRes)}`)
    }
    const existingTeams = Array.isArray(listRes.data)
      ? listRes.data
      : Array.isArray(listRes.data?.teams)
        ? listRes.data.teams
        : []

    let team = existingTeams.find((t) => t.name === teamName)
    let created = false

    if (!team?.id) {
      const createRes = await this.authRequest(
        ownerJar,
        'POST',
        '/api/auth/organization/create-team',
        {
          name: teamName,
          organizationId: orgId,
        },
      )
      if (!createRes.ok || !createRes.data?.id) {
        throw new Error(
          `Failed to create team "${teamName}" in org ${orgId}: ${formatApiError(createRes)}`,
        )
      }
      team = createRes.data
      created = true
    }

    for (const userId of memberUserIds) {
      const addRes = await this.authRequest(
        ownerJar,
        'POST',
        '/api/auth/organization/add-team-member',
        {
          teamId: team.id,
          organizationId: orgId,
          userId,
        },
      )
      if (!addRes.ok) {
        throw new Error(
          `Failed to add user ${userId} to team "${teamName}" in org ${orgId}: ${formatApiError(addRes)}`,
        )
      }
    }

    return { id: String(team.id), name: teamName, created }
  }

  /**
   * Idempotently ensures Channel Brand Kits exist in Go dante-api for the given organization.
   * @param {string} jwt
   * @param {string} orgId
   * @param {Array<Record<string, unknown>>} desiredKits
   */
  async ensureBrandKits(jwt, orgId, desiredKits) {
    const listRes = await this.apiRequest(
      jwt,
      'GET',
      `/v1/orgs/${encodeURIComponent(orgId)}/brand-kits`,
    )
    if (!listRes.ok) {
      throw new Error(
        `Failed to list brand kits for org ${orgId}: ${formatApiError(listRes)}`,
      )
    }
    const existing = Array.isArray(listRes.data?.brand_kits)
      ? listRes.data.brand_kits
      : Array.isArray(listRes.data)
        ? listRes.data
        : []
    const existingNames = new Set(existing.map((k) => String(k.name || '').toLowerCase()))

    const results = []
    for (const kit of desiredKits) {
      const key = String(kit.name || '').toLowerCase()
      if (existingNames.has(key)) {
        const match = existing.find((k) => String(k.name || '').toLowerCase() === key)
        results.push({
          id: String(match?.id || ''),
          name: String(kit.name),
          channelHandle: String(match?.channel_handle || kit.channel_handle || ''),
          primaryColorHex: String(match?.primary_color_hex || kit.primary_color_hex || ''),
          accentColorHex: String(match?.accent_color_hex || kit.accent_color_hex || ''),
          created: false,
        })
        continue
      }
      const createRes = await this.apiRequest(
        jwt,
        'POST',
        `/v1/orgs/${encodeURIComponent(orgId)}/brand-kits`,
        kit,
      )
      if (!createRes.ok) {
        throw new Error(
          `Failed to create brand kit "${kit.name}": ${formatApiError(createRes)}`,
        )
      }
      results.push({
        id: String(createRes.data?.id || ''),
        name: String(kit.name),
        channelHandle: String(kit.channel_handle || ''),
        primaryColorHex: String(kit.primary_color_hex || ''),
        accentColorHex: String(kit.accent_color_hex || ''),
        created: true,
      })
    }
    return results
  }

  /**
   * Idempotently pushes synced Studio scripts via POST /v1/sync.
   * @param {string} jwt
   * @param {Array<Record<string, unknown>>} scripts
   */
  async pushScripts(jwt, scripts) {
    const nowIso = new Date().toISOString()
    const records = scripts.map((script) => ({
      id: String(script.id),
      kind: 'script',
      payload: script,
      updatedAt: nowIso,
      deviceId: 'dante-dev-seed-cli',
    }))

    const res = await this.apiRequest(jwt, 'POST', '/v1/sync', { records })
    if (!res.ok) {
      throw new Error(`Failed to sync scripts (POST /v1/sync): ${formatApiError(res)}`)
    }
    return {
      savedCount: Array.isArray(res.data?.savedIDs) ? res.data.savedIDs.length : scripts.length,
      nextRevisionSeq: Number(res.data?.nextRevisionSeq || 0),
    }
  }

  /**
   * Idempotently ensures client approval links exist (creating 1 open + 1 SHA-256 locked).
   * Pass `freshReviews: true` to mint fresh clickable capability links on re-runs.
   * Throws on non-2xx list, create, comment, or approve_lock responses.
   * @param {string} jwt
   * @param {Array<any>} reviewSpecs
   * @param {{ freshReviews?: boolean }} [opts]
   */
  async ensureReviews(jwt, reviewSpecs, opts = {}) {
    const existingRes = await this.apiRequest(jwt, 'GET', '/v1/reviews')
    if (!existingRes.ok) {
      throw new Error(`Failed to list existing reviews: ${formatApiError(existingRes)}`)
    }
    const existingReviews = Array.isArray(existingRes.data?.reviews)
      ? existingRes.data.reviews
      : []

    const results = []
    for (const spec of reviewSpecs) {
      const existing = opts.freshReviews
        ? null
        : existingReviews.find(
            (r) =>
              r.scriptId === spec.revision.scriptId &&
              r.title === spec.revision.title &&
              r.revoked === false,
          )
      if (existing) {
        results.push({
          key: spec.key,
          id: String(existing.id),
          scriptId: spec.revision.scriptId,
          title: spec.revision.title,
          locked: Boolean(existing.locked),
          url: null, // Raw capability token is one-time only and never returned on list
          created: false,
        })
        continue
      }

      const createRes = await this.apiRequest(jwt, 'POST', '/v1/reviews', {
        revision: spec.revision,
      })
      if (!createRes.ok || !createRes.data?.token) {
        throw new Error(
          `Failed to create review "${spec.revision.title}": ${formatApiError(createRes)}`,
        )
      }

      const token = String(createRes.data.token)
      const revisionHash = String(createRes.data.revisionHash || '')

      if (spec.initialComment) {
        const commentRes = await this.apiRequest(
          null,
          'POST',
          `/v1/reviews/${encodeURIComponent(token)}`,
          {
            action: 'comment',
            authorName: spec.initialComment.authorName,
            paragraphIndex: spec.initialComment.paragraphIndex,
            body: spec.initialComment.body,
          },
        )
        if (!commentRes.ok) {
          throw new Error(
            `Failed to post initial client comment on review "${spec.revision.title}": ${formatApiError(commentRes)}`,
          )
        }
      }

      let locked = false
      if (spec.shouldLock && spec.approver) {
        const lockRes = await this.apiRequest(
          null,
          'POST',
          `/v1/reviews/${encodeURIComponent(token)}`,
          {
            action: 'approve_lock',
            reviewerName: spec.approver.authorName,
            reviewerEmail: spec.approver.authorEmail,
            expectedRevisionHash: revisionHash,
          },
        )
        if (!lockRes.ok || !lockRes.data?.locked) {
          throw new Error(
            `Failed to SHA-256 approve_lock review "${spec.revision.title}": ${formatApiError(lockRes)}`,
          )
        }
        locked = true
      }

      results.push({
        key: spec.key,
        id: String(createRes.data.id || ''),
        scriptId: spec.revision.scriptId,
        title: spec.revision.title,
        locked,
        url: `${this.webOrigin}/review/${token}`,
        created: true,
      })
    }

    return results
  }

  /**
   * Creates a fresh ephemeral Zero-Drift Editor Handoff Pack (POST /v1/handoff).
   * @param {string} jwt
   * @param {Record<string, unknown>} packSpec
   */
  async createHandoffPack(jwt, packSpec) {
    const res = await this.apiRequest(jwt, 'POST', '/v1/handoff', packSpec)
    if (!res.ok || !res.data?.token) {
      throw new Error(`Failed to create editor handoff pack: ${formatApiError(res)}`)
    }
    return {
      id: String(res.data.id || ''),
      scriptTitle: String(packSpec.scriptTitle || ''),
      url: `${this.webOrigin}/handoff/${res.data.token}`,
      fileCount: Array.isArray(packSpec.inlineFiles) ? packSpec.inlineFiles.length : 0,
      files: Array.isArray(packSpec.inlineFiles)
        ? packSpec.inlineFiles.map((f) => String(f.filename || ''))
        : [],
    }
  }

  /**
   * Idempotently ensures the local dev org-scoped automation API key exists.
   * Checks `GET /api/auth/api-key/list` first so re-runs do not create duplicates.
   * @param {Map<string, string>} ownerJar
   * @param {string} orgId
   */
  async ensureOrgApiKey(ownerJar, orgId) {
    const keyName = 'Local Dev Automation Key'
    const listRes = await this.authRequest(ownerJar, 'GET', '/api/auth/api-key/list')
    if (!listRes.ok) {
      throw new Error(`Failed to list existing API keys: ${formatApiError(listRes)}`)
    }
    const existingKeys = Array.isArray(listRes.data)
      ? listRes.data
      : Array.isArray(listRes.data?.apiKeys)
        ? listRes.data.apiKeys
        : []

    const match = existingKeys.find((k) => {
      if (!k || k.name !== keyName || k.enabled === false) return false
      const keyOrgId = k.metadata?._danteOrgScoped?.orgId ?? k.metadata?.org_id
      return !keyOrgId || keyOrgId === orgId
    })
    if (match?.id) {
      const existingScopes =
        match.metadata?._danteOrgScoped?.scopes ?? match.metadata?.scopes
      return {
        id: String(match.id),
        prefix: String(match.start || match.prefix || 'dante_'),
        key: '',
        scopes: Array.isArray(existingScopes)
          ? existingScopes
          : ['scripts:read', 'director:control'],
        created: false,
      }
    }

    const res = await this.authRequest(ownerJar, 'POST', '/api/auth/api-key/create-org-scoped', {
      organizationId: orgId,
      name: keyName,
      scopes: ['scripts:read', 'director:control'],
    })
    if (!res.ok) {
      throw new Error(`Failed to create org-scoped API key: ${formatApiError(res)}`)
    }
    return {
      id: String(res.data?.id || ''),
      prefix: String(res.data?.prefix || 'dante_'),
      key: typeof res.data?.key === 'string' ? res.data.key : '',
      scopes: Array.isArray(res.data?.scopes) ? res.data.scopes : ['scripts:read', 'director:control'],
      created: true,
    }
  }

  /**
   * Creates a fresh ephemeral Remote Director Room (POST /v1/director/rooms).
   * @param {string} jwt
   * @param {{ scriptId: string, scriptTitle: string, initialText: string }} roomSpec
   */
  async createDirectorRoom(jwt, roomSpec) {
    const res = await this.apiRequest(jwt, 'POST', '/v1/director/rooms', roomSpec)
    if (!res.ok || !res.data?.roomId) {
      throw new Error(`Failed to create Remote Director room: ${formatApiError(res)}`)
    }
    return {
      roomId: String(res.data.roomId),
      pin: String(res.data.pin || ''),
      url: `${this.webOrigin}/director/${res.data.roomId}`,
    }
  }
}
