import { createFileRoute } from '@tanstack/react-router'
import { useEffect, useState } from 'react'

interface GateItem {
  key: string
  label: string
  status: 'draft' | 'needsReview' | 'approved'
  note?: string
}

interface TitleVariantItem {
  id: string
  platform: string
  title: string
  supportingClaimExcerpt: string
  clickbaitRisk: 'low' | 'medium' | 'high'
  promiseAlignmentNote: string
  claimVerifiedInScript: boolean
}

interface ReviewCommentItem {
  id: string
  authorName: string
  authorRole: 'client' | 'creator'
  paragraphIndex: number | null
  gateKey: string | null
  body: string
  createdAt: number
}

interface ReviewPayload {
  ok: boolean
  backendKind: 'go' | 'legacy'
  review: {
    scriptTitle: string
    scriptText: string
    workingTitle: string
    brandKitName: string | null
    gates: GateItem[]
    titleVariants: TitleVariantItem[]
    approvedByName: string | null
    approvedByEmail: string | null
    approvedAt: number | null
  }
  revisionLock: {
    status: 'unlocked' | 'lockedValid' | 'staleModified'
    lockedHash: string | null
    currentHash: string
    lockedAt: number | null
  }
  comments: ReviewCommentItem[]
}

function asObj(v: unknown): Record<string, unknown> | null {
  return typeof v === 'object' && v !== null && !Array.isArray(v)
    ? (v as Record<string, unknown>)
    : null
}

function parseTimestamp(raw: unknown): number | null {
  if (typeof raw === 'number' && Number.isFinite(raw)) return raw
  if (typeof raw === 'string' && raw.trim()) {
    const parsed = Date.parse(raw)
    if (Number.isFinite(parsed)) return Math.floor(parsed / 1000)
  }
  return null
}

function parseLockStatus(raw: unknown): 'unlocked' | 'lockedValid' | 'staleModified' {
  if (raw === 'lockedValid' || raw === 'staleModified') return raw
  return 'unlocked'
}

function normalizeComment(raw: unknown): ReviewCommentItem | null {
  const rec = asObj(raw)
  if (!rec || typeof rec.id !== 'string' || typeof rec.body !== 'string') return null
  const roleRaw = rec.authorRole ?? rec.author_role
  const paraRaw = rec.paragraphIndex ?? rec.paragraph_index
  return {
    id: rec.id,
    authorName:
      typeof rec.authorName === 'string'
        ? rec.authorName
        : typeof rec.author_name === 'string'
          ? rec.author_name
          : 'Client Reviewer',
    authorRole: roleRaw === 'creator' ? 'creator' : 'client',
    paragraphIndex: typeof paraRaw === 'number' && Number.isFinite(paraRaw) ? paraRaw : null,
    gateKey: typeof rec.gateKey === 'string' ? rec.gateKey : null,
    body: rec.body,
    createdAt: parseTimestamp(rec.createdAt ?? rec.created_at) ?? 0,
  }
}

function extractApiError(payload: unknown, fallback: string): string {
  const rec = asObj(payload)
  if (!rec) return fallback
  if (typeof rec.message === 'string' && rec.message.trim()) return rec.message
  const errObj = asObj(rec.error)
  if (typeof errObj?.message === 'string' && errObj.message.trim()) return errObj.message
  if (typeof rec.error === 'string' && rec.error.trim()) return rec.error
  return fallback
}

function normalizeReviewPayload(raw: unknown): ReviewPayload | null {
  const rec = asObj(raw)
  if (!rec) return null

  // Go backend `PublicReviewView` shape: `{ id, creatorName, revision: { scriptId, title, body, paragraphs, metadata }, currentRevisionHash, lockStatus, locked, lockedRevisionHash, lockedAt, lockedBy, comments }`
  const goRevision = asObj(rec.revision)
  if (goRevision && ('lockStatus' in rec || 'currentRevisionHash' in rec)) {
    const meta = asObj(goRevision.metadata)
    const title = typeof goRevision.title === 'string' ? goRevision.title : 'Untitled Script'
    const body =
      typeof goRevision.body === 'string'
        ? goRevision.body
        : Array.isArray(goRevision.paragraphs)
          ? goRevision.paragraphs.filter((p): p is string => typeof p === 'string').join('\n\n')
          : ''
    const workingTitle =
      typeof meta?.workingTitle === 'string' && meta.workingTitle.trim()
        ? meta.workingTitle
        : title
    const lockedAt = parseTimestamp(rec.lockedAt)
    const commentsRaw = Array.isArray(rec.comments) ? rec.comments : []
    return {
      ok: true,
      backendKind: 'go',
      review: {
        scriptTitle: title,
        scriptText: body,
        workingTitle,
        brandKitName: typeof meta?.brandKitName === 'string' ? meta.brandKitName : null,
        gates: [],
        titleVariants: [],
        approvedByName: typeof rec.lockedBy === 'string' && rec.lockedBy ? rec.lockedBy : null,
        approvedByEmail: null,
        approvedAt: lockedAt,
      },
      revisionLock: {
        status: parseLockStatus(rec.lockStatus),
        lockedHash:
          typeof rec.lockedRevisionHash === 'string' && rec.lockedRevisionHash
            ? rec.lockedRevisionHash
            : null,
        currentHash:
          typeof rec.currentRevisionHash === 'string'
            ? rec.currentRevisionHash
            : typeof rec.expectedRevisionHash === 'string'
              ? rec.expectedRevisionHash
              : '',
        lockedAt,
      },
      comments: commentsRaw
        .map((c) => normalizeComment(c))
        .filter((c): c is ReviewCommentItem => c !== null),
    }
  }

  // Legacy Worker shape: `{ ok: true, review: {...}, revisionLock: {...}, comments: [...] }`
  const legacyReview = asObj(rec.review)
  const legacyLock = asObj(rec.revisionLock)
  if (legacyReview && legacyLock) {
    const commentsRaw = Array.isArray(rec.comments) ? rec.comments : []
    return {
      ok: Boolean(rec.ok ?? true),
      backendKind: 'legacy',
      review: {
        scriptTitle:
          typeof legacyReview.scriptTitle === 'string' ? legacyReview.scriptTitle : 'Untitled Script',
        scriptText: typeof legacyReview.scriptText === 'string' ? legacyReview.scriptText : '',
        workingTitle:
          typeof legacyReview.workingTitle === 'string' ? legacyReview.workingTitle : '',
        brandKitName:
          typeof legacyReview.brandKitName === 'string' ? legacyReview.brandKitName : null,
        gates: Array.isArray(legacyReview.gates) ? (legacyReview.gates as GateItem[]) : [],
        titleVariants: Array.isArray(legacyReview.titleVariants)
          ? (legacyReview.titleVariants as TitleVariantItem[])
          : [],
        approvedByName:
          typeof legacyReview.approvedByName === 'string' ? legacyReview.approvedByName : null,
        approvedByEmail:
          typeof legacyReview.approvedByEmail === 'string' ? legacyReview.approvedByEmail : null,
        approvedAt: parseTimestamp(legacyReview.approvedAt),
      },
      revisionLock: {
        status: parseLockStatus(legacyLock.status),
        lockedHash: typeof legacyLock.lockedHash === 'string' ? legacyLock.lockedHash : null,
        currentHash: typeof legacyLock.currentHash === 'string' ? legacyLock.currentHash : '',
        lockedAt: parseTimestamp(legacyLock.lockedAt),
      },
      comments: commentsRaw
        .map((c) => normalizeComment(c))
        .filter((c): c is ReviewCommentItem => c !== null),
    }
  }

  return null
}

export const Route = createFileRoute('/review/$token')({
  head: () => ({
    meta: [
      { title: 'Client Approval Review — Dante for Creators' },
      { name: 'robots', content: 'noindex, nofollow' },
      { name: 'referrer', content: 'no-referrer' },
    ],
  }),
  component: ClientApprovalReviewPage,
})

function ClientApprovalReviewPage() {
  const { token } = Route.useParams()
  const [data, setData] = useState<ReviewPayload | null>(null)
  const [error, setError] = useState<string | null>(null)
  const [reviewerName, setReviewerName] = useState('')
  const [reviewerEmail, setReviewerEmail] = useState('')
  const [commentBody, setCommentBody] = useState('')
  const [statusMessage, setStatusMessage] = useState<string | null>(null)

  useEffect(() => {
    let active = true
    fetch(`/api/v1/reviews/${encodeURIComponent(token)}`, { cache: 'no-store' })
      .then(async (res) => {
        const raw: unknown = await res.json().catch(() => null)
        if (!res.ok) {
          throw new Error(extractApiError(raw, 'Unable to load review link.'))
        }
        const normalized = normalizeReviewPayload(raw)
        if (!normalized) {
          throw new Error('Review response format was unrecognized.')
        }
        return normalized
      })
      .then((payload) => {
        if (active) setData(payload)
      })
      .catch((err: unknown) => {
        if (active) setError(err instanceof Error ? err.message : 'Unable to load review link.')
      })
    return () => {
      active = false
    }
  }, [token])

  async function handleApproveLock(event: React.FormEvent) {
    event.preventDefault()
    setStatusMessage(null)
    const isGo = (data?.backendKind ?? 'go') === 'go'
    const approverLabel = reviewerEmail.trim()
      ? `${reviewerName.trim()} <${reviewerEmail.trim()}>`
      : reviewerName.trim()
    const requestPayload = isGo
      ? {
          action: 'approve_lock',
          author_name: approverLabel,
          ...(data?.revisionLock.currentHash
            ? { expected_revision_hash: data.revisionLock.currentHash }
            : {}),
        }
      : {
          action: 'approve_lock',
          reviewerName,
          reviewerEmail,
        }
    const res = await fetch(`/api/v1/reviews/${encodeURIComponent(token)}`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(requestPayload),
    })
    const raw: unknown = await res.json().catch(() => null)
    if (!res.ok) {
      setStatusMessage(extractApiError(raw, 'Could not lock approval revision.'))
      return
    }
    const normalizedGo = normalizeReviewPayload(raw)
    if (normalizedGo) {
      setData(normalizedGo)
      setStatusMessage('Revision cryptographically locked with SHA-256 sign-off.')
      return
    }
    const payload = asObj(raw)
    const revisionLock = asObj(payload?.revisionLock)
    if (!payload?.ok || !revisionLock) {
      setStatusMessage(extractApiError(raw, 'Could not lock approval revision.'))
      return
    }
    setData((prev) =>
      prev
        ? {
            ...prev,
            revisionLock: {
              status: parseLockStatus(revisionLock.status),
              lockedHash:
                typeof revisionLock.lockedHash === 'string' ? revisionLock.lockedHash : null,
              currentHash:
                typeof revisionLock.currentHash === 'string'
                  ? revisionLock.currentHash
                  : prev.revisionLock.currentHash,
              lockedAt: parseTimestamp(revisionLock.lockedAt),
            },
            review: {
              ...prev.review,
              gates: prev.review.gates.map((g) => ({ ...g, status: 'approved' })),
              approvedByName: reviewerName,
              approvedByEmail: reviewerEmail,
            },
          }
        : prev,
    )
    setStatusMessage('Revision cryptographically locked with SHA-256 sign-off.')
  }

  async function handleAddComment(event: React.FormEvent) {
    event.preventDefault()
    setStatusMessage(null)
    const isGo = (data?.backendKind ?? 'go') === 'go'
    const requestPayload = isGo
      ? {
          action: 'comment',
          author_name: reviewerName.trim() || 'Client Reviewer',
          author_role: 'client',
          body: commentBody,
        }
      : {
          action: 'comment',
          authorName: reviewerName || 'Client Reviewer',
          authorRole: 'client',
          body: commentBody,
        }
    const res = await fetch(`/api/v1/reviews/${encodeURIComponent(token)}`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(requestPayload),
    })
    const raw: unknown = await res.json().catch(() => null)
    if (!res.ok) {
      setStatusMessage(extractApiError(raw, 'Could not save comment.'))
      return
    }
    const payload = asObj(raw)
    const refreshedReview = payload?.review ? normalizeReviewPayload(payload.review) : null
    if (refreshedReview) {
      setData(refreshedReview)
      setCommentBody('')
      setStatusMessage('Review comment recorded.')
      return
    }
    const parsedComment = normalizeComment(payload?.comment)
    if (!parsedComment) {
      setStatusMessage(extractApiError(raw, 'Could not save comment.'))
      return
    }
    setData((prev) =>
      prev ? { ...prev, comments: [...prev.comments, parsedComment] } : prev,
    )
    setCommentBody('')
    setStatusMessage('Review comment recorded.')
  }

  if (error) {
    return (
      <main style={{ maxWidth: 820, margin: '48px auto', padding: '0 20px' }}>
        <h1>Approval Review Unavailable</h1>
        <p>{error}</p>
      </main>
    )
  }

  if (!data) {
    return (
      <main style={{ maxWidth: 820, margin: '48px auto', padding: '0 20px' }}>
        <p>Loading cryptographic approval review…</p>
      </main>
    )
  }

  const lockLabel =
    data.revisionLock.status === 'lockedValid'
      ? `Revision Locked · SHA-256 ${data.revisionLock.currentHash.slice(0, 12)}`
      : data.revisionLock.status === 'staleModified'
        ? 'Modified After Lock — Change Order Required'
        : 'Unlocked Draft · Awaiting Client Sign-Off'

  return (
    <main style={{ maxWidth: 920, margin: '40px auto', padding: '0 20px', lineHeight: 1.6 }}>
      <header style={{ borderBottom: '1px solid #2b2b2e', paddingBottom: 16, marginBottom: 24 }}>
        <p style={{ fontSize: 12, textTransform: 'uppercase', letterSpacing: '0.08em' }}>
          Dante Cryptographic Client Approval
        </p>
        <h1>{data.review.scriptTitle}</h1>
        <p>
          <strong>Working Title:</strong> {data.review.workingTitle}
        </p>
        <p>
          <strong>Lock Status:</strong> {lockLabel}
        </p>
        <a
          href={`/api/v1/reviews/${encodeURIComponent(token)}?format=certificate`}
          target="_blank"
          rel="noreferrer"
        >
          Open Standalone Sign-Off Certificate
        </a>
      </header>

      {data.review.gates.length > 0 && (
        <section style={{ marginBottom: 28 }}>
          <h2>8 Publishing Readiness Gates</h2>
          <ul>
            {data.review.gates.map((gate) => (
              <li key={gate.key}>
                <strong>{gate.label}</strong> — {gate.status}
                {gate.note ? ` (${gate.note})` : ''}
              </li>
            ))}
          </ul>
        </section>
      )}

      {data.review.titleVariants.length > 0 && (
        <section style={{ marginBottom: 28 }}>
          <h2>Anti-Clickbait Title Promise Audit</h2>
          <ul>
            {data.review.titleVariants.map((variant) => (
              <li key={variant.id}>
                <strong>[{variant.platform}]</strong> {variant.title} · Risk: {variant.clickbaitRisk}{' '}
                · Claim Verified: {variant.claimVerifiedInScript ? 'Yes' : 'No'}
              </li>
            ))}
          </ul>
        </section>
      )}

      <section style={{ marginBottom: 28 }}>
        <h2>Script Snapshot</h2>
        <pre style={{ whiteSpace: 'pre-wrap', padding: 16, border: '1px solid #2b2b2e', borderRadius: 8 }}>
          {data.review.scriptText}
        </pre>
      </section>

      <section style={{ marginBottom: 28 }}>
        <h2>Approve &amp; Lock Revision</h2>
        <form onSubmit={handleApproveLock} style={{ display: 'grid', gap: 12, maxWidth: 480 }}>
          <input
            type="text"
            required
            placeholder="Your full name"
            value={reviewerName}
            onChange={(e) => setReviewerName(e.target.value)}
          />
          <input
            type="email"
            required
            placeholder="Your work email"
            value={reviewerEmail}
            onChange={(e) => setReviewerEmail(e.target.value)}
          />
          <button type="submit">Approve &amp; Cryptographically Lock SHA-256 Revision</button>
        </form>
      </section>

      <section style={{ marginBottom: 28 }}>
        <h2>Review Comments ({data.comments.length})</h2>
        <ul>
          {data.comments.map((comment) => (
            <li key={comment.id}>
              <strong>{comment.authorName}</strong>: {comment.body}
            </li>
          ))}
        </ul>
        <form onSubmit={handleAddComment} style={{ display: 'grid', gap: 12, maxWidth: 480, marginTop: 12 }}>
          <textarea
            rows={3}
            required
            placeholder="Add a line-specific note or revision request…"
            value={commentBody}
            onChange={(e) => setCommentBody(e.target.value)}
          />
          <button type="submit">Post Comment</button>
        </form>
        {statusMessage && <p role="status">{statusMessage}</p>}
      </section>
    </main>
  )
}
