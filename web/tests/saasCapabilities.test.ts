import { describe, expect, it, vi } from 'vitest'
import {
  D1AIQuotaStore,
  type D1DatabaseLike,
  type D1PreparedStatementLike,
  type D1RunResult,
  InMemoryAIQuotaStore,
  hasUsableGeminiCandidate,
  sanitizeIdempotencyKey,
} from '../src/server/aiQuotaLedger'
import {
  DEFAULT_PUBLISHING_GATES,
  InMemoryApprovalReviewStore,
  computeApprovalRevisionHash,
  handleReviewTokenRequest,
  sha256Hex,
  verifyApprovalRevisionLock,
} from '../src/server/approvalReview'
import {
  DirectorRoomController,
  MAX_IP_FAILURE_BUCKETS,
  handleDirectorRoomRequest,
  registerDirectorRoom,
  sanitizeProducerCue,
} from '../src/server/directorRoomDO'
import { handleGeminiProxyForward, handleGeminiProxyStatus } from '../src/server/geminiProxy'
import { signES256Jwt, verifyES256Jwt } from '../src/server/jwtAuth'

async function generateES256KeyPair() {
  const pair = await crypto.subtle.generateKey(
    { name: 'ECDSA', namedCurve: 'P-256' },
    true,
    ['sign', 'verify'],
  )
  const publicJwk = await crypto.subtle.exportKey('jwk', pair.publicKey)
  return { privateKey: pair.privateKey, publicKey: pair.publicKey, publicJwkJson: JSON.stringify(publicJwk) }
}

describe('ES256 JWT auth & Anti-"AI Casino" atomic idempotent Gemini proxy', () => {
  it('verifies valid ES256 JWTs and rejects expired, tampered, or malformed nbf tokens', async () => {
    const { privateKey, publicKey } = await generateES256KeyPair()
    const now = Math.floor(Date.now() / 1000)

    const validJwt = await signES256Jwt(
      { sub: 'user-1', wid: 'ws-1', tier: 'pro', iss: 'dante-cloud', aud: 'dante-ai', exp: now + 300 },
      privateKey,
    )
    const verified = await verifyES256Jwt(validJwt, publicKey, {
      expectedIssuer: 'dante-cloud',
      expectedAudience: 'dante-ai',
    })
    expect(verified?.sub).toBe('user-1')
    expect(verified?.wid).toBe('ws-1')
    expect(verified?.tier).toBe('pro')

    expect(await verifyES256Jwt(`${validJwt.slice(0, -4)}AAAA`, publicKey)).toBeNull()

    const expiredJwt = await signES256Jwt(
      { sub: 'user-1', wid: 'ws-1', tier: 'pro', exp: now - 120 },
      privateKey,
    )
    expect(await verifyES256Jwt(expiredJwt, publicKey)).toBeNull()

    const malformedNbfJwt = await signES256Jwt(
      { sub: 'user-1', wid: 'ws-1', tier: 'pro', nbf: 'invalid' as unknown as number, exp: now + 300 },
      privateKey,
    )
    expect(await verifyES256Jwt(malformedNbfJwt, publicKey)).toBeNull()
  })

  it('enforces atomic quota reservation, blocks replay abuse (409), releases failed runs (0 charged), and fails closed without DB', async () => {
    const { privateKey, publicJwkJson } = await generateES256KeyPair()
    const now = Math.floor(Date.now() / 1000)
    const jwt = await signES256Jwt(
      { sub: 'creator-1', wid: 'ws-agency', tier: 'pro', exp: now + 600 },
      privateKey,
    )
    const store = new InMemoryAIQuotaStore()
    const env = {
      GEMINI_API_KEY: 'AIzaSyTestFakeKey1234567890abcdef',
      DANTE_JWT_PUBLIC_JWK: publicJwkJson,
    }

    // 0. Fail closed (503) in JWT mode if no quotaStore/D1 is bound
    const noDbReq = new Request('https://creators.usedante.app/api/v1/ai/generate', {
      method: 'POST',
      headers: { Authorization: `Bearer ${jwt}`, 'Content-Type': 'application/json' },
      body: JSON.stringify({ model: 'gemini-4-hydrogen', request: { contents: [] } }),
    })
    const noDbRes = await handleGeminiProxyForward(noDbReq, 'generate', { env })
    expect(noDbRes.status).toBe(503)

    const usableFetch = vi.fn(async () =>
      new Response(
        JSON.stringify({
          candidates: [{ finishReason: 'STOP', content: { parts: [{ text: 'Tight hook.' }] } }],
        }),
        { status: 200, headers: { 'Content-Type': 'application/json' } },
      ),
    )

    // 1. First request succeeds -> commits 1 unit
    const req1 = new Request('https://creators.usedante.app/api/v1/ai/generate', {
      method: 'POST',
      headers: {
        Authorization: `Bearer ${jwt}`,
        'Content-Type': 'application/json',
        'X-Idempotency-Key': 'req-idemp-0001',
      },
      body: JSON.stringify({ model: 'gemini-4-hydrogen', request: { contents: [] } }),
    })
    const res1 = await handleGeminiProxyForward(req1, 'generate', {
      env,
      quotaStore: store,
      fetchImpl: usableFetch,
    })
    expect(res1.status).toBe(200)
    expect(res1.headers.get('X-Dante-Quota-Charged')).toBe('1')
    expect(res1.headers.get('X-Dante-Quota-Remaining')).toBe('299')

    // 2. Replaying the same X-Idempotency-Key for another call is rejected with 409 (prevents free-replay bypass)
    const reqReplay = new Request('https://creators.usedante.app/api/v1/ai/generate', {
      method: 'POST',
      headers: {
        Authorization: `Bearer ${jwt}`,
        'Content-Type': 'application/json',
        'X-Idempotency-Key': 'req-idemp-0001',
      },
      body: JSON.stringify({ model: 'gemini-4-hydrogen', request: { contents: [{ text: 'new prompt' }] } }),
    })
    const resReplay = await handleGeminiProxyForward(reqReplay, 'generate', {
      env,
      quotaStore: store,
      fetchImpl: usableFetch,
    })
    expect(resReplay.status).toBe(409)
    expect(resReplay.headers.get('X-Dante-Quota-Charged')).toBe('0')

    // 3. Upstream 503 failure -> releases reservation (0 units charged)
    const failingFetch = vi.fn(async () => new Response('upstream error', { status: 503 }))
    const req503 = new Request('https://creators.usedante.app/api/v1/ai/generate', {
      method: 'POST',
      headers: {
        Authorization: `Bearer ${jwt}`,
        'Content-Type': 'application/json',
        'X-Idempotency-Key': 'req-idemp-503',
      },
      body: JSON.stringify({ model: 'gemini-4-hydrogen', request: { contents: [] } }),
    })
    const res503 = await handleGeminiProxyForward(req503, 'generate', {
      env,
      quotaStore: store,
      fetchImpl: failingFetch,
    })
    expect(res503.status).toBe(503)
    expect(res503.headers.get('X-Dante-Quota-Charged')).toBe('0')
    expect(res503.headers.get('X-Dante-Quota-Remaining')).toBe('299')

    // 4. Safety-blocked / empty candidates 200 -> releases reservation (0 units charged)
    const blockedFetch = vi.fn(async () =>
      new Response(JSON.stringify({ candidates: [{ finishReason: 'SAFETY', content: { parts: [] } }] }), {
        status: 200,
      }),
    )
    const reqBlocked = new Request('https://creators.usedante.app/api/v1/ai/generate', {
      method: 'POST',
      headers: {
        Authorization: `Bearer ${jwt}`,
        'Content-Type': 'application/json',
        'X-Idempotency-Key': 'req-idemp-blocked',
      },
      body: JSON.stringify({ model: 'gemini-4-hydrogen', request: { contents: [] } }),
    })
    const resBlocked = await handleGeminiProxyForward(reqBlocked, 'generate', {
      env,
      quotaStore: store,
      fetchImpl: blockedFetch,
    })
    expect(resBlocked.status).toBe(200)
    expect(resBlocked.headers.get('X-Dante-Quota-Charged')).toBe('0')
    expect(resBlocked.headers.get('X-Dante-Quota-Remaining')).toBe('299')

    // 5. Retrying the released key now cleanly reserves and charges 1 unit (never unlocks free unlimited runs!)
    const reqRetryReleased = new Request('https://creators.usedante.app/api/v1/ai/generate', {
      method: 'POST',
      headers: {
        Authorization: `Bearer ${jwt}`,
        'Content-Type': 'application/json',
        'X-Idempotency-Key': 'req-idemp-blocked',
      },
      body: JSON.stringify({ model: 'gemini-4-hydrogen', request: { contents: [] } }),
    })
    const resRetryReleased = await handleGeminiProxyForward(reqRetryReleased, 'generate', {
      env,
      quotaStore: store,
      fetchImpl: usableFetch,
    })
    expect(resRetryReleased.status).toBe(200)
    expect(resRetryReleased.headers.get('X-Dante-Quota-Charged')).toBe('1')
    expect(resRetryReleased.headers.get('X-Dante-Quota-Remaining')).toBe('298')

    // 6. Status reports exact remaining quota (298/300)
    const statusReq = new Request('https://creators.usedante.app/api/v1/ai/status', {
      headers: { Authorization: `Bearer ${jwt}` },
    })
    const statusRes = await handleGeminiProxyStatus(statusReq, env, { quotaStore: store })
    expect(statusRes.status).toBe(200)
    const statusJson = (await statusRes.json()) as {
      quota: { generate: { used: number; remaining: number } }
    }
    expect(statusJson.quota.generate.used).toBe(2)
    expect(statusJson.quota.generate.remaining).toBe(298)
  })

  it('gates Studio Pro 4K models to studio/enterprise tiers and validates helpers', async () => {
    const { privateKey, publicJwkJson } = await generateES256KeyPair()
    const now = Math.floor(Date.now() / 1000)
    const proJwt = await signES256Jwt(
      { sub: 'u1', wid: 'w1', tier: 'pro', exp: now + 300 },
      privateKey,
    )
    const env = {
      GEMINI_API_KEY: 'AIzaSyTestFakeKey1234567890abcdef',
      DANTE_JWT_PUBLIC_JWK: publicJwkJson,
    }
    const req = new Request('https://creators.usedante.app/api/v1/ai/image', {
      method: 'POST',
      headers: { Authorization: `Bearer ${proJwt}`, 'Content-Type': 'application/json' },
      body: JSON.stringify({ model: 'gemini-3-pro-image', request: { contents: [] } }),
    })
    const res = await handleGeminiProxyForward(req, 'image', { env, quotaStore: new InMemoryAIQuotaStore() })
    expect(res.status).toBe(403)
    expect(res.headers.get('X-Dante-Quota-Charged')).toBe('0')

    expect(sanitizeIdempotencyKey('short')).toBeNull()
    expect(sanitizeIdempotencyKey('valid-key-123456')).toBe('valid-key-123456')
    expect(hasUsableGeminiCandidate(new TextEncoder().encode('{"candidates":[]}'))).toBe(false)
  })

  it('prevents concurrent duplicate Idempotency-Key double-spend and distinct-key quota overshoot in D1AIQuotaStore and InMemoryAIQuotaStore (P0-2)', async () => {
    interface LedgerRow {
      workspace_id: string
      kind: string
      idempotency_key: string
      user_id: string
      model_id: string
      request_hash: string
      state: string
      units_charged: number
      http_status: number
      billing_period: string
      created_at: number
    }

    const createMockD1 = (options?: { omitMeta?: boolean }): D1DatabaseLike => {
      const rows = new Map<string, LedgerRow>()
      const keyOf = (ws: string, kind: string, idemp: string) => `${ws}::${kind}::${idemp}`
      const yieldTick = () => new Promise<void>((resolve) => setTimeout(resolve, 0))

      const buildStmt = (query: string, bound: unknown[] = []): D1PreparedStatementLike => ({
        bind(...values: unknown[]) {
          return buildStmt(query, values)
        },
        async first<T = Record<string, unknown>>(): Promise<T | null> {
          await yieldTick()
          if (query.includes('SUM(units_charged)')) {
            const [workspaceId, billingPeriod, kind] = bound as [string, string, string]
            let total = 0
            for (const row of rows.values()) {
              if (
                row.workspace_id === workspaceId &&
                row.billing_period === billingPeriod &&
                row.kind === kind &&
                (row.state === 'pending' || row.state === 'committed')
              ) {
                total += row.units_charged
              }
            }
            return { total } as T
          }
          if (query.includes('FROM ai_usage_ledger')) {
            const [workspaceId, kind, idempKey] = bound as [string, string, string]
            const found = rows.get(keyOf(workspaceId, kind, idempKey))
            return found ? ({ ...found } as unknown as T) : null
          }
          return null
        },
        async run(): Promise<D1RunResult> {
          await yieldTick()
          if (query.startsWith('DELETE FROM ai_usage_ledger')) {
            const [workspaceId, kind, idempKey] = bound as [string, string, string]
            const k = keyOf(workspaceId, kind, idempKey)
            const cur = rows.get(k)
            let changes = 0
            if (cur && cur.state === 'released') {
              rows.delete(k)
              changes = 1
            }
            return options?.omitMeta ? { success: true } : { success: true, meta: { changes } }
          }
          if (query.startsWith('INSERT OR IGNORE INTO ai_usage_ledger')) {
            const [
              workspaceId,
              kind,
              idempKey,
              userId,
              modelId,
              requestHash,
              billingPeriod,
              createdAt,
              sumWs,
              sumPeriod,
              sumKind,
              limitUnits,
            ] = bound as [
              string,
              string,
              string,
              string,
              string,
              string,
              string,
              number,
              string,
              string,
              string,
              number,
            ]
            let activeTotal = 0
            for (const row of rows.values()) {
              if (
                row.workspace_id === sumWs &&
                row.billing_period === sumPeriod &&
                row.kind === sumKind &&
                (row.state === 'pending' || row.state === 'committed')
              ) {
                activeTotal += row.units_charged
              }
            }
            const k = keyOf(workspaceId, kind, idempKey)
            let changes = 0
            if (activeTotal < limitUnits && !rows.has(k)) {
              rows.set(k, {
                workspace_id: workspaceId,
                kind,
                idempotency_key: idempKey,
                user_id: userId,
                model_id: modelId,
                request_hash: requestHash,
                state: 'pending',
                units_charged: 1,
                http_status: 0,
                billing_period: billingPeriod,
                created_at: createdAt,
              })
              changes = 1
            }
            return options?.omitMeta ? { success: true } : { success: true, meta: { changes } }
          }
          if (query.startsWith('UPDATE ai_usage_ledger')) {
            const [state, unitsCharged, httpStatus, workspaceId, kind, idempKey] = bound as [
              string,
              number,
              number,
              string,
              string,
              string,
            ]
            const k = keyOf(workspaceId, kind, idempKey)
            const cur = rows.get(k)
            let changes = 0
            if (cur && cur.state === 'pending') {
              rows.set(k, {
                ...cur,
                state,
                units_charged: unitsCharged,
                http_status: httpStatus,
              })
              changes = 1
            }
            return options?.omitMeta ? { success: true } : { success: true, meta: { changes } }
          }
          return options?.omitMeta ? { success: true } : { success: true, meta: { changes: 0 } }
        },
      })

      return {
        prepare(query: string) {
          return buildStmt(query)
        },
      }
    }

    // (a) Concurrent duplicate Idempotency-Key reserveUnit on D1 (real meta.changes), D1 (legacy omitMeta), & InMemory
    for (const store of [
      new D1AIQuotaStore(createMockD1()),
      new D1AIQuotaStore(createMockD1({ omitMeta: true })),
      new InMemoryAIQuotaStore(),
    ]) {
      const outcomes = await Promise.all(
        Array.from({ length: 8 }, () =>
          store.reserveUnit(
            {
              workspaceId: 'ws-race-dup',
              kind: 'generate',
              idempotencyKey: 'same-idemp-key-0001',
              userId: 'usr-1',
              modelId: 'gemini-4-hydrogen',
              requestHash: 'hash-identical',
              billingPeriod: '2026-12',
              createdAt: 1_797_148_800,
            },
            10,
          ),
        ),
      )

      const reserved = outcomes.filter((o) => o.status === 'reserved')
      const conflicts = outcomes.filter((o) => o.status === 'duplicate_conflict')
      expect(reserved).toHaveLength(1)
      expect(conflicts).toHaveLength(7)
      expect(await store.sumActiveUnits('ws-race-dup', '2026-12', 'generate')).toBe(1)

      // Commit the winning reservation; subsequent duplicate returns duplicate_conflict
      await store.settleReservation('ws-race-dup', 'generate', 'same-idemp-key-0001', {
        state: 'committed',
        unitsCharged: 1,
        httpStatus: 200,
      })
      const afterCommit = await store.reserveUnit(
        {
          workspaceId: 'ws-race-dup',
          kind: 'generate',
          idempotencyKey: 'same-idemp-key-0001',
          userId: 'usr-1',
          modelId: 'gemini-4-hydrogen',
          requestHash: 'hash-identical',
          billingPeriod: '2026-12',
          createdAt: 1_797_148_801,
        },
        10,
      )
      expect(afterCommit.status).toBe('duplicate_conflict')
    }

    // (b) Concurrent distinct-key reserveUnit at limit - 1 NEVER exceeds limit
    for (const store of [new InMemoryAIQuotaStore(), new D1AIQuotaStore(createMockD1())]) {
      const limit = 3
      // Consume limit - 1 = 2 units first
      for (let i = 0; i < limit - 1; i += 1) {
        const seed = await store.reserveUnit(
          {
            workspaceId: 'ws-race-limit',
            kind: 'image',
            idempotencyKey: `seed-key-000${i}`,
            userId: 'usr-1',
            modelId: 'gemini-3-pro-image',
            requestHash: `hash-seed-${i}`,
            billingPeriod: '2026-12',
            createdAt: 1_797_148_800 + i,
          },
          limit,
        )
        expect(seed.status).toBe('reserved')
      }

      // Now fire 8 concurrent distinct-key reservations at limit - 1
      const burst = await Promise.all(
        Array.from({ length: 8 }, (_, idx) =>
          store.reserveUnit(
            {
              workspaceId: 'ws-race-limit',
              kind: 'image',
              idempotencyKey: `burst-key-000${idx}`,
              userId: 'usr-1',
              modelId: 'gemini-3-pro-image',
              requestHash: `hash-burst-${idx}`,
              billingPeriod: '2026-12',
              createdAt: 1_797_148_900 + idx,
            },
            limit,
          ),
        ),
      )

      expect(burst.filter((o) => o.status === 'reserved')).toHaveLength(1)
      expect(burst.filter((o) => o.status === 'quota_exceeded')).toHaveLength(7)
      expect(await store.sumActiveUnits('ws-race-limit', '2026-12', 'image')).toBe(limit)
    }
  })
})

describe('Cryptographic Client Approval Review Portal (/review/:token)', () => {
  it('enforces immutable SHA-256 locks (409 on re-lock), blocks creator spoofing, detects post-lock tampering, and hardens certificate headers', async () => {
    const store = new InMemoryApprovalReviewStore()
    const rawToken = 'dante_review_token_9999888877776666'
    const tokenHash = await sha256Hex(rawToken)
    const now = Math.floor(Date.now() / 1000)
    const scriptText = 'Opening hook: Here is how to cut 2 hours of talking-head edits.'
    const workingTitle = 'Cut 2 Hours of Talking-Head Edits'
    const initialHash = await computeApprovalRevisionHash(
      scriptText,
      workingTitle,
      DEFAULT_PUBLISHING_GATES,
      'Episode 12',
    )

    await store.saveReview({
      tokenHash,
      workspaceId: 'ws-1',
      scriptId: 'script-1',
      scriptTitle: 'Episode 12',
      scriptText,
      workingTitle,
      snapshotHash: initialHash,
      gates: DEFAULT_PUBLISHING_GATES,
      titleVariants: [
        {
          id: 'tv-1',
          platform: 'YouTube',
          title: workingTitle,
          supportingClaimExcerpt: scriptText,
          clickbaitRisk: 'low',
          promiseAlignmentNote: 'Verified against opening hook.',
          claimVerifiedInScript: true,
        },
      ],
      brandKitName: 'Main Studio',
      status: 'open',
      approvedByName: null,
      approvedByEmail: null,
      approvedAt: null,
      expiresAt: now + 86_400,
      createdAt: now,
      updatedAt: now,
    })

    // 1. Public comment forces authorRole='client' (prevents spoofing) and escapes XSS
    const commentRes = await handleReviewTokenRequest(
      new Request(`https://creators.usedante.app/api/v1/reviews/${rawToken}`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({
          action: 'comment',
          authorName: 'Brand <script>alert(1)</script>',
          authorRole: 'creator',
          body: 'Looks great <img src=x onerror=alert(1)>!',
        }),
      }),
      rawToken,
      store,
    )
    expect(commentRes.status).toBe(201)
    const commentJson = (await commentRes.json()) as { comment: { authorRole: string } }
    expect(commentJson.comment.authorRole).toBe('client')

    // 2. Client approves & cryptographically locks revision
    const lockRes = await handleReviewTokenRequest(
      new Request(`https://creators.usedante.app/api/v1/reviews/${rawToken}`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({
          action: 'approve_lock',
          reviewerName: 'Maya Chen',
          reviewerEmail: 'maya@brand.example',
        }),
      }),
      rawToken,
      store,
    )
    expect(lockRes.status).toBe(200)
    const lockJson = (await lockRes.json()) as { revisionLock: { status: string; lockedHash: string } }
    expect(lockJson.revisionLock.status).toBe('lockedValid')
    expect(lockJson.revisionLock.lockedHash.length).toBe(64)

    // 3. Re-locking an already-locked revision is rejected with 409 Conflict (immutability!)
    const reLockRes = await handleReviewTokenRequest(
      new Request(`https://creators.usedante.app/api/v1/reviews/${rawToken}`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({
          action: 'approve_lock',
          reviewerName: 'Attacker',
          reviewerEmail: 'evil@example.com',
        }),
      }),
      rawToken,
      store,
    )
    expect(reLockRes.status).toBe(409)

    // 4. Certificate HTML escapes XSS and sends strict CSP + Referrer-Policy
    const certRes = await handleReviewTokenRequest(
      new Request(`https://creators.usedante.app/api/v1/reviews/${rawToken}?format=certificate`),
      rawToken,
      store,
    )
    expect(certRes.status).toBe(200)
    expect(certRes.headers.get('Content-Security-Policy')).toContain("default-src 'none'")
    expect(certRes.headers.get('Referrer-Policy')).toBe('no-referrer')
    const certHtml = await certRes.text()
    expect(certHtml).not.toContain('<script>')
    expect(certHtml).not.toContain('<img ')
    expect(certHtml).toContain('&lt;script&gt;alert(1)&lt;/script&gt;')
    expect(certHtml).toContain('REVISION LOCKED')

    // 5. Modifying script post-lock immediately triggers `staleModified`
    const stored = await store.getReviewByTokenHash(tokenHash)
    expect(stored).not.toBeNull()
    if (stored) {
      stored.scriptText = `${stored.scriptText} Extra unapproved sponsor read.`
      const staleCheck = await verifyApprovalRevisionLock(stored)
      expect(staleCheck.status).toBe('staleModified')
    }
  })
})

describe('Global Remote Director Relay (DirectorRoomDO)', () => {
  it('requires Bearer auth on GET & POST commands (INV-05), enforces PIN lockout, stages edits, and sanitizes cues', async () => {
    const room = new DirectorRoomController('room_studio_01', 'host-secret-token', '482910')
    registerDirectorRoom(room)
    expect(await room.authenticateHost('host-secret-token')).toBe(true)

    // Unauthenticated GET MUST return 401 (never leak live scripts or staged edits)
    const unauthGet = await handleDirectorRoomRequest(
      new Request('https://creators.usedante.app/api/v1/director/room_studio_01'),
      'room_studio_01',
    )
    expect(unauthGet.status).toBe(401)

    // 5 failed PIN attempts lock out the IP
    for (let i = 0; i < 4; i++) {
      const fail = await room.authenticateProducer(`bad-${i}`, '203.0.113.5', '000000', 1000)
      expect(fail.status).toBe(401)
    }
    const lockout = await room.authenticateProducer('bad-5', '203.0.113.5', '000000', 1000)
    expect(lockout.status).toBe(429)

    // Valid producer auth mints a 256-bit cryptographic sessionToken
    const authHttpRes = await handleDirectorRoomRequest(
      new Request('https://creators.usedante.app/api/v1/director/room_studio_01', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', 'cf-connecting-ip': '198.51.100.7' },
        body: JSON.stringify({ type: 'auth', clientId: 'prod-1', pin: '482910' }),
      }),
      'room_studio_01',
    )
    expect(authHttpRes.status).toBe(200)
    const authJson = (await authHttpRes.json()) as { ok: boolean; sessionToken?: string }
    expect(authJson.ok).toBe(true)
    expect(authJson.sessionToken?.length).toBe(64)

    // Spoofed POST with clientId alone (missing Bearer sessionToken) MUST fail with 401
    const spoofPost = await handleDirectorRoomRequest(
      new Request('https://creators.usedante.app/api/v1/director/room_studio_01', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ type: 'pause', clientId: 'prod-1' }),
      }),
      'room_studio_01',
    )
    expect(spoofPost.status).toBe(401)

    // Authenticated POST with Bearer sessionToken succeeds and GET works with Bearer token
    const stageHttp = await handleDirectorRoomRequest(
      new Request('https://creators.usedante.app/api/v1/director/room_studio_01', {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Authorization: `Bearer ${authJson.sessionToken}`,
        },
        body: JSON.stringify({ type: 'stageTextUpdate', text: 'Updated paragraph 2.', label: 'Alex' }),
      }),
      'room_studio_01',
    )
    expect(stageHttp.status).toBe(200)

    const authGet = await handleDirectorRoomRequest(
      new Request('https://creators.usedante.app/api/v1/director/room_studio_01', {
        headers: { Authorization: `Bearer ${authJson.sessionToken}` },
      }),
      'room_studio_01',
    )
    expect(authGet.status).toBe(200)

    // Producer cue strips bidi/zero-width format chars + XML/SSML + brackets and enforces 5s rate limit
    const cueRes = room.handleProducerCommand(
      'prod-1',
      { type: 'speakProducerCue', text: '\u202E\u200BSlow down <break time="2s"/> [pause] and smile!' },
      1010,
    )
    expect(cueRes.ok).toBe(true)
    expect(cueRes.forwarded?.text).toBe('Slow down and smile!')

    const rateLimited = room.handleProducerCommand(
      'prod-1',
      { type: 'speakProducerCue', text: 'Second cue too fast' },
      1012,
    )
    expect(rateLimited.status).toBe(429)

    expect(sanitizeProducerCue('a'.repeat(201))).toBeNull()
  })

  it('closes DirectorRoomController async TOCTOU races, prunes/caps ipFailures, and enforces streaming 64 KiB cap without Content-Length (P1-11)', async () => {
    // 1. Concurrent wrong PINs from same IP MUST trigger lockout (never reset failedCount to 1)
    const lockoutRoom = new DirectorRoomController('room_race_lockout', 'host-secret', '482910')
    const wrongBurst = await Promise.all(
      Array.from({ length: 8 }, (_, idx) =>
        lockoutRoom.authenticateProducer(`bad-client-${idx}`, '198.51.100.99', '000000', 2000),
      ),
    )
    expect(wrongBurst.filter((r) => r.status === 401)).toHaveLength(4)
    expect(wrongBurst.filter((r) => r.status === 429)).toHaveLength(4)

    // 2. Concurrent valid PINs for distinct clientIds MUST cap at MAX_AUTHENTICATED_PRODUCERS (5)
    const capRoom = new DirectorRoomController('room_race_cap', 'host-secret', '482910')
    const validBurst = await Promise.all(
      Array.from({ length: 10 }, (_, idx) =>
        capRoom.authenticateProducer(`prod-${idx}`, `198.51.100.${10 + idx}`, '482910', 2000),
      ),
    )
    expect(validBurst.filter((r) => r.status === 200)).toHaveLength(5)
    expect(validBurst.filter((r) => r.status === 503)).toHaveLength(5)
    expect(capRoom.snapshot().authenticatedProducers).toBe(5)

    // 3. Stale non-locked ipFailure entries (>5 minutes idle) are pruned
    const pruneRoom = new DirectorRoomController('room_prune_test', 'host-secret', '482910')
    for (let i = 0; i < 4; i += 1) {
      const res = await pruneRoom.authenticateProducer(`p-${i}`, '203.0.113.42', '000000', 1000)
      expect(res.status).toBe(401)
    }
    // After 301s (> 5 minutes idle), prior non-locked failures must be pruned -> next failure is count=1 (401)
    const afterIdle = await pruneRoom.authenticateProducer('p-after', '203.0.113.42', '000000', 1301)
    expect(afterIdle.status).toBe(401)

    // 4. Hard cap on ipFailures map prevents memory exhaustion under IP spraying
    const sprayRoom = new DirectorRoomController('room_spray_cap', 'host-secret', '482910')
    for (let i = 0; i < MAX_IP_FAILURE_BUCKETS + 150; i += 1) {
      const a = Math.floor(i / 256)
      const b = i % 256
      await sprayRoom.authenticateProducer(`s-${i}`, `10.0.${a}.${b}`, '000000', 5000)
    }
    expect(sprayRoom.ipFailureBucketCount).toBeLessThanOrEqual(MAX_IP_FAILURE_BUCKETS)

    // 5. Streaming 64 KiB body cap rejects oversized chunked payloads WITHOUT Content-Length and cancels stream early
    const streamRoom = new DirectorRoomController('room_stream_cap', 'host-secret', '482910')
    registerDirectorRoom(streamRoom)
    let chunksPulled = 0
    let streamCancelled = false
    const oversizedStream = new ReadableStream<Uint8Array>({
      pull(controller) {
        if (chunksPulled >= 10) {
          controller.close()
          return
        }
        chunksPulled += 1
        controller.enqueue(new Uint8Array(16 * 1024).fill(65))
      },
      cancel() {
        streamCancelled = true
      },
    })
    const streamInit: RequestInit & { duplex: 'half' } = {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: oversizedStream,
      duplex: 'half',
    }
    const streamReq = new Request(
      'https://creators.usedante.app/api/v1/director/room_stream_cap',
      streamInit,
    )
    expect(streamReq.headers.get('content-length')).toBeNull()
    const streamRes = await handleDirectorRoomRequest(streamReq, 'room_stream_cap')
    expect(streamRes.status).toBe(413)
    expect(streamCancelled).toBe(true)
    expect(chunksPulled).toBeLessThan(10)
  })
})
