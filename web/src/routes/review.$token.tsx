import { createFileRoute } from '@tanstack/react-router'
import { type CSSProperties, type FormEvent, useEffect, useState } from 'react'
import { arr, asObj, extractErrorMessage, getJson, num, postJson, str } from '../components/app/apiClient'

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

const parseTs = (v: unknown): number | null => {
  if (typeof v === 'number' && Number.isFinite(v)) return v
  if (typeof v === 'string' && v.trim()) {
    const ms = Date.parse(v)
    if (Number.isFinite(ms)) return Math.floor(ms / 1000)
  }
  return null
}

const parseLock = (v: unknown): 'unlocked' | 'lockedValid' | 'staleModified' =>
  v === 'lockedValid' || v === 'staleModified' ? v : 'unlocked'

function normalizeComment(raw: unknown): ReviewCommentItem | null {
  const r = asObj(raw)
  if (!r || typeof r.id !== 'string' || typeof r.body !== 'string') return null
  return {
    id: r.id,
    authorName: str(r, 'authorName', 'author_name') ?? 'Client Reviewer',
    authorRole: (r.authorRole ?? r.author_role) === 'creator' ? 'creator' : 'client',
    paragraphIndex: num(r, 'paragraphIndex', 'paragraph_index') ?? null,
    gateKey: str(r, 'gateKey') ?? null,
    body: r.body,
    createdAt: parseTs(r.createdAt ?? r.created_at) ?? 0,
  }
}

function normalizeReview(raw: unknown): ReviewPayload | null {
  const rec = asObj(raw)
  if (!rec) return null
  const comments = arr(rec, 'comments').map(normalizeComment).filter((c): c is ReviewCommentItem => c !== null)

  const goRev = asObj(rec.revision)
  if (goRev && ('lockStatus' in rec || 'currentRevisionHash' in rec)) {
    const meta = asObj(goRev.metadata)
    const title = str(goRev, 'title') ?? 'Untitled Script'
    const lockedAt = parseTs(rec.lockedAt)
    return {
      ok: true,
      backendKind: 'go',
      review: {
        scriptTitle: title,
        scriptText: typeof goRev.body === 'string' ? goRev.body : arr(goRev, 'paragraphs').filter((p): p is string => typeof p === 'string').join('\n\n'),
        workingTitle: str(meta, 'workingTitle') ?? title,
        brandKitName: str(meta, 'brandKitName') ?? null,
        gates: [],
        titleVariants: [],
        approvedByName: str(rec, 'lockedBy') ?? null,
        approvedByEmail: null,
        approvedAt: lockedAt,
      },
      revisionLock: {
        status: parseLock(rec.lockStatus),
        lockedHash: str(rec, 'lockedRevisionHash') ?? null,
        currentHash: str(rec, 'currentRevisionHash', 'expectedRevisionHash') ?? '',
        lockedAt,
      },
      comments,
    }
  }

  const legRev = asObj(rec.review)
  const legLock = asObj(rec.revisionLock)
  if (legRev && legLock) {
    return {
      ok: Boolean(rec.ok ?? true),
      backendKind: 'legacy',
      review: {
        scriptTitle: str(legRev, 'scriptTitle') ?? 'Untitled Script',
        scriptText: typeof legRev.scriptText === 'string' ? legRev.scriptText : '',
        workingTitle: typeof legRev.workingTitle === 'string' ? legRev.workingTitle : '',
        brandKitName: str(legRev, 'brandKitName') ?? null,
        gates: Array.isArray(legRev.gates) ? (legRev.gates as GateItem[]) : [],
        titleVariants: Array.isArray(legRev.titleVariants) ? (legRev.titleVariants as TitleVariantItem[]) : [],
        approvedByName: str(legRev, 'approvedByName') ?? null,
        approvedByEmail: str(legRev, 'approvedByEmail') ?? null,
        approvedAt: parseTs(legRev.approvedAt),
      },
      revisionLock: {
        status: parseLock(legLock.status),
        lockedHash: str(legLock, 'lockedHash') ?? null,
        currentHash: typeof legLock.currentHash === 'string' ? legLock.currentHash : '',
        lockedAt: parseTs(legLock.lockedAt),
      },
      comments,
    }
  }
  return null
}

const S: Record<string, CSSProperties> = {
  narrow: { maxWidth: 820, margin: '48px auto', padding: '0 20px' },
  page: { maxWidth: 920, margin: '40px auto', padding: '0 20px', lineHeight: 1.6 },
  head: { borderBottom: '1px solid #2b2b2e', paddingBottom: 16, marginBottom: 24 },
  eye: { fontSize: 12, textTransform: 'uppercase', letterSpacing: '0.08em' },
  sec: { marginBottom: 28 },
  pre: { whiteSpace: 'pre-wrap', padding: 16, border: '1px solid #2b2b2e', borderRadius: 8 },
  form: { display: 'grid', gap: 12, maxWidth: 480 },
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
  const [name, setName] = useState('')
  const [email, setEmail] = useState('')
  const [commentBody, setCommentBody] = useState('')
  const [statusMsg, setStatusMsg] = useState<string | null>(null)
  const url = `/api/v1/reviews/${encodeURIComponent(token)}`

  useEffect(() => {
    let active = true
    const ctrl = new AbortController()
    setError(null); setStatusMsg(null); setData(null)
    void getJson(url, { signal: ctrl.signal, fallbackError: 'Unable to load review link.' }).then((res) => {
      if (!active || ctrl.signal.aborted) return
      if (!res.ok) return setError(res.error)
      const parsed = normalizeReview(res.data)
      if (!parsed) setError('Review response format was unrecognized.')
      else setData(parsed)
    })
    return () => { active = false; ctrl.abort() }
  }, [url])

  async function postAction(body: Record<string, unknown>, fallback: string, apply: (raw: unknown) => boolean, okMsg: string) {
    setStatusMsg(null)
    const res = await postJson(url, body, { fallbackError: fallback })
    if (!res.ok) return setStatusMsg(res.error)
    setStatusMsg(apply(res.data) ? okMsg : extractErrorMessage(res.data, fallback))
  }

  const handleApprove = (e: FormEvent) => {
    e.preventDefault()
    const isGo = (data?.backendKind ?? 'go') === 'go'
    const approver = email.trim() ? `${name.trim()} <${email.trim()}>` : name.trim()
    void postAction(
      isGo
        ? { action: 'approve_lock', author_name: approver, ...(data?.revisionLock.currentHash ? { expected_revision_hash: data.revisionLock.currentHash } : {}) }
        : { action: 'approve_lock', reviewerName: name, reviewerEmail: email },
      'Could not lock approval revision.',
      (raw) => {
        const goNext = normalizeReview(raw)
        if (goNext) { setData(goNext); return true }
        const p = asObj(raw)
        const lock = asObj(p?.revisionLock)
        if (!p?.ok || !lock) return false
        setData((prev) => prev ? {
          ...prev,
          revisionLock: { status: parseLock(lock.status), lockedHash: str(lock, 'lockedHash') ?? null, currentHash: str(lock, 'currentHash') ?? prev.revisionLock.currentHash, lockedAt: parseTs(lock.lockedAt) },
          review: { ...prev.review, gates: prev.review.gates.map((g) => ({ ...g, status: 'approved' })), approvedByName: name, approvedByEmail: email },
        } : prev)
        return true
      },
      'Revision cryptographically locked with SHA-256 sign-off.',
    )
  }

  const handleComment = (e: FormEvent) => {
    e.preventDefault()
    const isGo = (data?.backendKind ?? 'go') === 'go'
    void postAction(
      isGo
        ? { action: 'comment', author_name: name.trim() || 'Client Reviewer', author_role: 'client', body: commentBody }
        : { action: 'comment', authorName: name || 'Client Reviewer', authorRole: 'client', body: commentBody },
      'Could not save comment.',
      (raw) => {
        const p = asObj(raw)
        const ref = p?.review ? normalizeReview(p.review) : null
        if (ref) { setData(ref); setCommentBody(''); return true }
        const c = normalizeComment(p?.comment)
        if (!c) return false
        setData((prev) => (prev ? { ...prev, comments: [...prev.comments, c] } : prev))
        setCommentBody('')
        return true
      },
      'Review comment recorded.',
    )
  }

  if (error || !data) {
    return <main style={S.narrow}>{error ? <><h1>Approval Review Unavailable</h1><p>{error}</p></> : <p>Loading cryptographic approval review…</p>}</main>
  }

  const lockLabel =
    data.revisionLock.status === 'lockedValid'
      ? `Revision Locked · SHA-256 ${data.revisionLock.currentHash.slice(0, 12)}`
      : data.revisionLock.status === 'staleModified'
        ? 'Modified After Lock — Change Order Required'
        : 'Unlocked Draft · Awaiting Client Sign-Off'

  return (
    <main style={S.page}>
      <header style={S.head}>
        <p style={S.eye}>Dante Cryptographic Client Approval</p>
        <h1>{data.review.scriptTitle}</h1>
        <p><strong>Working Title:</strong> {data.review.workingTitle}</p>
        <p><strong>Lock Status:</strong> {lockLabel}</p>
        <a href={`${url}?format=certificate`} target="_blank" rel="noreferrer">Open Standalone Sign-Off Certificate</a>
      </header>

      {data.review.gates.length > 0 && (
        <section style={S.sec}>
          <h2>8 Publishing Readiness Gates</h2>
          <ul>{data.review.gates.map((g) => <li key={g.key}><strong>{g.label}</strong> — {g.status}{g.note ? ` (${g.note})` : ''}</li>)}</ul>
        </section>
      )}

      {data.review.titleVariants.length > 0 && (
        <section style={S.sec}>
          <h2>Anti-Clickbait Title Promise Audit</h2>
          <ul>{data.review.titleVariants.map((v) => <li key={v.id}><strong>[{v.platform}]</strong> {v.title} · Risk: {v.clickbaitRisk} · Claim Verified: {v.claimVerifiedInScript ? 'Yes' : 'No'}</li>)}</ul>
        </section>
      )}

      <section style={S.sec}>
        <h2>Script Snapshot</h2>
        <pre style={S.pre}>{data.review.scriptText}</pre>
      </section>

      <section style={S.sec}>
        <h2>Approve &amp; Lock Revision</h2>
        <form onSubmit={handleApprove} style={S.form}>
          <input type="text" required placeholder="Your full name" aria-label="Your full name" value={name} onChange={(e) => setName(e.target.value)} />
          <input type="email" required placeholder="Your work email" aria-label="Your work email" value={email} onChange={(e) => setEmail(e.target.value)} />
          <button type="submit">Approve &amp; Cryptographically Lock SHA-256 Revision</button>
        </form>
      </section>

      <section style={S.sec}>
        <h2>Review Comments ({data.comments.length})</h2>
        <ul>{data.comments.map((c) => <li key={c.id}><strong>{c.authorName}</strong>: {c.body}</li>)}</ul>
        <form onSubmit={handleComment} style={{ ...S.form, marginTop: 12 }}>
          <textarea rows={3} required placeholder="Add a line-specific note or revision request…" aria-label="Review comment" value={commentBody} onChange={(e) => setCommentBody(e.target.value)} />
          <button type="submit">Post Comment</button>
        </form>
        {statusMsg && <p role="status">{statusMsg}</p>}
      </section>
    </main>
  )
}
