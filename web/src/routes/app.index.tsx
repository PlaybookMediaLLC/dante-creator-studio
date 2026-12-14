import { createFileRoute, Link, useNavigate } from '@tanstack/react-router'
import { useEffect, useState } from 'react'
import { appUi, useStudioAppContext } from '../components/studioAppContext'

interface DashboardSummary {
  scriptCount: number
  pendingApprovals: number
  liveRooms: Array<{ roomId: string; scriptTitle?: string; producers?: number }>
  aiTier: string
  aiGenerateUsed: number
  aiGenerateLimit: number
  aiImageUsed: number
  aiImageLimit: number
}

const DEFAULT_SUMMARY: DashboardSummary = {
  scriptCount: 0,
  pendingApprovals: 0,
  liveRooms: [],
  aiTier: 'free',
  aiGenerateUsed: 0,
  aiGenerateLimit: 25,
  aiImageUsed: 0,
  aiImageLimit: 3,
}

function asObj(v: unknown): Record<string, unknown> | null {
  return typeof v === 'object' && v !== null && !Array.isArray(v)
    ? (v as Record<string, unknown>)
    : null
}

export const Route = createFileRoute('/app/')({
  head: () => ({
    meta: [
      { title: 'Studio Overview — Dante for Creators' },
      { name: 'robots', content: 'noindex, nofollow' },
    ],
  }),
  component: StudioOverviewPage,
})

function StudioOverviewPage() {
  const { activeOrg, session } = useStudioAppContext()
  const navigate = useNavigate()
  const [summary, setSummary] = useState<DashboardSummary>(DEFAULT_SUMMARY)
  const [directorRoomInput, setDirectorRoomInput] = useState('')
  const [handoffTokenInput, setHandoffTokenInput] = useState('')

  useEffect(() => {
    let active = true
    const controller = new AbortController()
    setSummary(DEFAULT_SUMMARY)
    const orgQuery = activeOrg?.id ? `?orgId=${encodeURIComponent(activeOrg.id)}` : ''

    Promise.all([
      fetch(`/api/v1/sync${orgQuery}`, {
        credentials: 'include',
        cache: 'no-store',
        signal: controller.signal,
      })
        .then((r) => (r.ok ? r.json() : null))
        .catch(() => null),
      fetch(`/api/v1/reviews${orgQuery}`, {
        credentials: 'include',
        cache: 'no-store',
        signal: controller.signal,
      })
        .then((r) => (r.ok ? r.json() : null))
        .catch(() => null),
      fetch('/api/v1/ai/status', {
        credentials: 'include',
        cache: 'no-store',
        signal: controller.signal,
      })
        .then((r) => (r.ok ? r.json() : null))
        .catch(() => null),
    ]).then(([syncData, reviewData, aiData]) => {
      if (!active || controller.signal.aborted) return
      const syncObj = asObj(syncData)
      const scripts = Array.isArray(syncObj?.records)
        ? syncObj.records
        : Array.isArray(syncObj?.scripts)
          ? syncObj.scripts
          : Array.isArray(syncObj?.items)
            ? syncObj.items
            : []
      const reviewObj = asObj(reviewData)
      const reviews = Array.isArray(reviewObj?.reviews)
        ? reviewObj.reviews
        : Array.isArray(reviewData)
          ? reviewData
          : []
      const pendingApprovals = reviews.filter((item) => {
        const rec = asObj(item)
        if (!rec) return false
        if (rec.revoked === true || Boolean(rec.revokedAt ?? rec.revoked_at)) return false
        const lockStatus = rec.lockStatus ?? rec.lock_status ?? rec.status
        return lockStatus !== 'lockedValid' && lockStatus !== 'approved_locked' && rec.locked !== true
      }).length
      const roomsRaw = Array.isArray(syncObj?.liveDirectorRooms)
        ? syncObj.liveDirectorRooms
        : []
      const liveRooms = roomsRaw
        .map((r) => asObj(r))
        .filter((r): r is Record<string, unknown> => r !== null && typeof r.roomId === 'string')
        .map((r) => ({
          roomId: String(r.roomId),
          scriptTitle: typeof r.scriptTitle === 'string' ? r.scriptTitle : undefined,
          producers: typeof r.authenticatedProducers === 'number' ? r.authenticatedProducers : undefined,
        }))

      const aiObj = asObj(aiData)
      const quota = asObj(aiObj?.quota)
      const genQuota = asObj(quota?.generate)
      const imgQuota = asObj(quota?.image)
      const aiTier =
        typeof quota?.tier === 'string'
          ? quota.tier
          : typeof aiObj?.tier === 'string'
            ? aiObj.tier
            : 'free'
      setSummary({
        scriptCount: scripts.length,
        pendingApprovals,
        liveRooms,
        aiTier,
        aiGenerateUsed:
          typeof genQuota?.used === 'number'
            ? genQuota.used
            : typeof quota?.generateUsed === 'number'
              ? quota.generateUsed
              : 0,
        aiGenerateLimit:
          typeof genQuota?.limit === 'number'
            ? genQuota.limit
            : typeof quota?.generateLimit === 'number'
              ? quota.generateLimit
              : 25,
        aiImageUsed:
          typeof imgQuota?.used === 'number'
            ? imgQuota.used
            : typeof quota?.imageUsed === 'number'
              ? quota.imageUsed
              : 0,
        aiImageLimit:
          typeof imgQuota?.limit === 'number'
            ? imgQuota.limit
            : typeof quota?.imageLimit === 'number'
              ? quota.imageLimit
              : 3,
      })
    })

    return () => {
      active = false
      controller.abort()
    }
  }, [activeOrg?.id])

  const openDirectorRoom = (event: React.FormEvent) => {
    event.preventDefault()
    const clean = directorRoomInput.trim()
    if (!clean) return
    void navigate({ href: `/director/${encodeURIComponent(clean)}` })
  }

  const openHandoffPack = (event: React.FormEvent) => {
    event.preventDefault()
    const clean = handoffTokenInput.trim()
    if (!clean) return
    void navigate({ href: `/handoff/${encodeURIComponent(clean)}` })
  }

  return (
    <div style={appUi.stack}>
      <header style={appUi.card}>
        <div style={appUi.rowBetween}>
          <div>
            <p className="eyebrow" style={{ margin: 0 }}>
              {activeOrg ? `${activeOrg.name} · Workspace Overview` : 'Studio Overview'}
            </p>
            <h1 style={{ fontSize: 'var(--text-xl)', marginTop: 4 }}>
              Welcome back, {session?.user.name ?? 'Creator'}
            </h1>
          </div>
          <span className="badge badge-green">
            AI Quota Healthy · {summary.aiGenerateLimit - summary.aiGenerateUsed} text left · 0 charged on retries
          </span>
        </div>
      </header>

      <div className="grid grid-4">
        <article style={appUi.card}>
          <span className="eyebrow" style={{ margin: 0 }}>
            Active Scripts
          </span>
          <div className="tabular" style={{ fontSize: 'var(--text-2xl)', fontWeight: 500 }}>
            {summary.scriptCount}
          </div>
          <Link to="/app/studio" className="btn btn-sm btn-raised">
            Open Scripts Studio
          </Link>
        </article>

        <article style={appUi.card}>
          <span className="eyebrow" style={{ margin: 0 }}>
            Pending SHA-256 Approvals
          </span>
          <div className="tabular" style={{ fontSize: 'var(--text-2xl)', fontWeight: 500 }}>
            {summary.pendingApprovals}
          </div>
          <Link to="/app/studio" className="btn btn-sm btn-raised">
            Manage Client Links
          </Link>
        </article>

        <article style={appUi.card}>
          <span className="eyebrow" style={{ margin: 0 }}>
            Live Director Console Rooms
          </span>
          <div className="tabular" style={{ fontSize: 'var(--text-2xl)', fontWeight: 500 }}>
            {summary.liveRooms.length}
          </div>
          <span className="text-secondary" style={{ fontSize: 'var(--text-xs)' }}>
            6-digit PIN + IFB cues
          </span>
        </article>

        <article style={appUi.card}>
          <span className="eyebrow" style={{ margin: 0 }}>
            Monthly AI Quota ({summary.aiTier})
          </span>
          <div className="tabular" style={{ fontSize: 'var(--text-lg)', fontWeight: 500 }}>
            {summary.aiGenerateUsed}/{summary.aiGenerateLimit} text · {summary.aiImageUsed}/{summary.aiImageLimit} img
          </div>
          <Link to="/app/billing" className="btn btn-sm btn-raised">
            Billing &amp; AI Quotas
          </Link>
        </article>
      </div>

      <div className="grid grid-2">
        <section style={appUi.card}>
          <h2 style={{ fontSize: 'var(--text-lg)' }}>Join Remote Director Console</h2>
          <p className="text-secondary">
            Connect from any browser to send non-jumpy staged Script edits, IFB producer cues, and Good Take / Retake markers.
          </p>
          {summary.liveRooms.length > 0 && (
            <ul style={{ listStyle: 'none', padding: 0, display: 'grid', gap: 6 }}>
              {summary.liveRooms.map((room) => (
                <li key={room.roomId} style={appUi.rowBetween}>
                  <span className="mono">{room.roomId}</span>
                  <Link
                    to="/director/$roomId"
                    params={{ roomId: room.roomId }}
                    className="btn btn-xs btn-ink"
                  >
                    Open Director Console
                  </Link>
                </li>
              ))}
            </ul>
          )}
          <form onSubmit={openDirectorRoom} style={appUi.row}>
            <input
              type="text"
              placeholder="Room ID (e.g. room_a9f2c1)"
              aria-label="Director Console room ID"
              className="mono"
              style={{ ...appUi.input, flex: 1, minWidth: 180 }}
              value={directorRoomInput}
              onChange={(e) => setDirectorRoomInput(e.target.value)}
            />
            <button type="submit" className="btn btn-ink">
              Launch Console
            </button>
          </form>
        </section>

        <section style={appUi.card}>
          <h2 style={{ fontSize: 'var(--text-lg)' }}>Zero-Drift Editor Handoff Pack</h2>
          <p className="text-secondary">
            Open an Editor Handoff token to download rational-timebase FCPXML, EDL, Premiere CSV, SRT, and VTT files.
          </p>
          <form onSubmit={openHandoffPack} style={appUi.row}>
            <input
              type="text"
              placeholder="Handoff token"
              aria-label="Editor handoff token"
              className="mono"
              style={{ ...appUi.input, flex: 1, minWidth: 180 }}
              value={handoffTokenInput}
              onChange={(e) => setHandoffTokenInput(e.target.value)}
            />
            <button type="submit" className="btn btn-raised">
              Open Pack
            </button>
          </form>
        </section>
      </div>

      <section style={appUi.card}>
        <h2 style={{ fontSize: 'var(--text-lg)' }}>Quick-Launch Studio Actions</h2>
        <div style={appUi.row}>
          <Link to="/app/studio" className="btn btn-ink">
            Write &amp; Sync Script
          </Link>
          <Link to="/app/org" className="btn btn-raised">
            Enterprise SSO, SCIM &amp; Brand Kits
          </Link>
          <Link to="/app/security" hash="device-auth" className="btn btn-raised">
            Approve Mac / iOS Device Code
          </Link>
          <Link to="/app/security" className="btn btn-raised">
            Enterprise NDA Local-Only Policy
          </Link>
          <Link to="/app/billing" className="btn btn-muted">
            1-Click Cancel &amp; 14-Day Refund
          </Link>
        </div>
      </section>
    </div>
  )
}
