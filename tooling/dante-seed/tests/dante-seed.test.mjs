// SPDX-License-Identifier: Apache-2.0
import assert from 'node:assert/strict'
import { execFile } from 'node:child_process'
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { createServer } from 'node:http'
import { tmpdir } from 'node:os'
import { resolve } from 'node:path'
import test from 'node:test'
import { fileURLToPath } from 'node:url'
import { promisify } from 'node:util'

import { parseCliArgs } from '../src/cliArgs.mjs'
import { DanteSeedClient, mergeSetCookies } from '../src/client.mjs'
import {
  clearManagedViteProcess,
  loadLastWorkspaceSnapshot,
  loadManagedViteProcess,
  redactWorkspaceReport,
  saveLastWorkspaceSnapshot,
  saveManagedViteProcess,
} from '../src/devState.mjs'
import {
  formatDevDoctorNote,
  openUrlInBrowser,
  readServiceLogs,
  runDevDoctor,
  validateSafeLoopbackBrowserUrl,
} from '../src/devTools.mjs'
import { formatSeedSummaryNote, formatStackStatusNote } from '../src/prompts.mjs'
import {
  assertAllOriginsSafe,
  assertOriginResolvesToLoopback,
  redactCapabilityUrl,
  redactToken,
  validateLoopbackDatabaseUrl,
  validateLoopbackOrigin,
} from '../src/safety.mjs'
import { runWorkspaceSeed } from '../src/seeder.mjs'
import {
  ensureLocalWebDevVars,
  pickAvailablePort,
  stopLocalViteServer,
  waitForEndpoint,
} from '../src/stack.mjs'

const execFileAsync = promisify(execFile)
const BIN_PATH = resolve(fileURLToPath(new URL('../bin/dante-seed.mjs', import.meta.url)))
const BOOTSTRAP_PATH = resolve(fileURLToPath(new URL('../bin/bootstrap.mjs', import.meta.url)))
const CANONICAL_ROLES = new Set(['owner', 'admin', 'creator', 'editor'])

test('safety guard accepts strict loopback origins only', () => {
  for (const good of [
    'http://127.0.0.1:4173',
    'http://localhost:9898',
    'http://[::1]:9899',
    'https://127.0.0.1:8443',
    'http://127.0.0.2:9898',
  ]) {
    const res = validateLoopbackOrigin(good, 'test')
    assert.equal(res.ok, true, `expected ${good} to pass, got ${JSON.stringify(res)}`)
  }
})

test('safety guard fails closed on production, trailing-dot, port-0, IPv6-mapped, LAN, metadata, credential, and path-smuggled URLs', () => {
  const forbidden = [
    'https://creators.usedante.app',
    'https://api.usedante.app',
    'https://auth.usedante.app',
    'https://usedante.app',
    'https://usedante.app.',
    'https://127.0.0.1.usedante.app',
    'http://127.0.0.1.nip.io:9898',
    'http://sub.localhost:9898',
    'http://localhost.:9898',
    'http://localhost..:9898',
    'http://127.0.0.1:0',
    'http://0.0.0.0:9898',
    'http://[::]:9898',
    'http://[::ffff:127.0.0.1]:9898',
    'http://[::ffff:7f00:1]:9898',
    'http://[::ffff:169.254.169.254]:9898',
    'https://example.com',
    'http://192.168.1.10:9898',
    'http://10.0.0.1:9898',
    'http://169.254.169.254',
    'http://admin:secret@127.0.0.1:9898',
    'http://127.0.0.1:9898/v1/orgs',
    'http://127.0.0.1:9898/?evil=1',
    'http://127.0.0.1:9898/#frag',
    'file:///etc/passwd',
    'javascript:alert(1)',
    'http://127.0.0.1:9898\r\nX-Injected: 1',
    '',
  ]

  for (const bad of forbidden) {
    const res = validateLoopbackOrigin(bad, 'target')
    assert.equal(res.ok, false, `expected ${bad} to be rejected`)
  }

  assert.throws(
    () =>
      assertAllOriginsSafe({
        webOrigin: 'https://creators.usedante.app',
        authOrigin: 'http://127.0.0.1:9899',
        apiOrigin: 'http://127.0.0.1:9898',
      }),
    /SAFETY BLOCK/,
  )

  // Defense-in-depth: direct DanteSeedClient instantiation rejects non-loopback origins & DB URLs
  assert.throws(
    () =>
      new DanteSeedClient({
        webOrigin: 'http://127.0.0.1:4173',
        authOrigin: 'https://auth.usedante.app',
        apiOrigin: 'http://127.0.0.1:9898',
      }),
    /SAFETY BLOCK/,
  )
  assert.throws(
    () =>
      new DanteSeedClient({
        webOrigin: 'http://127.0.0.1:4173',
        authOrigin: 'http://127.0.0.1:9899',
        apiOrigin: 'http://127.0.0.1:9898',
        databaseUrl: 'postgres://dante:pass@prod-db.internal:5432/dante',
      }),
    /SAFETY BLOCK/,
  )
  assert.equal(
    validateLoopbackDatabaseUrl('postgres://dante:pass@127.0.0.1:5434/dante_cloud').ok,
    true,
  )
})

test('DNS rebinding guard rejects localhost resolving to non-loopback IP', async () => {
  await assert.doesNotReject(() =>
    assertOriginResolvesToLoopback('http://localhost:9898', async () => [
      { address: '127.0.0.1' },
      { address: '::1' },
    ]),
  )

  await assert.rejects(
    () =>
      assertOriginResolvesToLoopback('http://localhost:9898', async () => [
        { address: '169.254.169.254' },
      ]),
    /SAFETY BLOCK/,
  )
})

test('redactToken, redactCapabilityUrl, and mergeSetCookies behave safely', () => {
  assert.equal(redactToken(''), '(none)')
  assert.equal(redactToken('shortkey'), '***REDACTED***')
  assert.equal(redactToken('dante_1234567890abcdef'), 'dante_12…cdef')
  assert.equal(
    redactCapabilityUrl('http://127.0.0.1:4173/review/superSecretCapabilityToken12345'),
    'http://127.0.0.1:4173/review/superSec…2345',
  )

  // mergeSetCookies must delete on exact Max-Age=0, NOT on Max-Age=01 or value containing max-age=0
  const jar = new Map()
  const makeResp = (cookies) => ({
    headers: {
      getSetCookie: () => cookies,
      get: () => null,
    },
  })
  mergeSetCookies(
    /** @type {any} */ (
      makeResp([
        'session=abc_max-age=0_value; Path=/; Max-Age=01; HttpOnly',
        'temp=123; Path=/; Max-Age=3600',
      ])
    ),
    jar,
  )
  assert.equal(jar.get('session'), 'abc_max-age=0_value')
  assert.equal(jar.get('temp'), '123')

  mergeSetCookies(/** @type {any} */ (makeResp(['temp=gone; Path=/; Max-Age=0'])), jar)
  assert.equal(jar.has('temp'), false)
  assert.equal(jar.has('session'), true)
})

test('CLI arg parser enforces password policy on both --password and DANTE_SEED_PASSWORD and allows leading-dash passwords', () => {
  const parsed = parseCliArgs(['--yes', '--preset', 'solo', '--dry-run'])
  assert.equal(parsed.yes, true)
  assert.equal(parsed.preset, 'solo')
  assert.equal(parsed.dryRun, true)
  assert.equal(parsed.showSecrets, true, 'terminal mode defaults to printing full local dev credentials & links')
  assert.equal(parsed.freshReviews, false)
  assert.ok(parsed.modules.includes('scripts'))
  assert.ok(!parsed.modules.includes('teams'))

  const redactedTerm = parseCliArgs(['--yes', '--redact-secrets', '--fresh-reviews'])
  assert.equal(redactedTerm.showSecrets, false)
  assert.equal(redactedTerm.freshReviews, true)

  const dashPass = parseCliArgs(['--password', '-DashStartPass2026!'])
  assert.equal(dashPass.password, '-DashStartPass2026!')

  const jsonMode = parseCliArgs(['--json', '--modules=reviews,handoff'])
  assert.equal(jsonMode.json, true)
  assert.equal(jsonMode.yes, true)
  assert.equal(jsonMode.showSecrets, false, '--json mode defaults to redacted secrets')
  assert.deepEqual(jsonMode.modules, ['users', 'orgs', 'reviews', 'handoff'])

  const jsonRevealed = parseCliArgs(['--json', '--show-secrets'])
  assert.equal(jsonRevealed.showSecrets, true)

  const actionParsed = parseCliArgs([
    '--action',
    'express',
    '--build',
    '--open',
    '--service',
    'dante-api',
    '--suite',
    'seed-cli',
    '--yes',
  ])
  assert.equal(actionParsed.action, 'express')
  assert.equal(actionParsed.build, true)
  assert.equal(actionParsed.openBrowser, true)
  assert.equal(actionParsed.service, 'dante-api')
  assert.equal(actionParsed.suite, 'seed-cli')

  assert.throws(() => parseCliArgs(['--action', 'deploy-prod']), /Invalid --action/)
  assert.throws(() => parseCliArgs(['--preset', 'enterprise']), /Invalid --preset/)
  assert.throws(() => parseCliArgs(['--password', 'short']), /at least 12 characters/)
  assert.throws(
    () => parseCliArgs([], { DANTE_SEED_PASSWORD: 'too-short' }),
    /at least 12 characters/,
  )
  assert.throws(() => parseCliArgs(['--unknown-flag']), /Unknown flag/)
})

test('dry-run mode validates safety and returns plan without executing network calls', async () => {
  const report = await runWorkspaceSeed({
    preset: 'agency',
    modules: ['users', 'orgs', 'teams', 'brandKits', 'scripts', 'reviews', 'handoff', 'director'],
    webOrigin: 'http://127.0.0.1:4173',
    authOrigin: 'http://127.0.0.1:9899',
    apiOrigin: 'http://127.0.0.1:9898',
    password: 'DanteDevStudio!2026',
    dryRun: true,
    showSecrets: false,
    fetchImpl: async () => {
      throw new Error('Network call must not occur during --dry-run')
    },
  })

  assert.equal(report.dryRun, true)
  assert.equal(report.planned.users.length, 3)
  assert.equal(report.planned.orgs.length, 2)
  assert.equal(report.planned.scripts.length, 3)
  assert.equal(report.planned.reviews.length, 2)
  assert.equal(report.planned.handoffFiles.length, 5)
})

test('health check rejects 3xx redirect on backend /readyz', async () => {
  const client = new DanteSeedClient({
    webOrigin: 'http://127.0.0.1:4173',
    authOrigin: 'http://127.0.0.1:9899',
    apiOrigin: 'http://127.0.0.1:9898',
    fetchImpl: async (url) => {
      if (String(url).endsWith('/readyz')) {
        return new Response(null, { status: 302, headers: { Location: 'https://evil.example' } })
      }
      return new Response('ok', { status: 200 })
    },
  })
  const health = await client.checkHealth()
  assert.equal(health.auth.healthy, false)
  assert.equal(health.api.healthy, false)
  assert.equal(health.web.healthy, true)
})

/**
 * Hardened in-process loopback stub enforcing real Better Auth & Go dante-api contracts:
 * - Cookie & Bearer auth enforcement on protected endpoints
 * - requireEmailVerificationOnInvitation: true on accept-invitation
 * - Canonical danteRoles validation (owner|admin|creator|editor)
 * - Org membership check on add-team-member
 * - Automatic Go seat-limit expansion on webhook after accept-invitation (seat_limit=1 otherwise)
 * - Strict PublicActionRequest DisallowUnknownFields on /v1/reviews/{token}
 * - /api/auth/api-key/list idempotency
 */
async function startMockStack(overrides = {}) {
  const state = {
    users: new Map(), // email -> { id, name, email, password, emailVerified }
    sessions: new Map(), // token -> user
    orgs: new Map(), // slug -> { id, name, slug, seatLimit, members: Map, goMembers: Map, teams: Map, brandKits: Map }
    invitations: new Map(),
    scripts: new Map(),
    reviews: new Map(),
    handoffs: [],
    apiKeys: [],
    rooms: [],
    revSeq: 0,
    signUpCalls: 0,
    signInCalls: 0,
  }

  const readJson = (req) =>
    new Promise((resolveBody) => {
      const chunks = []
      req.on('data', (c) => chunks.push(c))
      req.on('end', () => {
        const raw = Buffer.concat(chunks).toString('utf8')
        try {
          resolveBody(raw ? JSON.parse(raw) : {})
        } catch {
          resolveBody({})
        }
      })
    })

  const sendJson = (res, status, body, extraHeaders = {}) => {
    res.writeHead(status, { 'Content-Type': 'application/json', ...extraHeaders })
    res.end(JSON.stringify(body))
  }

  const getSessionUser = (req) => {
    const cookie = String(req.headers.cookie || '')
    const m = /better-auth\.session_token=([^;\s]+)/.exec(cookie)
    if (!m?.[1]) return null
    return state.sessions.get(m[1]) ?? null
  }

  const hasBearer = (req) => String(req.headers.authorization || '').startsWith('Bearer eyJ')

  let nextId = 1
  const uid = (prefix) => `${prefix}-${nextId++}`

  const server = createServer(async (req, res) => {
    const url = new URL(req.url ?? '/', 'http://127.0.0.1')
    const p = url.pathname
    const method = req.method ?? 'GET'
    const body = method === 'GET' || method === 'HEAD' ? {} : await readJson(req)

    if (overrides.failPath && p === overrides.failPath) {
      return sendJson(res, overrides.failStatus ?? 500, {
        error: overrides.failError ?? 'injected_failure',
      })
    }

    if (p === '/healthz' || p === '/readyz' || p === '/') {
      return sendJson(res, 200, { status: 'OK' })
    }

    // Better Auth
    if (p === '/api/auth/sign-up/email' && method === 'POST') {
      state.signUpCalls += 1
      if (state.users.has(body.email)) {
        return sendJson(res, 422, { message: 'User already exists' })
      }
      const user = {
        id: uid('usr'),
        name: body.name,
        email: body.email,
        password: body.password,
        emailVerified: false,
      }
      state.users.set(body.email, user)
      const tok = `sess_${user.id}`
      state.sessions.set(tok, user)
      return sendJson(
        res,
        200,
        { user: { id: user.id, name: user.name, email: user.email } },
        { 'Set-Cookie': `better-auth.session_token=${tok}; Path=/; HttpOnly` },
      )
    }

    if (p === '/api/auth/sign-in/email' && method === 'POST') {
      state.signInCalls += 1
      const user = state.users.get(body.email)
      if (!user || user.password !== body.password) {
        return sendJson(res, 401, { message: 'Invalid email or password' })
      }
      const tok = `sess_${user.id}`
      state.sessions.set(tok, user)
      return sendJson(
        res,
        200,
        { user: { id: user.id, name: user.name, email: user.email } },
        { 'Set-Cookie': `better-auth.session_token=${tok}; Path=/; HttpOnly` },
      )
    }

    // Protected Better Auth routes require session cookie
    if (p.startsWith('/api/auth/')) {
      const caller = getSessionUser(req)
      if (!caller) return sendJson(res, 401, { message: 'Unauthorized' })

      if (p === '/api/auth/organization/list' && method === 'GET') {
        return sendJson(
          res,
          200,
          Array.from(state.orgs.values()).map((o) => ({ id: o.id, name: o.name, slug: o.slug })),
        )
      }

      if (p === '/api/auth/organization/create' && method === 'POST') {
        if (state.orgs.has(body.slug)) {
          return sendJson(res, 409, { message: 'Org slug exists' })
        }
        const org = {
          id: uid('org'),
          name: body.name,
          slug: body.slug,
          seatLimit: 1,
          members: new Map([
            [caller.id, { userId: caller.id, role: 'owner', user: { email: caller.email } }],
          ]),
          goMembers: new Map([
            [caller.id, { user_id: caller.id, email: caller.email, role: 'owner' }],
          ]),
          teams: new Map(),
          brandKits: new Map(),
        }
        state.orgs.set(body.slug, org)
        return sendJson(res, 200, { id: org.id, name: org.name, slug: org.slug })
      }

      if (p === '/api/auth/organization/set-active' && method === 'POST') {
        return sendJson(res, 200, { activeOrganizationId: body.organizationId })
      }

      if (p === '/api/auth/token' && method === 'GET') {
        return sendJson(res, 200, { token: 'eyJhbGciOiJFUzI1NiJ9.mock_payload.mock_sig' })
      }

      if (p === '/api/auth/organization/get-full-organization' && method === 'GET') {
        const orgId = url.searchParams.get('organizationId')
        const org = Array.from(state.orgs.values()).find((o) => o.id === orgId)
        return sendJson(res, 200, {
          id: org?.id ?? orgId,
          members: org ? Array.from(org.members.values()) : [],
        })
      }

      if (p === '/api/auth/organization/invite-member' && method === 'POST') {
        if (!CANONICAL_ROLES.has(body.role)) {
          return sendJson(res, 400, { message: `Invalid Dante role "${body.role}"` })
        }
        const id = uid('inv')
        state.invitations.set(id, { id, ...body })
        return sendJson(res, 200, { id })
      }

      if (p === '/api/auth/organization/accept-invitation' && method === 'POST') {
        if (!caller.emailVerified) {
          return sendJson(res, 403, {
            code: 'EMAIL_VERIFICATION_REQUIRED_BEFORE_ACCEPTING_OR_REJECTING_INVITATION',
            message: 'Email verification is required before accepting an invitation',
          })
        }
        const inv = state.invitations.get(body.invitationId)
        if (!inv) return sendJson(res, 404, { message: 'Invitation not found' })
        const org = Array.from(state.orgs.values()).find((o) => o.id === inv.organizationId)
        if (org) {
          org.members.set(caller.id, {
            userId: caller.id,
            role: inv.role,
            user: { email: caller.email },
          })
          // Simulate Better Auth member.added webhook auto-expanding seat_limit in Go dante-api
          org.goMembers.set(caller.id, {
            user_id: caller.id,
            email: caller.email,
            role: inv.role,
          })
          if (org.goMembers.size > org.seatLimit) {
            org.seatLimit = org.goMembers.size
          }
        }
        return sendJson(res, 200, { ok: true })
      }

      if (p === '/api/auth/organization/list-teams' && method === 'GET') {
        const orgId = url.searchParams.get('organizationId')
        const org = Array.from(state.orgs.values()).find((o) => o.id === orgId)
        return sendJson(res, 200, org ? Array.from(org.teams.values()) : [])
      }

      if (p === '/api/auth/organization/create-team' && method === 'POST') {
        const org = Array.from(state.orgs.values()).find((o) => o.id === body.organizationId)
        const team = { id: uid('team'), name: body.name, members: new Set() }
        org?.teams.set(team.name, team)
        return sendJson(res, 200, { id: team.id, name: team.name })
      }

      if (p === '/api/auth/organization/add-team-member' && method === 'POST') {
        const org = Array.from(state.orgs.values()).find((o) =>
          Array.from(o.teams.values()).some((t) => t.id === body.teamId),
        )
        if (!org || !org.members.has(body.userId)) {
          return sendJson(res, 400, {
            code: 'USER_IS_NOT_A_MEMBER_OF_THE_ORGANIZATION',
            message: 'User is not a member of the organization',
          })
        }
        return sendJson(res, 200, { ok: true })
      }

      if (p === '/api/auth/api-key/list' && method === 'GET') {
        return sendJson(res, 200, { apiKeys: state.apiKeys })
      }

      if (p === '/api/auth/api-key/create-org-scoped' && method === 'POST') {
        const key = {
          id: uid('key'),
          name: body.name,
          prefix: 'dante_',
          start: 'dante_mock',
          enabled: true,
          key: `dante_localtest_${uid('secret')}`,
          scopes: body.scopes,
          metadata: { org_id: body.organizationId, scopes: body.scopes },
        }
        state.apiKeys.push(key)
        return sendJson(res, 201, key)
      }
    }

    // Public Go review action route
    const pubRevMatch = /^\/v1\/reviews\/([^/]+)$/.exec(p)
    if (pubRevMatch && method === 'POST') {
      const review = state.reviews.get(pubRevMatch[1])
      if (!review) return sendJson(res, 404, { error: 'review not found' })
      if ('authorEmail' in body) {
        return sendJson(res, 400, { error: 'unknown field "authorEmail"' })
      }
      if (body.action === 'comment') {
        review.comments.push(body)
        return sendJson(res, 201, { ok: true })
      }
      if (body.action === 'approve_lock') {
        if (body.expectedRevisionHash !== review.revisionHash || !body.reviewerEmail) {
          return sendJson(res, 409, { error: 'revision hash mismatch or missing reviewerEmail' })
        }
        review.locked = true
        return sendJson(res, 200, { ok: true, locked: true, certificateId: uid('cert') })
      }
      return sendJson(res, 400, { error: 'invalid action' })
    }

    // All other /v1/* Go endpoints require Bearer JWT
    if (p.startsWith('/v1/') && !hasBearer(req)) {
      return sendJson(res, 401, { error: 'missing_bearer_token' })
    }

    if (p === '/v1/orgs' && method === 'GET') {
      return sendJson(res, 200, { orgs: [] })
    }

    const memberMatch = /^\/v1\/orgs\/([^/]+)\/members$/.exec(p)
    if (memberMatch) {
      const org = Array.from(state.orgs.values()).find((o) => o.id === memberMatch[1])
      if (method === 'GET') {
        return sendJson(res, 200, { members: org ? Array.from(org.goMembers.values()) : [] })
      }
      if (method === 'POST') {
        if (!CANONICAL_ROLES.has(body.role)) {
          return sendJson(res, 400, { error: 'invalid role' })
        }
        if (org && !org.goMembers.has(body.user_id) && org.goMembers.size >= org.seatLimit) {
          return sendJson(res, 409, { error: 'organization seat limit reached' })
        }
        org?.goMembers.set(body.user_id, body)
        return sendJson(res, 200, { ok: true })
      }
    }

    const kitMatch = /^\/v1\/orgs\/([^/]+)\/brand-kits$/.exec(p)
    if (kitMatch) {
      const org = Array.from(state.orgs.values()).find((o) => o.id === kitMatch[1])
      if (method === 'GET') {
        return sendJson(res, 200, {
          brand_kits: org ? Array.from(org.brandKits.values()) : [],
        })
      }
      if (method === 'POST') {
        const kit = { id: uid('kit'), ...body }
        org?.brandKits.set(kit.name, kit)
        return sendJson(res, 201, kit)
      }
    }

    if (p === '/v1/sync' && method === 'POST') {
      const savedIDs = []
      for (const rec of body.records ?? []) {
        state.revSeq += 1
        state.scripts.set(rec.id, rec)
        savedIDs.push(rec.id)
      }
      return sendJson(res, 200, { savedIDs, serverWinners: [], nextRevisionSeq: state.revSeq })
    }

    if (p === '/v1/reviews' && method === 'GET') {
      return sendJson(res, 200, {
        reviews: Array.from(state.reviews.values()).map((r) => ({
          id: r.id,
          scriptId: r.revision.scriptId,
          title: r.revision.title,
          locked: r.locked,
          revoked: false,
        })),
      })
    }

    if (p === '/v1/reviews' && method === 'POST') {
      const token = uid('revtok_secret_value')
      const review = {
        id: uid('rev'),
        token,
        revision: body.revision,
        revisionHash: `sha256_${token}`,
        locked: false,
        comments: [],
      }
      state.reviews.set(token, review)
      return sendJson(res, 201, {
        id: review.id,
        token: review.token,
        revisionHash: review.revisionHash,
        lockStatus: 'unlocked',
      })
    }

    if (p === '/v1/handoff' && method === 'POST') {
      const pack = { id: uid('ho'), token: uid('hotok_secret_value'), files: body.inlineFiles ?? [] }
      state.handoffs.push(pack)
      return sendJson(res, 201, { id: pack.id, token: pack.token })
    }

    if (p === '/v1/director/rooms' && method === 'POST') {
      const room = { roomId: uid('room'), pin: '654321' }
      state.rooms.push(room)
      return sendJson(res, 201, room)
    }

    return sendJson(res, 404, { error: `Unhandled ${method} ${p}` })
  })

  await new Promise((resolveListen) => server.listen(0, '127.0.0.1', resolveListen))
  const addr = server.address()
  const port = typeof addr === 'object' && addr ? addr.port : 0
  const origin = `http://127.0.0.1:${port}`
  return {
    origin,
    state,
    verifyEmail: async (email) => {
      const u = state.users.get(email)
      if (!u) return false
      u.emailVerified = true
      return true
    },
    close: () => new Promise((r) => server.close(r)),
  }
}

test('full workspace seed + idempotent re-run + secret redaction against strict mock stack', async () => {
  const mock = await startMockStack()
  try {
    const allModules = [
      'users',
      'orgs',
      'teams',
      'brandKits',
      'scripts',
      'reviews',
      'handoff',
      'apiKey',
      'director',
    ]

    // Run 1 with showSecrets: false (default redacted mode)
    const run1 = await runWorkspaceSeed({
      preset: 'full',
      modules: allModules,
      webOrigin: mock.origin,
      authOrigin: mock.origin,
      apiOrigin: mock.origin,
      password: 'DanteDevStudio!2026',
      dryRun: false,
      showSecrets: false,
      verifyLocalEmailImpl: mock.verifyEmail,
    })

    assert.equal(run1.dryRun, false)
    assert.equal(run1.secretsRedacted, true)
    assert.equal(run1.credentials.users.length, 3)
    assert.equal(run1.credentials.users.filter((u) => u.created).length, 3)
    assert.equal(run1.credentials.users.find((u) => u.email === 'sam.editor@studio.local')?.role, 'editor')
    assert.equal(run1.orgs.length, 2)
    assert.equal(run1.scripts?.savedCount, 3)
    assert.equal(run1.reviews.length, 2)
    assert.equal(run1.reviews.find((r) => r.key === 'locked')?.locked, true)
    assert.equal(run1.reviews.find((r) => r.key === 'pending')?.locked, false)
    assert.equal(run1.handoff?.fileCount, 5)
    assert.equal(run1.apiKey?.created, true)

    // Verify strict secret redaction in report AND formatted summary note
    const noteRedacted = formatSeedSummaryNote(run1)
    assert.ok(!JSON.stringify(run1).includes('DanteDevStudio!2026'), 'raw password must be redacted')
    assert.ok(!JSON.stringify(run1).includes('654321'), 'raw room PIN must be redacted')
    assert.ok(!JSON.stringify(run1).includes('dante_localtest_'), 'raw API key must be redacted')
    assert.ok(!JSON.stringify(run1).includes('revtok_secret_value'), 'raw review token must be redacted')
    assert.ok(!JSON.stringify(run1).includes('hotok_secret_value'), 'raw handoff token must be redacted')
    assert.ok(!noteRedacted.includes('654321'), 'summary note must redact PIN')
    assert.ok(!noteRedacted.includes('DanteDevStudio!2026'), 'summary note must redact password')
    assert.ok(noteRedacted.includes('65••••'))

    const signUpsAfterRun1 = mock.state.signUpCalls

    // Run 2 (idempotent re-run with showSecrets: true)
    const run2 = await runWorkspaceSeed({
      preset: 'full',
      modules: allModules,
      webOrigin: mock.origin,
      authOrigin: mock.origin,
      apiOrigin: mock.origin,
      password: 'DanteDevStudio!2026',
      dryRun: false,
      showSecrets: true,
      verifyLocalEmailImpl: mock.verifyEmail,
    })

    // Zero new sign-ups on re-run (sign-in-first avoids /sign-up/email rate limit!)
    assert.equal(mock.state.signUpCalls, signUpsAfterRun1)
    assert.equal(run2.credentials.users.filter((u) => u.created).length, 0)
    assert.equal(run2.orgs.filter((o) => o.created).length, 0)
    assert.equal(run2.reviews.filter((r) => r.created).length, 0)
    assert.equal(run2.apiKey?.created, false)
    assert.equal(mock.state.users.size, 3)
    assert.equal(mock.state.orgs.size, 2)
    assert.equal(mock.state.reviews.size, 2)
    assert.equal(mock.state.apiKeys.length, 1, 'org API key must be idempotent')
    for (const org of run2.orgs) {
      assert.equal(org.teams.filter((t) => t.created).length, 0, 'teams must be idempotent')
      assert.equal(org.brandKits.filter((k) => k.created).length, 0, 'brand kits must be idempotent')
    }
    // Ephemeral resources create 1 fresh record per run
    assert.equal(mock.state.handoffs.length, 2)
    assert.equal(mock.state.rooms.length, 2)

    // With showSecrets: true, full links, accounts, teams, brand kits, scripts, password, PIN & handoff files are printed
    const noteRevealed = formatSeedSummaryNote(run2)
    assert.ok(noteRevealed.includes('DanteDevStudio!2026'))
    assert.ok(noteRevealed.includes('654321'))
    assert.ok(noteRevealed.includes('hotok_secret_value'))
    assert.ok(noteRevealed.includes('/app/reset-password'))
    assert.ok(noteRevealed.includes('/api/auth/jwks'))
    assert.ok(noteRevealed.includes('Studio Owner & Host'))
    assert.ok(noteRevealed.includes('@PlaybookStudio'))
    assert.ok(noteRevealed.includes('flagship-launch-23976.fcpxml'))
    assert.ok(noteRevealed.includes('Zero-Drift NLE Pipeline'))
    assert.ok(noteRevealed.includes('ws://127.0.0.1:'))

    // Run 3 with freshReviews: true mints fresh clickable review links
    const run3 = await runWorkspaceSeed({
      preset: 'full',
      modules: ['users', 'orgs', 'reviews'],
      webOrigin: mock.origin,
      authOrigin: mock.origin,
      apiOrigin: mock.origin,
      password: 'DanteDevStudio!2026',
      dryRun: false,
      showSecrets: true,
      freshReviews: true,
      verifyLocalEmailImpl: mock.verifyEmail,
    })
    assert.equal(run3.reviews.filter((r) => r.created).length, 2)
    assert.equal(run3.urls.reviews.length, 2)
    assert.ok(formatSeedSummaryNote(run3).includes('/review/revtok_secret_value'))
  } finally {
    await mock.close()
  }
})

test('HTTP errors on auth/org/team/review endpoints fail loudly (zero silent swallowing)', async () => {
  const mock = await startMockStack({
    failPath: '/api/auth/organization/list-teams',
    failStatus: 500,
    failError: 'teams_db_down',
  })
  try {
    await assert.rejects(
      () =>
        runWorkspaceSeed({
          preset: 'full',
          modules: ['users', 'orgs', 'teams'],
          webOrigin: mock.origin,
          authOrigin: mock.origin,
          apiOrigin: mock.origin,
          password: 'DanteDevStudio!2026',
          dryRun: false,
          showSecrets: false,
          verifyLocalEmailImpl: mock.verifyEmail,
        }),
      /Failed to list teams.*HTTP 500.*teams_db_down/,
    )
  } finally {
    await mock.close()
  }
})

test('CLI subprocess blocks production domain, returns clean JSON on invalid flags, and supports --json --dry-run', async () => {
  let blockedErr = null
  try {
    await execFileAsync(process.execPath, [
      BIN_PATH,
      '--yes',
      '--web-origin',
      'https://creators.usedante.app',
    ])
  } catch (err) {
    blockedErr = err
  }
  assert.ok(blockedErr, 'expected non-zero exit when targeting production host')
  assert.match(String(blockedErr.stdout) + String(blockedErr.stderr), /SAFETY BLOCK/)

  // Invalid flag in --json mode must return structured JSON error + exit 1 (no raw stack trace)
  let invalidFlagErr = null
  try {
    await execFileAsync(process.execPath, [BIN_PATH, '--json', '--preset', 'invalid'])
  } catch (err) {
    invalidFlagErr = err
  }
  assert.ok(invalidFlagErr, 'expected non-zero exit on invalid preset')
  const errPayload = JSON.parse(String(invalidFlagErr.stderr).trim())
  assert.equal(errPayload.ok, false)
  assert.match(errPayload.error, /Invalid --preset/)

  const { stdout } = await execFileAsync(process.execPath, [
    BOOTSTRAP_PATH,
    '--json',
    '--dry-run',
    '--preset',
    'solo',
  ])
  const parsed = JSON.parse(stdout)
  assert.equal(parsed.dryRun, true)
  assert.equal(parsed.preset, 'solo')
  assert.equal(parsed.planned.users.length, 1)

  // Non-interactive `--action reset` without `--confirm-reset` MUST fail closed
  let resetErr = null
  try {
    await execFileAsync(process.execPath, [BOOTSTRAP_PATH, '--json', '--action', 'reset'])
  } catch (err) {
    resetErr = err
  }
  assert.ok(resetErr, 'expected non-interactive reset without --confirm-reset to fail closed')
  const resetPayload = JSON.parse(String(resetErr.stderr).trim())
  assert.equal(resetPayload.ok, false)
  assert.match(resetPayload.error, /--confirm-reset/)
})

test('stack helpers pick free local port, preserve unrelated web/.dev.vars keys, fail fast on early exit, and format stack status', async () => {
  const picked = await pickAvailablePort([5432, 5434, 5435], async (port) => port === 5434)
  assert.equal(picked, 5434)

  const tmpRepo = mkdtempSync(resolve(tmpdir(), 'dante-seed-stack-'))
  try {
    mkdirSync(resolve(tmpRepo, 'web'), { recursive: true })
    const devVarsPath = resolve(tmpRepo, 'web', '.dev.vars')

    // Pre-populate unrelated developer secrets, comments, and a prefix-colliding stale port
    writeFileSync(
      devVarsPath,
      [
        '# Local developer secrets — must NEVER be wiped',
        'GEMINI_API_KEY=local-gemini-test-key',
        '# DANTE_AUTH_ORIGIN=http://127.0.0.1:9899',
        'DANTE_AUTH_ORIGIN=http://127.0.0.1:98990',
        'RESEND_API_KEY=local-resend-test-key',
        '',
      ].join('\n'),
      'utf8',
    )

    const res1 = ensureLocalWebDevVars(
      {
        webOrigin: 'http://127.0.0.1:4173',
        authOrigin: 'http://127.0.0.1:9899',
        apiOrigin: 'http://127.0.0.1:9898',
      },
      tmpRepo,
    )
    assert.equal(res1.updated, true)
    const content = readFileSync(res1.path, 'utf8')
    assert.match(content, /^# Local developer secrets — must NEVER be wiped$/m)
    assert.match(content, /^GEMINI_API_KEY=local-gemini-test-key$/m)
    assert.match(content, /^RESEND_API_KEY=local-resend-test-key$/m)
    assert.match(content, /^DANTE_AUTH_ORIGIN=http:\/\/127\.0\.0\.1:9899$/m)
    assert.match(content, /^DANTE_GO_API_ORIGIN=http:\/\/127\.0\.0\.1:9898$/m)
    assert.ok(!content.includes(':98990'), 'stale colliding origin must be replaced')

    // Second call is idempotent
    const res2 = ensureLocalWebDevVars(
      {
        webOrigin: 'http://127.0.0.1:4173',
        authOrigin: 'http://127.0.0.1:9899',
        apiOrigin: 'http://127.0.0.1:9898',
      },
      tmpRepo,
    )
    assert.equal(res2.updated, false)

    // Rejects non-loopback origins before touching disk
    assert.throws(
      () =>
        ensureLocalWebDevVars(
          {
            webOrigin: 'http://127.0.0.1:4173',
            authOrigin: 'https://auth.usedante.app',
            apiOrigin: 'http://127.0.0.1:9898',
          },
          tmpRepo,
        ),
      /SAFETY BLOCK/,
    )
  } finally {
    rmSync(tmpRepo, { recursive: true, force: true })
  }

  let attempts = 0
  await waitForEndpoint('http://127.0.0.1:9898/readyz', {
    timeoutMs: 3000,
    intervalMs: 10,
    fetchImpl: async () => {
      attempts += 1
      return new Response('ok', { status: attempts >= 2 ? 200 : 503 })
    },
  })
  assert.equal(attempts, 2)

  // Fail fast when spawned process exits early
  await assert.rejects(
    () =>
      waitForEndpoint('http://127.0.0.1:4173/', {
        timeoutMs: 10_000,
        intervalMs: 10,
        getAbortError: () => 'Vite dev server exited early (code=1)',
      }),
    /exited early/,
  )

  const statusNote = formatStackStatusNote({
    origins: {
      webOrigin: 'http://127.0.0.1:4173',
      authOrigin: 'http://127.0.0.1:9899',
      apiOrigin: 'http://127.0.0.1:9898',
    },
    health: {
      web: { healthy: true },
      auth: { healthy: true },
      api: { healthy: false },
    },
    docker: {
      dockerAvailable: true,
      services: [{ service: 'postgres', state: 'running', health: 'healthy' }],
    },
  })
  assert.ok(statusNote.includes('[READY]'))
  assert.ok(statusNote.includes('[OFFLINE]'))
  assert.ok(statusNote.includes('postgres: running (healthy)'))
})

test('devState cache, safe browser launcher, Dev Doctor & log reader work safely', async () => {
  const tmpState = mkdtempSync(resolve(tmpdir(), 'dante-dev-state-test-'))
  try {
    // 1. Snapshot save/load round-trip
    assert.equal(loadLastWorkspaceSnapshot(tmpState), null)
    saveLastWorkspaceSnapshot({ urls: { studioApp: 'http://127.0.0.1:4173/app' } }, tmpState)
    const loaded = loadLastWorkspaceSnapshot(tmpState)
    assert.equal(loaded?.report?.urls?.studioApp, 'http://127.0.0.1:4173/app')

    // 2. Managed Vite PID save/load/clear + Vite log tail reading
    const viteLogPath = resolve(tmpState, 'vite.log')
    writeFileSync(viteLogPath, 'line 1\nline 2\nline 3\n', 'utf8')
    saveManagedViteProcess(
      4173,
      { pid: 424242, logPath: viteLogPath, origin: 'http://127.0.0.1:4173' },
      tmpState,
    )
    const loadedVite = loadManagedViteProcess(4173, tmpState)
    assert.equal(loadedVite?.pid, 424242)

    const logs = await readServiceLogs({
      service: 'vite',
      webOrigin: 'http://127.0.0.1:4173',
      tailLines: 10,
      stateDir: tmpState,
    })
    assert.ok(logs.lines.includes('line 3'))

    clearManagedViteProcess(4173, tmpState)
    assert.equal(loadManagedViteProcess(4173, tmpState), null)

    // 2b. pid === 1 MUST be rejected to prevent POSIX kill(-1) broadcast
    saveManagedViteProcess(4173, { pid: 1, logPath: viteLogPath, origin: 'http://127.0.0.1:4173' }, tmpState)
    assert.equal(loadManagedViteProcess(4173, tmpState), null)

    // 2c. stopLocalViteServer MUST NOT kill an unrelated recycled Node PID
    saveManagedViteProcess(4173, { pid: 55555, logPath: viteLogPath, origin: 'http://127.0.0.1:4173' }, tmpState)
    let killedPids = []
    const unrelatedRes = await stopLocalViteServer(
      {
        webOrigin: 'http://127.0.0.1:4173',
        authOrigin: 'http://127.0.0.1:9899',
        apiOrigin: 'http://127.0.0.1:9898',
      },
      {
        stateDir: tmpState,
        platform: 'darwin',
        execFileImpl: async () => ({ stdout: 'node /tmp/unrelated-editor-lsp.js\n', stderr: '' }),
        killImpl: (pid) => {
          killedPids.push(pid)
        },
      },
    )
    assert.equal(unrelatedRes.stopped, false)
    assert.deepEqual(killedPids, [])
    assert.equal(loadManagedViteProcess(4173, tmpState), null, 'stale PID file must be cleared')

    // 2d. stopLocalViteServer DOES stop a genuine Dante Vite process
    saveManagedViteProcess(4173, { pid: 66666, logPath: viteLogPath, origin: 'http://127.0.0.1:4173' }, tmpState)
    const viteRes = await stopLocalViteServer(
      {
        webOrigin: 'http://127.0.0.1:4173',
        authOrigin: 'http://127.0.0.1:9899',
        apiOrigin: 'http://127.0.0.1:9898',
      },
      {
        stateDir: tmpState,
        platform: 'darwin',
        execFileImpl: async () => ({
          stdout: 'node /repo/web/node_modules/.bin/vite dev --host 127.0.0.1 --port 4173 --strictPort\n',
          stderr: '',
        }),
        killImpl: (pid) => {
          killedPids.push(pid)
        },
      },
    )
    assert.equal(viteRes.stopped, true)
    assert.deepEqual(killedPids, [-66666])

    // 2e. redactWorkspaceReport masks password, PIN, API key, and capability URLs for --json/--redact-secrets --action links
    const redactedSnap = redactWorkspaceReport({
      secretsRedacted: false,
      credentials: { devPasswordDisplay: 'DanteDevStudio!2026', users: [] },
      reviews: [{ id: 'r1', url: 'http://127.0.0.1:4173/review/superSecretReviewToken12345' }],
      handoff: { id: 'h1', url: 'http://127.0.0.1:4173/handoff/superSecretHandoffToken12345' },
      director: { roomId: 'room1', pinDisplay: '654321', url: 'http://127.0.0.1:4173/director/room1' },
      apiKey: { id: 'k1', keyDisplay: 'dante_rawsecretkey_1234567890' },
      urls: {
        reviews: [{ id: 'r1', url: 'http://127.0.0.1:4173/review/superSecretReviewToken12345' }],
        handoff: 'http://127.0.0.1:4173/handoff/superSecretHandoffToken12345',
      },
    })
    const serialized = JSON.stringify(redactedSnap)
    assert.equal(redactedSnap.secretsRedacted, true)
    assert.ok(!serialized.includes('DanteDevStudio!2026'))
    assert.ok(!serialized.includes('654321'))
    assert.ok(!serialized.includes('dante_rawsecretkey_1234567890'))
    assert.ok(!serialized.includes('superSecretReviewToken12345'))
    assert.ok(!serialized.includes('superSecretHandoffToken12345'))
    assert.equal(redactedSnap.director.pinDisplay, '65••••')

    await assert.rejects(
      () =>
        readServiceLogs({
          service: /** @type {any} */ ('rm -rf /'),
          webOrigin: 'http://127.0.0.1:4173',
        }),
      /Unknown log service/,
    )
  } finally {
    rmSync(tmpState, { recursive: true, force: true })
  }

  // 3. Browser URL guard allows loopback only and rejects production / injection URLs
  assert.equal(validateSafeLoopbackBrowserUrl('http://127.0.0.1:4173/app/studio').ok, true)
  for (const badUrl of [
    'https://creators.usedante.app/app',
    'http://user:pass@127.0.0.1:4173/app',
    'javascript:alert(1)',
    'file:///etc/passwd',
    'http://127.0.0.1:4173/app\nmalicious',
  ]) {
    assert.equal(validateSafeLoopbackBrowserUrl(badUrl).ok, false, `must block ${badUrl}`)
  }

  let launchedCmd = ''
  let launchedArgs = []
  const opened = await openUrlInBrowser('http://127.0.0.1:4173/app', {
    platform: 'darwin',
    execFileImpl: async (cmd, args) => {
      launchedCmd = cmd
      launchedArgs = args
      return { stdout: '', stderr: '' }
    },
  })
  assert.equal(opened.opened, true)
  assert.equal(launchedCmd, 'open')
  assert.deepEqual(launchedArgs, ['http://127.0.0.1:4173/app'])

  await assert.rejects(
    () => openUrlInBrowser('https://creators.usedante.app/app', { platform: 'darwin' }),
    /SAFETY BLOCK/,
  )

  // 4. Dev Doctor produces structured checks & formatted note
  const doc = await runDevDoctor({
    origins: {
      webOrigin: 'http://127.0.0.1:4173',
      authOrigin: 'http://127.0.0.1:9899',
      apiOrigin: 'http://127.0.0.1:9898',
    },
    execFileImpl: async (cmd) => {
      if (cmd === 'docker') return { stdout: '', stderr: '' }
      if (cmd === 'go') return { stdout: 'go version go1.25.0 darwin/arm64\n', stderr: '' }
      return { stdout: '', stderr: '' }
    },
    portProbeImpl: async () => true,
    fetchImpl: async () => new Response('{"status":"OK"}', { status: 200 }),
  })
  assert.equal(doc.ok, true)
  assert.ok(doc.checks.length >= 7)
  const note = formatDevDoctorNote(doc)
  assert.ok(note.includes('Node.js runtime'))
  assert.ok(note.includes('Docker Engine & Compose'))
})
