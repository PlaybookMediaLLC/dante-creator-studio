/**
 * Atomic idempotent AI usage ledger (`ai_usage_ledger`) for Cloudflare D1.
 *
 * Security & Anti-"AI Casino" guarantees:
 * - Keys are strictly scoped to `(workspaceId, kind, idempotencyKey)` + `requestHash`
 *   (prevents cross-tenant collision and arbitrary-prompt replay abuse).
 * - Atomic pre-reservation (`reserveQuotaUnit`) prevents concurrent TOCTOU quota overshoot.
 * - Prior failed/released (`unitsCharged = 0`) reservations NEVER unlock free future calls.
 * - Upstream 429/5xx, timeouts, or empty/blocked Gemini candidates release the reservation (`0` charged).
 * - Studio Pro 4K models (`gemini-3-pro-image`, `gemini-4-carbon`) are gated to `studio`/`enterprise`.
 */

import type { DantePlanTier } from './jwtAuth'

export type AIQuotaKind = 'generate' | 'image'
export type AIUsageState = 'pending' | 'committed' | 'released'

export interface D1RunResult {
  success: boolean
  meta?: {
    changes?: number
  }
}

export interface D1PreparedStatementLike {
  bind(...values: unknown[]): D1PreparedStatementLike
  first<T = Record<string, unknown>>(): Promise<T | null>
  run(): Promise<D1RunResult>
}

export interface D1DatabaseLike {
  prepare(query: string): D1PreparedStatementLike
}

export interface AIUsageLedgerEntry {
  idempotencyKey: string
  workspaceId: string
  userId: string
  kind: AIQuotaKind
  modelId: string
  requestHash: string
  state: AIUsageState
  unitsCharged: number
  httpStatus: number
  billingPeriod: string
  createdAt: number
}

export type ReservationOutcome =
  | { status: 'reserved'; usedUnits: number; limitUnits: number; remainingUnits: number }
  | { status: 'quota_exceeded'; usedUnits: number; limitUnits: number; remainingUnits: number }
  | { status: 'duplicate_conflict'; existingEntry: AIUsageLedgerEntry }

export interface AIQuotaStore {
  getScopedEntry(
    workspaceId: string,
    kind: AIQuotaKind,
    idempotencyKey: string,
  ): Promise<AIUsageLedgerEntry | null>
  sumActiveUnits(workspaceId: string, billingPeriod: string, kind: AIQuotaKind): Promise<number>
  reserveUnit(entry: Omit<AIUsageLedgerEntry, 'state' | 'unitsCharged' | 'httpStatus'>, limitUnits: number): Promise<ReservationOutcome>
  settleReservation(
    workspaceId: string,
    kind: AIQuotaKind,
    idempotencyKey: string,
    outcome: { state: 'committed' | 'released'; unitsCharged: 0 | 1; httpStatus: number },
  ): Promise<void>
}

export const TIER_MONTHLY_QUOTAS: Record<DantePlanTier, Record<AIQuotaKind, number>> = {
  free: { generate: 25, image: 3 },
  pro: { generate: 300, image: 40 },
  studio: { generate: 1200, image: 150 },
  enterprise: { generate: 10_000, image: 1000 },
}

export const STUDIO_ONLY_MODELS = new Set<string>(['gemini-3-pro-image', 'gemini-4-carbon'])

export function isModelAllowedForTier(model: string, tier: DantePlanTier): boolean {
  if (STUDIO_ONLY_MODELS.has(model)) {
    return tier === 'studio' || tier === 'enterprise'
  }
  return true
}

export function currentBillingPeriod(now: Date = new Date()): string {
  const year = now.getUTCFullYear()
  const month = String(now.getUTCMonth() + 1).padStart(2, '0')
  return `${year}-${month}`
}

export function sanitizeIdempotencyKey(raw: string | null): string | null {
  if (!raw) return null
  const trimmed = raw.trim()
  if (trimmed.length < 8 || trimmed.length > 128) return null
  if (!/^[A-Za-z0-9._:-]+$/.test(trimmed)) return null
  return trimmed
}

export async function hashAIRequestPayload(model: string, bodyText: string): Promise<string> {
  const digest = await crypto.subtle.digest(
    'SHA-256',
    new TextEncoder().encode(`${model}\n${bodyText}`),
  )
  return Array.from(new Uint8Array(digest))
    .map((b) => b.toString(16).padStart(2, '0'))
    .join('')
}

/**
 * Verifies whether a successful 2xx Gemini upstream response actually produced usable
 * candidate content. Blocked safety responses or empty `candidates` arrays settle at 0 units.
 */
export function hasUsableGeminiCandidate(rawBytes: Uint8Array): boolean {
  try {
    const parsed = JSON.parse(new TextDecoder().decode(rawBytes)) as {
      candidates?: Array<{
        finishReason?: string
        content?: { parts?: unknown[] }
      }>
      promptFeedback?: { blockReason?: string }
    }
    if (parsed.promptFeedback?.blockReason) return false
    if (!Array.isArray(parsed.candidates) || parsed.candidates.length === 0) return false
    return parsed.candidates.some(
      (c) =>
        c.finishReason !== 'SAFETY' &&
        c.finishReason !== 'PROHIBITED_CONTENT' &&
        Array.isArray(c.content?.parts) &&
        c.content.parts.length > 0,
    )
  } catch {
    return false
  }
}

export class D1AIQuotaStore implements AIQuotaStore {
  // Fallback uniqueness guard ONLY for minimal unit-test D1 mocks that omit `meta.changes`.
  // Real Cloudflare D1 always reports `meta.changes` (0 or 1), bypassing this set completely.
  private readonly mockClaimedPendingKeys = new Set<string>()

  constructor(private readonly db: D1DatabaseLike) {}

  private static compositeKey(workspaceId: string, kind: AIQuotaKind, key: string): string {
    return `${workspaceId}::${kind}::${key}`
  }

  async getScopedEntry(
    workspaceId: string,
    kind: AIQuotaKind,
    idempotencyKey: string,
  ): Promise<AIUsageLedgerEntry | null> {
    const row = await this.db
      .prepare(
        `SELECT workspace_id, kind, idempotency_key, user_id, model_id, request_hash, state,
                units_charged, http_status, billing_period, created_at
         FROM ai_usage_ledger
         WHERE workspace_id = ? AND kind = ? AND idempotency_key = ? LIMIT 1`,
      )
      .bind(workspaceId, kind, idempotencyKey)
      .first<Record<string, unknown>>()
    if (!row) return null
    return {
      workspaceId: String(row.workspace_id),
      kind: row.kind === 'image' ? 'image' : 'generate',
      idempotencyKey: String(row.idempotency_key),
      userId: String(row.user_id),
      modelId: String(row.model_id),
      requestHash: String(row.request_hash ?? ''),
      state: (String(row.state ?? 'committed') as AIUsageState),
      unitsCharged: Number(row.units_charged ?? 0),
      httpStatus: Number(row.http_status ?? 0),
      billingPeriod: String(row.billing_period),
      createdAt: Number(row.created_at ?? 0),
    }
  }

  async sumActiveUnits(
    workspaceId: string,
    billingPeriod: string,
    kind: AIQuotaKind,
  ): Promise<number> {
    const row = await this.db
      .prepare(
        `SELECT COALESCE(SUM(units_charged), 0) AS total
         FROM ai_usage_ledger
         WHERE workspace_id = ? AND billing_period = ? AND kind = ? AND state IN ('pending', 'committed')`,
      )
      .bind(workspaceId, billingPeriod, kind)
      .first<{ total?: number }>()
    return Number(row?.total ?? 0)
  }

  async reserveUnit(
    entry: Omit<AIUsageLedgerEntry, 'state' | 'unitsCharged' | 'httpStatus'>,
    limitUnits: number,
  ): Promise<ReservationOutcome> {
    const existing = await this.getScopedEntry(entry.workspaceId, entry.kind, entry.idempotencyKey)
    if (existing) {
      if (existing.state === 'released') {
        // Prior attempt failed/released (0 charged): allow clean re-reservation ONLY if quota permits
        // by deleting the released stub first so normal reservation applies.
        await this.db
          .prepare(
            `DELETE FROM ai_usage_ledger
             WHERE workspace_id = ? AND kind = ? AND idempotency_key = ? AND state = 'released'`,
          )
          .bind(entry.workspaceId, entry.kind, entry.idempotencyKey)
          .run()
      } else {
        return { status: 'duplicate_conflict', existingEntry: existing }
      }
    }

    const usedBefore = await this.sumActiveUnits(entry.workspaceId, entry.billingPeriod, entry.kind)
    if (usedBefore >= limitUnits) {
      return {
        status: 'quota_exceeded',
        usedUnits: usedBefore,
        limitUnits,
        remainingUnits: 0,
      }
    }

    // Atomic conditional insert: reserves 1 unit (`state = 'pending', units_charged = 1`) only if
    // current active sum is still strictly below `limitUnits` AND no active row already exists for
    // `(workspace_id, kind, idempotency_key)`.
    const insertResult = await this.db
      .prepare(
        `INSERT OR IGNORE INTO ai_usage_ledger
         (workspace_id, kind, idempotency_key, user_id, model_id, request_hash, state, units_charged, http_status, billing_period, created_at)
         SELECT ?, ?, ?, ?, ?, ?, 'pending', 1, 0, ?, ?
         WHERE (
           SELECT COALESCE(SUM(units_charged), 0)
           FROM ai_usage_ledger
           WHERE workspace_id = ? AND billing_period = ? AND kind = ? AND state IN ('pending', 'committed')
         ) < ?`,
      )
      .bind(
        entry.workspaceId,
        entry.kind,
        entry.idempotencyKey,
        entry.userId,
        entry.modelId,
        entry.requestHash,
        entry.billingPeriod,
        entry.createdAt,
        entry.workspaceId,
        entry.billingPeriod,
        entry.kind,
        limitUnits,
      )
      .run()

    const cKey = D1AIQuotaStore.compositeKey(entry.workspaceId, entry.kind, entry.idempotencyKey)
    const reportedChanges = insertResult?.meta?.changes

    if (typeof reportedChanges === 'number') {
      // Authoritative D1 result: ONLY return `reserved` when THIS exact statement inserted a row.
      if (insertResult.success !== true || reportedChanges !== 1) {
        const existingAfter = await this.getScopedEntry(
          entry.workspaceId,
          entry.kind,
          entry.idempotencyKey,
        )
        if (existingAfter && existingAfter.state !== 'released') {
          return { status: 'duplicate_conflict', existingEntry: existingAfter }
        }
        const usedNow = await this.sumActiveUnits(
          entry.workspaceId,
          entry.billingPeriod,
          entry.kind,
        )
        return {
          status: 'quota_exceeded',
          usedUnits: usedNow,
          limitUnits,
          remainingUnits: Math.max(0, limitUnits - usedNow),
        }
      }

      const usedAfter = await this.sumActiveUnits(
        entry.workspaceId,
        entry.billingPeriod,
        entry.kind,
      )
      return {
        status: 'reserved',
        usedUnits: usedAfter,
        limitUnits,
        remainingUnits: Math.max(0, limitUnits - usedAfter),
      }
    }

    // Fallback for legacy test mocks that return `{ success: boolean }` without `meta.changes`:
    // check `success`, re-read the row, and guarantee at most one caller claims a pending key.
    if (!insertResult?.success) {
      const existingAfter = await this.getScopedEntry(
        entry.workspaceId,
        entry.kind,
        entry.idempotencyKey,
      )
      if (existingAfter && existingAfter.state !== 'released') {
        return { status: 'duplicate_conflict', existingEntry: existingAfter }
      }
      const usedNow = await this.sumActiveUnits(entry.workspaceId, entry.billingPeriod, entry.kind)
      return {
        status: 'quota_exceeded',
        usedUnits: usedNow,
        limitUnits,
        remainingUnits: Math.max(0, limitUnits - usedNow),
      }
    }

    const inserted = await this.getScopedEntry(entry.workspaceId, entry.kind, entry.idempotencyKey)
    if (
      inserted?.state !== 'pending' ||
      inserted.requestHash !== entry.requestHash ||
      this.mockClaimedPendingKeys.has(cKey)
    ) {
      if (inserted && inserted.state !== 'released') {
        return { status: 'duplicate_conflict', existingEntry: inserted }
      }
      const usedNow = await this.sumActiveUnits(entry.workspaceId, entry.billingPeriod, entry.kind)
      return {
        status: 'quota_exceeded',
        usedUnits: usedNow,
        limitUnits,
        remainingUnits: Math.max(0, limitUnits - usedNow),
      }
    }
    this.mockClaimedPendingKeys.add(cKey)

    const usedAfter = await this.sumActiveUnits(entry.workspaceId, entry.billingPeriod, entry.kind)
    return {
      status: 'reserved',
      usedUnits: usedAfter,
      limitUnits,
      remainingUnits: Math.max(0, limitUnits - usedAfter),
    }
  }

  async settleReservation(
    workspaceId: string,
    kind: AIQuotaKind,
    idempotencyKey: string,
    outcome: { state: 'committed' | 'released'; unitsCharged: 0 | 1; httpStatus: number },
  ): Promise<void> {
    this.mockClaimedPendingKeys.delete(
      D1AIQuotaStore.compositeKey(workspaceId, kind, idempotencyKey),
    )
    await this.db
      .prepare(
        `UPDATE ai_usage_ledger
         SET state = ?, units_charged = ?, http_status = ?
         WHERE workspace_id = ? AND kind = ? AND idempotency_key = ? AND state = 'pending'`,
      )
      .bind(
        outcome.state,
        outcome.unitsCharged,
        outcome.httpStatus,
        workspaceId,
        kind,
        idempotencyKey,
      )
      .run()
  }
}

export class InMemoryAIQuotaStore implements AIQuotaStore {
  readonly entries = new Map<string, AIUsageLedgerEntry>()

  private static compositeKey(workspaceId: string, kind: AIQuotaKind, key: string): string {
    return `${workspaceId}::${kind}::${key}`
  }

  async getScopedEntry(
    workspaceId: string,
    kind: AIQuotaKind,
    idempotencyKey: string,
  ): Promise<AIUsageLedgerEntry | null> {
    return this.entries.get(InMemoryAIQuotaStore.compositeKey(workspaceId, kind, idempotencyKey)) ?? null
  }

  private sumActiveUnitsSync(
    workspaceId: string,
    billingPeriod: string,
    kind: AIQuotaKind,
  ): number {
    let total = 0
    for (const entry of this.entries.values()) {
      if (
        entry.workspaceId === workspaceId &&
        entry.billingPeriod === billingPeriod &&
        entry.kind === kind &&
        (entry.state === 'pending' || entry.state === 'committed')
      ) {
        total += entry.unitsCharged
      }
    }
    return total
  }

  async sumActiveUnits(
    workspaceId: string,
    billingPeriod: string,
    kind: AIQuotaKind,
  ): Promise<number> {
    return this.sumActiveUnitsSync(workspaceId, billingPeriod, kind)
  }

  async reserveUnit(
    entry: Omit<AIUsageLedgerEntry, 'state' | 'unitsCharged' | 'httpStatus'>,
    limitUnits: number,
  ): Promise<ReservationOutcome> {
    const cKey = InMemoryAIQuotaStore.compositeKey(entry.workspaceId, entry.kind, entry.idempotencyKey)
    const existing = this.entries.get(cKey)
    if (existing) {
      if (existing.state === 'released') {
        this.entries.delete(cKey)
      } else {
        return { status: 'duplicate_conflict', existingEntry: existing }
      }
    }

    // Compute `usedBefore` synchronously with NO `await` before `this.entries.set` so
    // concurrent distinct-key requests at `limitUnits - 1` can NEVER overshoot `limitUnits`.
    const usedBefore = this.sumActiveUnitsSync(entry.workspaceId, entry.billingPeriod, entry.kind)
    if (usedBefore >= limitUnits) {
      return {
        status: 'quota_exceeded',
        usedUnits: usedBefore,
        limitUnits,
        remainingUnits: 0,
      }
    }

    this.entries.set(cKey, {
      ...entry,
      state: 'pending',
      unitsCharged: 1,
      httpStatus: 0,
    })

    const usedAfter = usedBefore + 1
    return {
      status: 'reserved',
      usedUnits: usedAfter,
      limitUnits,
      remainingUnits: Math.max(0, limitUnits - usedAfter),
    }
  }

  async settleReservation(
    workspaceId: string,
    kind: AIQuotaKind,
    idempotencyKey: string,
    outcome: { state: 'committed' | 'released'; unitsCharged: 0 | 1; httpStatus: number },
  ): Promise<void> {
    const cKey = InMemoryAIQuotaStore.compositeKey(workspaceId, kind, idempotencyKey)
    const existing = this.entries.get(cKey)
    if (!existing || existing.state !== 'pending') return
    this.entries.set(cKey, {
      ...existing,
      state: outcome.state,
      unitsCharged: outcome.unitsCharged,
      httpStatus: outcome.httpStatus,
    })
  }
}
