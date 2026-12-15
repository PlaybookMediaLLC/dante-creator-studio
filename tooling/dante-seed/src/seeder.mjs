// SPDX-License-Identifier: Apache-2.0
// Orchestrates local workspace seeding across Better Auth & Go dante-api with
// strict fail-closed loopback validation and consistent secret redaction.

import { DanteSeedClient } from './client.mjs'
import { buildSeedFixtures } from './fixtures.mjs'
import { assertAllOriginsSafe, redactCapabilityUrl, redactToken } from './safety.mjs'

/**
 * @typedef {(stage: string, message: string) => void} ProgressCallback
 *
 * @typedef {{
 *   preset: 'full' | 'agency' | 'solo'
 *   modules: string[]
 *   webOrigin: string
 *   authOrigin: string
 *   apiOrigin: string
 *   databaseUrl?: string | null
 *   password: string
 *   dryRun: boolean
 *   showSecrets: boolean
 *   freshReviews?: boolean
 *   fetchImpl?: typeof fetch
 *   dnsLookupImpl?: (hostname: string, opts: { all: true }) => Promise<Array<{ address: string }>>
 *   verifyLocalEmailImpl?: (email: string) => Promise<boolean>
 *   onStageStart?: ProgressCallback
 *   onStageDone?: ProgressCallback
 * }} SeedRunOptions
 */

/**
 * Converts an http(s) origin to its matching ws(s) origin for Director WebSocket links.
 * @param {string} httpOrigin
 * @returns {string}
 */
function toWsOrigin(httpOrigin) {
  return httpOrigin.replace(/^http:/i, 'ws:').replace(/^https:/i, 'wss:')
}

/**
 * Executes the fail-closed local workspace seed workflow.
 * Redacts sensitive fields (dev password, API key, room PIN, one-time capability
 * tokens) inside the returned report whenever `options.showSecrets === false`.
 * @param {SeedRunOptions} options
 */
export async function runWorkspaceSeed(options) {
  const safeOrigins = assertAllOriginsSafe({
    webOrigin: options.webOrigin,
    authOrigin: options.authOrigin,
    apiOrigin: options.apiOrigin,
  })

  const moduleSet = new Set(options.modules)
  const fixtures = buildSeedFixtures(options.preset)

  if (options.dryRun) {
    return {
      dryRun: true,
      preset: options.preset,
      origins: safeOrigins,
      modules: [...moduleSet],
      planned: {
        users: fixtures.users.map((u) => ({ name: u.name, email: u.email, role: u.role, title: u.title })),
        orgs: fixtures.orgs.map((o) => ({
          name: o.name,
          slug: o.slug,
          teams: moduleSet.has('teams') ? o.teams.map((t) => t.name) : [],
          brandKits: moduleSet.has('brandKits') ? o.brandKits.map((k) => k.name) : [],
        })),
        scripts: moduleSet.has('scripts') ? fixtures.scripts.map((s) => s.title) : [],
        reviews: moduleSet.has('reviews')
          ? fixtures.reviews.map((r) => ({ key: r.key, title: r.revision.title, lock: r.shouldLock }))
          : [],
        handoffFiles: moduleSet.has('handoff')
          ? fixtures.handoffPack.inlineFiles.map((f) => f.filename)
          : [],
        apiKey: moduleSet.has('apiKey'),
        directorRoom: moduleSet.has('director'),
      },
    }
  }

  const client = new DanteSeedClient({
    ...safeOrigins,
    databaseUrl: options.databaseUrl ?? null,
    fetchImpl: options.fetchImpl,
    dnsLookupImpl: options.dnsLookupImpl,
    verifyLocalEmailImpl: options.verifyLocalEmailImpl,
  })

  const notifyStart = (stage, msg) => options.onStageStart?.(stage, msg)
  const notifyDone = (stage, msg) => options.onStageDone?.(stage, msg)

  // 1. DNS + Readiness preflight
  notifyStart('health', 'Checking local dante-auth, dante-api, and Vite readiness...')
  const health = await client.checkHealth()
  if (!health.auth.healthy) {
    throw new Error(
      `dante-auth is not ready at ${safeOrigins.authOrigin}/readyz (${health.auth.error || `HTTP ${health.auth.status}`}). Start the local stack first with: docker compose up -d`,
    )
  }
  if (!health.api.healthy) {
    throw new Error(
      `dante-api is not ready at ${safeOrigins.apiOrigin}/readyz (${health.api.error || `HTTP ${health.api.status}`}). Start the local stack first with: docker compose up -d`,
    )
  }
  notifyDone(
    'health',
    `dante-auth (OK), dante-api (OK), Vite web (${health.web.healthy ? 'OK' : 'not started yet — run npm run web:dev'})`,
  )

  // 2. Users (idempotent sign-in first, then sign-up)
  notifyStart('users', `Seeding ${fixtures.users.length} local studio account(s)...`)
  /** @type {Map<string, { key: string, userId: string, email: string, name: string, role: string, title: string, created: boolean, jar: Map<string, string> }>} */
  const usersByKey = new Map()
  for (const spec of fixtures.users) {
    const ensured = await client.ensureUser({
      name: spec.name,
      email: spec.email,
      password: options.password,
    })
    usersByKey.set(spec.key, { ...ensured, key: spec.key, role: spec.role, title: spec.title })
  }
  const owner = usersByKey.get('owner')
  if (!owner) {
    throw new Error('Seed fixture is missing primary owner account.')
  }
  const createdUsers = Array.from(usersByKey.values()).filter((u) => u.created).length
  notifyDone(
    'users',
    `${usersByKey.size} account(s) ready (${createdUsers} created, ${usersByKey.size - createdUsers} existing)`,
  )

  // 3. Organizations, Go Reconciliation, Memberships, Teams & Brand Kits
  notifyStart('orgs', `Seeding ${fixtures.orgs.length} organization(s)...`)
  const seededOrgs = []
  let primaryOrgId = ''
  let primaryOwnerJwt = ''

  for (const orgSpec of fixtures.orgs) {
    const ensuredOrg = await client.ensureOrganization(owner.jar, {
      name: orgSpec.name,
      slug: orgSpec.slug,
    })
    await client.setActiveOrganization(owner.jar, ensuredOrg.id)
    const ownerJwt = await client.mintJwt(owner.jar)

    // Always reconcile the Better Auth org with Go dante-api regardless of selected modules.
    await client.reconcileGoOrganizations(ownerJwt)

    if (!primaryOrgId) {
      primaryOrgId = ensuredOrg.id
      primaryOwnerJwt = ownerJwt
    }

    // Add non-owner studio users as verified org members
    const memberResults = [
      { email: owner.email, name: owner.name, role: owner.role, addedToAuth: false },
    ]
    for (const user of usersByKey.values()) {
      if (user.key === 'owner') continue
      const res = await client.ensureOrganizationMember(
        owner.jar,
        user.jar,
        ensuredOrg.id,
        user,
        ownerJwt,
      )
      memberResults.push({
        email: user.email,
        name: user.name,
        role: user.role,
        addedToAuth: res.addedToAuth,
      })
    }

    // Teams
    const teamResults = []
    if (moduleSet.has('teams')) {
      for (const teamSpec of orgSpec.teams) {
        const memberIds = teamSpec.memberKeys
          .map((k) => usersByKey.get(k)?.userId)
          .filter((id) => typeof id === 'string' && id.length > 0)
        const teamRes = await client.ensureTeam(owner.jar, ensuredOrg.id, teamSpec.name, memberIds)
        teamResults.push({
          ...teamRes,
          memberEmails: teamSpec.memberKeys
            .map((k) => usersByKey.get(k)?.email)
            .filter((email) => typeof email === 'string'),
        })
      }
    }

    // Brand Kits
    const brandKitResults = moduleSet.has('brandKits')
      ? await client.ensureBrandKits(ownerJwt, ensuredOrg.id, orgSpec.brandKits)
      : []

    seededOrgs.push({
      id: ensuredOrg.id,
      name: ensuredOrg.name,
      slug: ensuredOrg.slug,
      created: ensuredOrg.created,
      members: memberResults,
      teams: teamResults,
      brandKits: brandKitResults,
    })
  }
  notifyDone('orgs', `${seededOrgs.length} organization(s) synced with members, teams & brand kits`)

  // Re-activate flagship org for the owner before seeding workspace studio assets
  await client.setActiveOrganization(owner.jar, primaryOrgId)
  primaryOwnerJwt = await client.mintJwt(owner.jar)

  // 4. Synced Studio Scripts (idempotent LWW push)
  let scriptsSummary = null
  if (moduleSet.has('scripts')) {
    notifyStart('scripts', `Syncing ${fixtures.scripts.length} teleprompter script(s) to Go /v1/sync...`)
    const pushed = await client.pushScripts(primaryOwnerJwt, fixtures.scripts)
    scriptsSummary = {
      ...pushed,
      items: fixtures.scripts.map((s) => ({
        id: s.id,
        title: s.title,
        project: s.project,
        targetWpm: s.targetWpm,
        hookCount: s.hooks.length,
        titleVariantCount: s.titleVariants.length,
      })),
    }
    notifyDone(
      'scripts',
      `${scriptsSummary.savedCount} script(s) synced (revisionSeq=${scriptsSummary.nextRevisionSeq})`,
    )
  }

  // 5. Client Approval Links (idempotent by default; --fresh-reviews mints fresh capability URLs)
  let reviewsSummary = []
  if (moduleSet.has('reviews')) {
    notifyStart('reviews', 'Ensuring Client Approval links & SHA-256 Revision Lock...')
    const rawReviews = await client.ensureReviews(primaryOwnerJwt, fixtures.reviews, {
      freshReviews: Boolean(options.freshReviews),
    })
    reviewsSummary = rawReviews.map((r) => ({
      ...r,
      url: r.url ? (options.showSecrets ? r.url : redactCapabilityUrl(r.url)) : null,
    }))
    const createdReviews = reviewsSummary.filter((r) => r.created).length
    notifyDone(
      'reviews',
      `${reviewsSummary.length} approval link(s) ready (${createdReviews} created, ${reviewsSummary.length - createdReviews} existing)`,
    )
  }

  // 6. Zero-Drift Editor Handoff Pack (fresh ephemeral pack per run)
  let handoffSummary = null
  if (moduleSet.has('handoff')) {
    notifyStart('handoff', 'Generating ephemeral Zero-Drift 23.976fps Editor Handoff Pack...')
    const rawHandoff = await client.createHandoffPack(primaryOwnerJwt, fixtures.handoffPack)
    handoffSummary = {
      id: rawHandoff.id,
      scriptTitle: rawHandoff.scriptTitle,
      fileCount: rawHandoff.fileCount,
      files: rawHandoff.files,
      url: options.showSecrets ? rawHandoff.url : redactCapabilityUrl(rawHandoff.url),
    }
    notifyDone('handoff', `Handoff pack ready (${handoffSummary.fileCount} NLE/caption files)`)
  }

  // 7. Org-Scoped Automation API Key (idempotent by name/org)
  let apiKeySummary = null
  if (moduleSet.has('apiKey')) {
    notifyStart('apiKey', 'Ensuring org-scoped automation API key...')
    const ensuredKey = await client.ensureOrgApiKey(owner.jar, primaryOrgId)
    apiKeySummary = {
      id: ensuredKey.id,
      prefix: ensuredKey.prefix,
      scopes: ensuredKey.scopes,
      created: ensuredKey.created,
      keyDisplay: ensuredKey.created
        ? options.showSecrets
          ? ensuredKey.key
          : redactToken(ensuredKey.key)
        : `${ensuredKey.prefix}… (existing — raw key is one-time only)`,
    }
    notifyDone(
      'apiKey',
      ensuredKey.created
        ? `Org API key minted (${apiKeySummary.keyDisplay})`
        : `Org API key already exists (${ensuredKey.prefix}…)`,
    )
  }

  // 8. Live Remote Director Room (fresh ephemeral room per run)
  let directorSummary = null
  if (moduleSet.has('director')) {
    notifyStart('director', 'Opening live Remote Director room...')
    const createdRoom = await client.createDirectorRoom(primaryOwnerJwt, fixtures.directorRoom)
    const pinDisplay = options.showSecrets
      ? createdRoom.pin
      : createdRoom.pin.length >= 2
        ? `${createdRoom.pin.slice(0, 2)}••••`
        : '••••••'
    directorSummary = {
      roomId: createdRoom.roomId,
      scriptTitle: fixtures.directorRoom.scriptTitle,
      pinDisplay,
      url: createdRoom.url,
      wsUrl: `${toWsOrigin(safeOrigins.webOrigin)}/api/v1/director/${createdRoom.roomId}/ws`,
    }
    notifyDone('director', `Director room live (${createdRoom.roomId})`)
  }

  return {
    dryRun: false,
    preset: options.preset,
    secretsRedacted: !options.showSecrets,
    origins: safeOrigins,
    webReachable: health.web.healthy,
    credentials: {
      devPasswordDisplay: options.showSecrets
        ? options.password
        : '(redacted — pass --show-secrets to print)',
      users: Array.from(usersByKey.values()).map((u) => ({
        id: u.userId,
        email: u.email,
        name: u.name,
        title: u.title,
        role: u.role,
        created: u.created,
      })),
    },
    orgs: seededOrgs,
    scripts: scriptsSummary,
    reviews: reviewsSummary,
    handoff: handoffSummary,
    apiKey: apiKeySummary,
    director: directorSummary,
    urls: {
      marketingHome: `${safeOrigins.webOrigin}/`,
      studioApp: `${safeOrigins.webOrigin}/app`,
      scriptsStudio: `${safeOrigins.webOrigin}/app/studio`,
      orgConsole: `${safeOrigins.webOrigin}/app/org`,
      securityNda: `${safeOrigins.webOrigin}/app/security`,
      billing: `${safeOrigins.webOrigin}/app/billing`,
      resetPassword: `${safeOrigins.webOrigin}/app/reset-password`,
      authReadyz: `${safeOrigins.authOrigin}/readyz`,
      authJwks: `${safeOrigins.authOrigin}/api/auth/jwks`,
      apiReadyz: `${safeOrigins.apiOrigin}/readyz`,
      apiVersion: `${safeOrigins.apiOrigin}/version`,
      reviews: reviewsSummary
        .filter((r) => Boolean(r.url))
        .map((r) => ({ key: r.key, id: r.id, title: r.title, locked: r.locked, url: r.url })),
      handoff: handoffSummary?.url ?? null,
      director: directorSummary?.url ?? null,
      directorWs: directorSummary?.wsUrl ?? null,
    },
  }
}
