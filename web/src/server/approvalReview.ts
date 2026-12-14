/**
 * Cryptographic Client Approval Review Portal (`creators.usedante.app/review/:token`).
 *
 * Mirrors Swift's `ScriptPublishingBundle.swift` & `PublishBundleExporter.swift`:
 * - 8 Publishing Readiness Gates (`draft` | `needsReview` | `approved`)
 * - Anti-Clickbait Title Variants (`low` / `medium` / `high` + `claimVerifiedInScript`)
 * - SHA-256 Revision Lock (`unlocked` | `lockedValid` | `staleModified`)
 * - Inline client comments & XSS-safe standalone HTML Sign-Off Certificate
 */

import type { D1DatabaseLike } from './aiQuotaLedger'

export type GateApprovalStatus = 'draft' | 'needsReview' | 'approved'
export type ClickbaitRiskLevel = 'low' | 'medium' | 'high'
export type RevisionLockKind = 'unlocked' | 'lockedValid' | 'staleModified'

export interface PublishingGateSnapshot {
  key: string
  label: string
  status: GateApprovalStatus
  note?: string
}

export interface AntiClickbaitTitleVariant {
  id: string
  platform: string
  title: string
  supportingClaimExcerpt: string
  clickbaitRisk: ClickbaitRiskLevel
  promiseAlignmentNote: string
  claimVerifiedInScript: boolean
}

export interface ApprovalCommentRecord {
  id: string
  tokenHash: string
  authorName: string
  authorRole: 'client' | 'creator'
  paragraphIndex: number | null
  gateKey: string | null
  body: string
  resolvedAt: number | null
  createdAt: number
}

export interface ApprovalReviewRecord {
  tokenHash: string
  workspaceId: string
  scriptId: string
  scriptTitle: string
  scriptText: string
  workingTitle: string
  snapshotHash: string
  gates: PublishingGateSnapshot[]
  titleVariants: AntiClickbaitTitleVariant[]
  brandKitName: string | null
  status: 'open' | 'approved_locked' | 'stale_modified' | 'revoked'
  approvedByName: string | null
  approvedByEmail: string | null
  approvedAt: number | null
  expiresAt: number | null
  createdAt: number
  updatedAt: number
}

export interface RevisionLockVerification {
  status: RevisionLockKind
  lockedHash: string | null
  currentHash: string
  lockedAt: number | null
}

export interface ApprovalReviewStore {
  getReviewByTokenHash(tokenHash: string): Promise<ApprovalReviewRecord | null>
  saveReview(record: ApprovalReviewRecord): Promise<void>
  listComments(tokenHash: string): Promise<ApprovalCommentRecord[]>
  addComment(comment: ApprovalCommentRecord): Promise<void>
}

export const DEFAULT_PUBLISHING_GATES: PublishingGateSnapshot[] = [
  { key: 'script', label: 'Script & Spoken Runtime', status: 'needsReview' },
  { key: 'hooks', label: 'A/B Hook Variants', status: 'needsReview' },
  { key: 'title', label: 'Anti-Clickbait Title Promise', status: 'needsReview' },
  { key: 'thumbnail', label: 'Thumbnail Concept & Contrast', status: 'needsReview' },
  { key: 'pronunciations', label: 'Pronunciation & Proper Nouns', status: 'approved' },
  { key: 'captions', label: 'Captions & Platform Safe Zones', status: 'needsReview' },
  { key: 'brand_audit', label: 'Brand Kit & Sponsor Audit', status: 'needsReview' },
  { key: 'publish_pack', label: 'Description, Chapters & Metadata', status: 'draft' },
]

const NO_STORE_REVIEW_HEADERS: Record<string, string> = {
  'Content-Type': 'application/json; charset=utf-8',
  'Cache-Control': 'no-store',
  'X-Content-Type-Options': 'nosniff',
  'X-Robots-Tag': 'noindex, nofollow',
}

export async function sha256Hex(input: string): Promise<string> {
  const digest = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(input))
  return Array.from(new Uint8Array(digest))
    .map((b) => b.toString(16).padStart(2, '0'))
    .join('')
}

/**
 * Deterministic SHA-256 revision fingerprint covering script body, working title, and gate statuses.
 * Any post-approval edit immediately flips `verifyRevisionLock` to `staleModified`.
 */
export async function computeApprovalRevisionHash(
  scriptText: string,
  workingTitle: string,
  gates: PublishingGateSnapshot[],
  scriptTitle = '',
): Promise<string> {
  const normalizedGates = [...gates]
    .sort((a, b) => a.key.localeCompare(b.key))
    .map((g) => ({ key: g.key, status: g.status, note: g.note ?? '' }))
  return sha256Hex(
    JSON.stringify({
      v: 1,
      scriptTitle: scriptTitle.trim(),
      workingTitle: workingTitle.trim(),
      scriptText,
      gates: normalizedGates,
    }),
  )
}

export async function verifyApprovalRevisionLock(
  record: ApprovalReviewRecord,
): Promise<RevisionLockVerification> {
  const currentHash = await computeApprovalRevisionHash(
    record.scriptText,
    record.workingTitle,
    record.gates,
    record.scriptTitle,
  )
  if (record.status === 'open' || !record.approvedAt || !record.snapshotHash) {
    return {
      status: 'unlocked',
      lockedHash: null,
      currentHash,
      lockedAt: null,
    }
  }
  if (currentHash === record.snapshotHash) {
    return {
      status: 'lockedValid',
      lockedHash: record.snapshotHash,
      currentHash,
      lockedAt: record.approvedAt,
    }
  }
  return {
    status: 'staleModified',
    lockedHash: record.snapshotHash,
    currentHash,
    lockedAt: record.approvedAt,
  }
}

export function escapeHTML(raw: string): string {
  return raw
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;')
    .replaceAll("'", '&#39;')
}

/**
 * Generates an XSS-safe standalone HTML Sign-Off Certificate matching
 * `PublishBundleExporter.swift` for UGC/Agency change-order protection.
 */
export function renderSignOffCertificateHTML(
  record: ApprovalReviewRecord,
  lock: RevisionLockVerification,
  comments: ApprovalCommentRecord[],
): string {
  const gateRows = record.gates
    .map(
      (g) =>
        `<tr><td>${escapeHTML(g.label)}</td><td>${escapeHTML(g.status)}</td><td>${escapeHTML(g.note ?? '')}</td></tr>`,
    )
    .join('')
  const commentRows = comments
    .map(
      (c) =>
        `<li><strong>${escapeHTML(c.authorName)}</strong> (${escapeHTML(c.authorRole)}): ${escapeHTML(c.body)}</li>`,
    )
    .join('')
  const approvedLabel =
    lock.status === 'lockedValid'
      ? `REVISION LOCKED (${escapeHTML(lock.currentHash.slice(0, 12))})`
      : lock.status === 'staleModified'
        ? 'STALE — MODIFIED AFTER LOCK'
        : 'UNLOCKED DRAFT'

  return `<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8" />
<meta name="robots" content="noindex,nofollow" />
<title>Dante Approval Certificate — ${escapeHTML(record.scriptTitle)}</title>
</head>
<body>
  <h1>Dante Cryptographic Approval Certificate</h1>
  <p><strong>Script:</strong> ${escapeHTML(record.scriptTitle)}</p>
  <p><strong>Working Title:</strong> ${escapeHTML(record.workingTitle)}</p>
  <p><strong>Lock Status:</strong> ${approvedLabel}</p>
  <p><strong>SHA-256 Digest:</strong> <code>${escapeHTML(lock.currentHash)}</code></p>
  <p><strong>Approved By:</strong> ${escapeHTML(record.approvedByName ?? 'Pending')} (${escapeHTML(record.approvedByEmail ?? 'N/A')})</p>
  <h2>8 Publishing Readiness Gates</h2>
  <table><thead><tr><th>Gate</th><th>Status</th><th>Note</th></tr></thead><tbody>${gateRows}</tbody></table>
  <h2>Review Comments (${comments.length})</h2>
  <ul>${commentRows || '<li>No comments recorded.</li>'}</ul>
</body>
</html>`
}

export class InMemoryApprovalReviewStore implements ApprovalReviewStore {
  readonly reviews = new Map<string, ApprovalReviewRecord>()
  readonly comments = new Map<string, ApprovalCommentRecord[]>()

  async getReviewByTokenHash(tokenHash: string): Promise<ApprovalReviewRecord | null> {
    return this.reviews.get(tokenHash) ?? null
  }

  async saveReview(record: ApprovalReviewRecord): Promise<void> {
    this.reviews.set(record.tokenHash, structuredClone(record))
  }

  async listComments(tokenHash: string): Promise<ApprovalCommentRecord[]> {
    return structuredClone(this.comments.get(tokenHash) ?? [])
  }

  async addComment(comment: ApprovalCommentRecord): Promise<void> {
    const existing = this.comments.get(comment.tokenHash) ?? []
    existing.push(structuredClone(comment))
    this.comments.set(comment.tokenHash, existing)
  }
}

export class D1ApprovalReviewStore implements ApprovalReviewStore {
  constructor(private readonly db: D1DatabaseLike) {}

  async getReviewByTokenHash(tokenHash: string): Promise<ApprovalReviewRecord | null> {
    const row = await this.db
      .prepare('SELECT * FROM approval_links WHERE token_hash = ? LIMIT 1')
      .bind(tokenHash)
      .first<Record<string, unknown>>()
    if (!row) return null
    return {
      tokenHash: String(row.token_hash),
      workspaceId: String(row.workspace_id),
      scriptId: String(row.script_id),
      scriptTitle: String(row.script_title),
      scriptText: String(row.script_text),
      workingTitle: String(row.working_title),
      snapshotHash: String(row.snapshot_hash),
      gates: JSON.parse(String(row.gates_json ?? '[]')) as PublishingGateSnapshot[],
      titleVariants: JSON.parse(String(row.title_variants_json ?? '[]')) as AntiClickbaitTitleVariant[],
      brandKitName: row.brand_kit_name ? String(row.brand_kit_name) : null,
      status: String(row.status) as ApprovalReviewRecord['status'],
      approvedByName: row.approved_by_name ? String(row.approved_by_name) : null,
      approvedByEmail: row.approved_by_email ? String(row.approved_by_email) : null,
      approvedAt: row.approved_at ? Number(row.approved_at) : null,
      expiresAt: row.expires_at ? Number(row.expires_at) : null,
      createdAt: Number(row.created_at),
      updatedAt: Number(row.updated_at),
    }
  }

  async saveReview(record: ApprovalReviewRecord): Promise<void> {
    await this.db
      .prepare(
        `INSERT INTO approval_links
         (token_hash, workspace_id, script_id, script_title, script_text, working_title, snapshot_hash,
          gates_json, title_variants_json, brand_kit_name, status, approved_by_name, approved_by_email,
          approved_at, expires_at, created_at, updated_at)
         VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
         ON CONFLICT(token_hash) DO UPDATE SET
           script_title = excluded.script_title,
           script_text = excluded.script_text,
           working_title = excluded.working_title,
           snapshot_hash = excluded.snapshot_hash,
           gates_json = excluded.gates_json,
           title_variants_json = excluded.title_variants_json,
           status = excluded.status,
           approved_by_name = excluded.approved_by_name,
           approved_by_email = excluded.approved_by_email,
           approved_at = excluded.approved_at,
           updated_at = excluded.updated_at`,
      )
      .bind(
        record.tokenHash,
        record.workspaceId,
        record.scriptId,
        record.scriptTitle,
        record.scriptText,
        record.workingTitle,
        record.snapshotHash,
        JSON.stringify(record.gates),
        JSON.stringify(record.titleVariants),
        record.brandKitName,
        record.status,
        record.approvedByName,
        record.approvedByEmail,
        record.approvedAt,
        record.expiresAt,
        record.createdAt,
        record.updatedAt,
      )
      .run()
  }

  async listComments(tokenHash: string): Promise<ApprovalCommentRecord[]> {
    // D1DatabaseLike is intentionally minimal; single-row lookup fallback returns empty if unused.
    const row = await this.db
      .prepare(
        `SELECT json_group_array(json_object(
           'id', id, 'tokenHash', token_hash, 'authorName', author_name,
           'authorRole', author_role, 'paragraphIndex', paragraph_index,
           'gateKey', gate_key, 'body', body, 'resolvedAt', resolved_at, 'createdAt', created_at
         )) AS items
         FROM (SELECT * FROM approval_comments WHERE token_hash = ? ORDER BY created_at ASC)`,
      )
      .bind(tokenHash)
      .first<{ items?: string }>()
    if (!row?.items) return []
    try {
      const parsed = JSON.parse(row.items) as ApprovalCommentRecord[]
      return Array.isArray(parsed) ? parsed.filter((c) => Boolean(c.id)) : []
    } catch {
      return []
    }
  }

  async addComment(comment: ApprovalCommentRecord): Promise<void> {
    await this.db
      .prepare(
        `INSERT INTO approval_comments
         (id, token_hash, author_name, author_role, paragraph_index, gate_key, body, resolved_at, created_at)
         VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)`,
      )
      .bind(
        comment.id,
        comment.tokenHash,
        comment.authorName,
        comment.authorRole,
        comment.paragraphIndex,
        comment.gateKey,
        comment.body,
        comment.resolvedAt,
        comment.createdAt,
      )
      .run()
  }
}

export function isValidReviewToken(token: string): boolean {
  return /^[A-Za-z0-9_-]{24,128}$/.test(token)
}

export async function handleReviewTokenRequest(
  request: Request,
  rawToken: string,
  store: ApprovalReviewStore,
): Promise<Response> {
  if (!isValidReviewToken(rawToken)) {
    return new Response(JSON.stringify({ error: { code: 400, message: 'Invalid review token.' } }), {
      status: 400,
      headers: NO_STORE_REVIEW_HEADERS,
    })
  }

  const tokenHash = await sha256Hex(rawToken)
  const record = await store.getReviewByTokenHash(tokenHash)
  if (!record || record.status === 'revoked') {
    return new Response(
      JSON.stringify({ error: { code: 404, message: 'Review link not found or revoked.' } }),
      { status: 404, headers: NO_STORE_REVIEW_HEADERS },
    )
  }

  const now = Math.floor(Date.now() / 1000)
  if (record.expiresAt && now > record.expiresAt) {
    return new Response(
      JSON.stringify({ error: { code: 410, message: 'This approval review link has expired.' } }),
      { status: 410, headers: NO_STORE_REVIEW_HEADERS },
    )
  }

  if (request.method === 'GET') {
    const [lock, comments] = await Promise.all([
      verifyApprovalRevisionLock(record),
      store.listComments(tokenHash),
    ])
    const url = new URL(request.url)
    if (url.searchParams.get('format') === 'certificate') {
      return new Response(renderSignOffCertificateHTML(record, lock, comments), {
        status: 200,
        headers: {
          'Content-Type': 'text/html; charset=utf-8',
          'Cache-Control': 'no-store',
          'X-Content-Type-Options': 'nosniff',
          'X-Robots-Tag': 'noindex, nofollow',
          'Referrer-Policy': 'no-referrer',
          'Content-Security-Policy': "default-src 'none'; base-uri 'none'; frame-ancestors 'none'",
        },
      })
    }
    return new Response(
      JSON.stringify({
        ok: true,
        review: {
          scriptId: record.scriptId,
          scriptTitle: record.scriptTitle,
          scriptText: record.scriptText,
          workingTitle: record.workingTitle,
          brandKitName: record.brandKitName,
          gates: record.gates,
          titleVariants: record.titleVariants,
          approvedByName: record.approvedByName,
          approvedByEmail: record.approvedByEmail,
          approvedAt: record.approvedAt,
        },
        revisionLock: lock,
        comments,
      }),
      { status: 200, headers: NO_STORE_REVIEW_HEADERS },
    )
  }

  if (request.method === 'POST') {
    const contentLength = Number(request.headers.get('content-length') ?? '0')
    if (Number.isFinite(contentLength) && contentLength > 64 * 1024) {
      return new Response(JSON.stringify({ error: { code: 413, message: 'Request body exceeds 64 KiB limit.' } }), {
        status: 413,
        headers: NO_STORE_REVIEW_HEADERS,
      })
    }
    const rawBody = await request.text()
    if (new TextEncoder().encode(rawBody).byteLength > 64 * 1024) {
      return new Response(JSON.stringify({ error: { code: 413, message: 'Request body exceeds 64 KiB limit.' } }), {
        status: 413,
        headers: NO_STORE_REVIEW_HEADERS,
      })
    }
    let payload: Record<string, unknown>
    try {
      payload = JSON.parse(rawBody) as Record<string, unknown>
    } catch {
      return new Response(JSON.stringify({ error: { code: 400, message: 'Invalid JSON body.' } }), {
        status: 400,
        headers: NO_STORE_REVIEW_HEADERS,
      })
    }

    const action = typeof payload.action === 'string' ? payload.action : ''
    if (action === 'comment') {
      const authorName = typeof payload.authorName === 'string' ? payload.authorName.trim().slice(0, 80) : ''
      const body = typeof payload.body === 'string' ? payload.body.trim().slice(0, 2000) : ''
      if (!authorName || !body) {
        return new Response(
          JSON.stringify({ error: { code: 400, message: 'Comment requires authorName and body.' } }),
          { status: 400, headers: NO_STORE_REVIEW_HEADERS },
        )
      }
      const rawParagraph = payload.paragraphIndex
      const safeParagraph =
        typeof rawParagraph === 'number' && Number.isFinite(rawParagraph)
          ? Math.max(0, Math.floor(rawParagraph))
          : null
      const comment: ApprovalCommentRecord = {
        id: crypto.randomUUID(),
        tokenHash,
        authorName,
        // Public review links strictly assign 'client' role to prevent creator spoofing.
        authorRole: 'client',
        paragraphIndex: safeParagraph,
        gateKey: typeof payload.gateKey === 'string' ? payload.gateKey.trim().slice(0, 48) : null,
        body,
        resolvedAt: null,
        createdAt: now,
      }
      await store.addComment(comment)
      return new Response(JSON.stringify({ ok: true, comment }), {
        status: 201,
        headers: NO_STORE_REVIEW_HEADERS,
      })
    }

    if (action === 'approve_lock') {
      // Cryptographic lock immutability: once signed, never overwrite original approver or hash.
      if (record.status === 'approved_locked' || record.status === 'stale_modified') {
        return new Response(
          JSON.stringify({
            error: {
              code: 409,
              message: 'This revision is already cryptographically locked. Issue a new change-order review link for subsequent revisions.',
            },
          }),
          { status: 409, headers: NO_STORE_REVIEW_HEADERS },
        )
      }
      const reviewerName = typeof payload.reviewerName === 'string' ? payload.reviewerName.trim().slice(0, 80) : ''
      const reviewerEmail = typeof payload.reviewerEmail === 'string' ? payload.reviewerEmail.trim().slice(0, 160) : ''
      if (!reviewerName || !reviewerEmail.includes('@')) {
        return new Response(
          JSON.stringify({ error: { code: 400, message: 'Valid reviewerName and reviewerEmail are required to lock revision.' } }),
          { status: 400, headers: NO_STORE_REVIEW_HEADERS },
        )
      }
      const nextGates: PublishingGateSnapshot[] = record.gates.map((g) => ({
        ...g,
        status: 'approved',
      }))
      const snapshotHash = await computeApprovalRevisionHash(
        record.scriptText,
        record.workingTitle,
        nextGates,
        record.scriptTitle,
      )
      const updated: ApprovalReviewRecord = {
        ...record,
        gates: nextGates,
        snapshotHash,
        status: 'approved_locked',
        approvedByName: reviewerName,
        approvedByEmail: reviewerEmail,
        approvedAt: now,
        updatedAt: now,
      }
      await store.saveReview(updated)
      const lock = await verifyApprovalRevisionLock(updated)
      return new Response(JSON.stringify({ ok: true, revisionLock: lock }), {
        status: 200,
        headers: NO_STORE_REVIEW_HEADERS,
      })
    }

    return new Response(
      JSON.stringify({ error: { code: 400, message: 'Unsupported review action.' } }),
      { status: 400, headers: NO_STORE_REVIEW_HEADERS },
    )
  }

  return new Response(JSON.stringify({ error: { code: 405, message: 'Method not allowed.' } }), {
    status: 405,
    headers: NO_STORE_REVIEW_HEADERS,
  })
}
