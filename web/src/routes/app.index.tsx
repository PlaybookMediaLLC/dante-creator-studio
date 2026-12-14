import { createFileRoute, Link, useNavigate } from '@tanstack/react-router'
import { useEffect, useRef, useState } from 'react'
import {
  arr,
  asObj,
  DirectorIcon,
  getJson,
  num,
  PackageIcon,
  PageHeader,
  ScriptsIcon,
  SectionBlock,
  SectionRow,
  SettingsGroup,
  StatCard,
  StatusPill,
  SurfaceCard,
  str,
} from '../components/app'
import { useStudioAppContext } from '../components/studioAppContext'
import { getOverviewPageData } from '../server/appSession'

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

function parseOverviewSummary(syncData: unknown, reviewData: unknown, aiData: unknown): DashboardSummary {
  const syncObj = asObj(syncData)
  const scripts = arr(syncObj, 'records', 'scripts', 'items')
  const reviews = Array.isArray(reviewData) ? reviewData : arr(asObj(reviewData), 'reviews')
  const pendingApprovals = reviews.filter((item) => {
    const rec = asObj(item)
    if (!rec || rec.revoked === true || (rec.revokedAt ?? rec.revoked_at)) return false
    const lock = rec.lockStatus ?? rec.lock_status ?? rec.status
    return lock !== 'lockedValid' && lock !== 'approved_locked' && rec.locked !== true
  }).length

  const liveRooms = arr(syncObj, 'liveDirectorRooms')
    .map((r) => asObj(r))
    .filter((r): r is Record<string, unknown> => Boolean(str(r, 'roomId')))
    .map((r) => ({
      roomId: str(r, 'roomId') ?? '',
      scriptTitle: str(r, 'scriptTitle'),
      producers: num(r, 'authenticatedProducers'),
    }))

  const aiObj = asObj(aiData)
  const quota = asObj(aiObj?.quota)
  const genQuota = asObj(quota?.generate)
  const imgQuota = asObj(quota?.image)

  return {
    scriptCount: scripts.length,
    pendingApprovals,
    liveRooms,
    aiTier: str(quota, 'tier') ?? str(aiObj, 'tier') ?? 'free',
    aiGenerateUsed: num(genQuota, 'used') ?? num(quota, 'generateUsed') ?? 0,
    aiGenerateLimit: num(genQuota, 'limit') ?? num(quota, 'generateLimit') ?? 25,
    aiImageUsed: num(imgQuota, 'used') ?? num(quota, 'imageUsed') ?? 0,
    aiImageLimit: num(imgQuota, 'limit') ?? num(quota, 'imageLimit') ?? 3,
  }
}

export const Route = createFileRoute('/app/')({
  staleTime: 0,
  loader: () => getOverviewPageData(),
  head: () => ({
    meta: [
      { title: 'Studio Overview — Dante for Creators' },
      { name: 'robots', content: 'noindex, nofollow' },
    ],
  }),
  component: StudioOverviewPage,
})

function StudioOverviewPage() {
  const initial = Route.useLoaderData()
  const { activeOrg, session } = useStudioAppContext()
  const navigate = useNavigate()
  const [summary, setSummary] = useState<DashboardSummary>(() =>
    initial.hydrated
      ? parseOverviewSummary(initial.syncData, initial.reviewData, initial.aiData)
      : DEFAULT_SUMMARY,
  )
  const hydratedOrgRef = useRef<string | null | undefined>(
    initial.hydrated ? initial.orgId : undefined,
  )
  const [directorRoomInput, setDirectorRoomInput] = useState('')
  const [handoffTokenInput, setHandoffTokenInput] = useState('')

  useEffect(() => {
    const targetOrg = activeOrg?.id ?? null
    if (hydratedOrgRef.current !== undefined && hydratedOrgRef.current === targetOrg) return
    hydratedOrgRef.current = undefined

    let active = true
    const ctrl = new AbortController()
    setSummary(DEFAULT_SUMMARY)
    const orgQuery = targetOrg ? `?orgId=${encodeURIComponent(targetOrg)}` : ''

    void Promise.all([
      getJson(`/api/v1/sync${orgQuery}`, { signal: ctrl.signal }),
      getJson(`/api/v1/reviews${orgQuery}`, { signal: ctrl.signal }),
      getJson('/api/v1/ai/status', { signal: ctrl.signal }),
    ]).then(([syncRes, reviewRes, aiRes]) => {
      if (!active || ctrl.signal.aborted) return
      setSummary(
        parseOverviewSummary(
          syncRes.ok ? syncRes.data : null,
          reviewRes.ok ? reviewRes.data : null,
          aiRes.ok ? aiRes.data : null,
        ),
      )
    })

    return () => {
      active = false
      ctrl.abort()
    }
  }, [activeOrg?.id])

  const openDirectorRoom = (event: React.FormEvent) => {
    event.preventDefault()
    const clean = directorRoomInput.trim()
    if (clean) void navigate({ href: `/director/${encodeURIComponent(clean)}` })
  }

  const openHandoffPack = (event: React.FormEvent) => {
    event.preventDefault()
    const clean = handoffTokenInput.trim()
    if (clean) void navigate({ href: `/handoff/${encodeURIComponent(clean)}` })
  }

  const remainingText = Math.max(0, summary.aiGenerateLimit - summary.aiGenerateUsed)

  return (
    <div className="dapp-stack">
      <PageHeader
        eyebrow={activeOrg ? `${activeOrg.name} · Workspace Overview` : 'Studio Overview'}
        title={`Welcome back, ${session?.user.name ?? 'Creator'}`}
        description="Monitor synced Scripts, pending client approvals, live Director Console rooms, and monthly AI quotas."
        badge={
          <StatusPill tone="green" dot>
            AI Quota Healthy · {remainingText} text left · 0 charged on retries
          </StatusPill>
        }
        actions={
          <Link to="/app/studio" className="dapp-btn dapp-btn-primary">
            <ScriptsIcon />
            <span>Write &amp; Sync Script</span>
          </Link>
        }
      />

      <div className="dapp-grid-4">
        <StatCard
          label="Active Scripts"
          value={summary.scriptCount}
          meta="Synced to Mac & iOS Studio Remote"
          action={
            <Link to="/app/studio" className="dapp-btn dapp-btn-secondary dapp-btn-sm">
              Open Scripts Studio
            </Link>
          }
        />
        <StatCard
          label="Pending SHA-256 Approvals"
          value={summary.pendingApprovals}
          meta="Client review & sign-off links"
          action={
            <Link to="/app/studio" className="dapp-btn dapp-btn-secondary dapp-btn-sm">
              Manage Client Links
            </Link>
          }
        />
        <StatCard
          label="Live Director Console Rooms"
          value={summary.liveRooms.length}
          meta="6-digit PIN + IFB producer cues"
        />
        <StatCard
          label={`Monthly AI Quota (${summary.aiTier})`}
          value={`${summary.aiGenerateUsed}/${summary.aiGenerateLimit}`}
          meta={`text runs · ${summary.aiImageUsed}/${summary.aiImageLimit} img`}
          action={
            <Link to="/app/billing" className="dapp-btn dapp-btn-secondary dapp-btn-sm">
              Billing &amp; AI Quotas
            </Link>
          }
        />
      </div>

      <div className="dapp-grid-2">
        <SurfaceCard>
          <div className="dapp-row-between">
            <div className="dapp-row">
              <DirectorIcon />
              <h2 className="dapp-section-title">Join Remote Director Console</h2>
            </div>
            {summary.liveRooms.length > 0 ? (
              <StatusPill tone="green" dot>
                {summary.liveRooms.length} live
              </StatusPill>
            ) : null}
          </div>
          <p className="dapp-muted">
            Connect from any browser to send non-jumpy staged Script edits, IFB producer cues, and Good Take / Retake markers.
          </p>
          {summary.liveRooms.length > 0 ? (
            <div className="dapp-stack-sm">
              {summary.liveRooms.map((room) => (
                <div key={room.roomId} className="dapp-callout">
                  <div className="dapp-row-between">
                    <span className="mono">
                      <strong>{room.roomId}</strong>
                      {room.scriptTitle ? ` · ${room.scriptTitle}` : ''}
                    </span>
                    <Link
                      to="/director/$roomId"
                      params={{ roomId: room.roomId }}
                      className="dapp-btn dapp-btn-primary dapp-btn-sm"
                    >
                      Open Director Console
                    </Link>
                  </div>
                </div>
              ))}
            </div>
          ) : null}
          <form onSubmit={openDirectorRoom} className="dapp-row">
            <input
              type="text"
              placeholder="Room ID (e.g. room_a9f2c1)"
              aria-label="Director Console room ID"
              className="dapp-input mono dapp-grow"
              value={directorRoomInput}
              onChange={(e) => setDirectorRoomInput(e.target.value)}
            />
            <button type="submit" className="dapp-btn dapp-btn-primary">
              Launch Console
            </button>
          </form>
        </SurfaceCard>

        <SurfaceCard>
          <div className="dapp-row">
            <PackageIcon />
            <h2 className="dapp-section-title">Zero-Drift Editor Handoff Pack</h2>
          </div>
          <p className="dapp-muted">
            Open an Editor Handoff token to download rational-timebase FCPXML, EDL, Premiere CSV, SRT, and VTT files.
          </p>
          <form onSubmit={openHandoffPack} className="dapp-row">
            <input
              type="text"
              placeholder="Handoff token"
              aria-label="Editor handoff token"
              className="dapp-input mono dapp-grow"
              value={handoffTokenInput}
              onChange={(e) => setHandoffTokenInput(e.target.value)}
            />
            <button type="submit" className="dapp-btn dapp-btn-secondary">
              Open Pack
            </button>
          </form>
        </SurfaceCard>
      </div>

      <SectionBlock
        title="Quick-Launch Studio Actions"
        description="Jump directly to workspace configuration, device pairing, and subscription controls."
      >
        <SettingsGroup>
          <SectionRow
            layout="inline"
            label="Enterprise SSO, SCIM & Brand Kits"
            description="Configure SAML 2.0 / OIDC identity providers, teams, scoped API keys, and channel pronunciations."
          >
            <Link to="/app/org" className="dapp-btn dapp-btn-secondary dapp-btn-sm">
              Open Organization
            </Link>
          </SectionRow>
          <SectionRow
            layout="inline"
            label="Approve Mac / iOS Device Code"
            description="Authorize a 6-character RFC 8628 sign-in code displayed on Dante macOS or iOS Studio Remote."
          >
            <Link to="/app/security" hash="device-auth" className="dapp-btn dapp-btn-secondary dapp-btn-sm">
              Approve Device Code
            </Link>
          </SectionRow>
          <SectionRow
            layout="inline"
            label="Enterprise NDA Local-Only Policy"
            description="Enforce strictly local media storage and hosted AI guardrails across every studio seat."
          >
            <Link to="/app/security" className="dapp-btn dapp-btn-secondary dapp-btn-sm">
              Review NDA Shield
            </Link>
          </SectionRow>
          <SectionRow
            layout="inline"
            label="Trust Billing & Self-Serve Controls"
            description="Inspect real-time AI quotas, cancel in 1 click, or trigger an instant 14-day renewal refund."
          >
            <Link to="/app/billing" className="dapp-btn dapp-btn-secondary dapp-btn-sm">
              1-Click Cancel &amp; 14-Day Refund
            </Link>
          </SectionRow>
        </SettingsGroup>
      </SectionBlock>
    </div>
  )
}
