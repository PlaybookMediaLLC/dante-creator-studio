import { createFileRoute } from '@tanstack/react-router'
import { useEffect, useRef, useState } from 'react'
import {
  asObj,
  bool,
  CheckIcon,
  ClockIcon,
  CloseIcon,
  ConfirmDialog,
  ExternalLinkIcon,
  formatUtcShort,
  getJson,
  NoticeBanner,
  num,
  PageHeader,
  postJson,
  SectionBlock,
  SectionRow,
  SegmentedMeter,
  SettingsGroup,
  SkeletonRows,
  SparklesIcon,
  StatusPill,
  type StatusPillTone,
  str,
  TabBar,
} from '../components/app'
import { useStudioAppContext } from '../components/studioAppContext'
import { getBillingPageData } from '../server/appSession'

type PlanTierId = 'free' | 'pro' | 'studio' | 'enterprise'
type TierTuple = readonly [PlanTierId, string, string, string, string | null, number, number, readonly string[]]

const TIERS: readonly TierTuple[] = [
  ['free', 'Local Free', '$0 / mo', '$0 / mo', null, 25, 3, [
    'Local macOS & iOS teleprompter',
    'Smart Follow & Classic Auto-Scroll',
    '25 hosted AI text runs + BYOK unlimited',
  ]],
  ['pro', 'Creator Pro', '$15 / mo', '$12 / mo', 'billed $144/yr', 300, 40, [
    'Cross-OS Script Sync & Approval Links',
    '300 AI text + 40 thumbnail renders / mo',
    'Zero-Drift Handoff Packs (FCPXML/EDL)',
  ]],
  ['studio', 'Studio', '$49 / mo', '$39 / mo', 'billed $468/yr', 1200, 150, [
    '16 Channel Brand Kits & Pronunciations',
    'Global Director Console + IFB cues',
    '1,200 AI text + 150 Pro 4K renders / mo',
  ]],
  ['enterprise', 'Enterprise', '$199+ / mo', '$159+ / mo', 'billed annually', 10000, 1000, [
    'SAML 2.0 / OIDC SSO & SCIM 2.0 Sync',
    'Enterprise NDA Local-Only Media Shield',
    '10,000 AI text + 1,000 image runs & Audit Log',
  ]],
]

const RANK: Record<PlanTierId, number> = { free: 0, pro: 1, studio: 2, enterprise: 3 }
const STATUS_META: Record<string, [string, StatusPillTone, boolean]> = {
  active: ['Active', 'green', true],
  trialing: ['Trialing', 'blue', true],
  canceled_at_period_end: ['Cancels at period end', 'amber', true],
  past_due: ['Past due', 'amber', true],
  canceled: ['Canceled', 'neutral', false],
}

interface BillingState {
  tier: PlanTierId
  status: string
  billingPeriod: string
  renewalDate: string | null
  annualReminderDays: number
  byokActive: boolean
  generateUsed: number
  generateLimit: number
  imageUsed: number
  imageLimit: number
  failedRetriesReleased: number
}

const parseTier = (v: unknown): PlanTierId =>
  v === 'creator_pro' || v === 'pro' ? 'pro' : v === 'studio' || v === 'enterprise' ? v : 'free'

function selectLatestRefundableChargeId(raw: unknown): string | null {
  if (!Array.isArray(raw)) return null
  const all: Array<{ id: string; renewal: boolean; ts: number }> = []
  for (const item of raw) {
    const r = asObj(item)
    const id = str(r, 'charge_id', 'chargeId')?.trim()
    if (!r || !id || r.refunded_at || r.refundedAt) continue
    const ts = Date.parse(str(r, 'charged_at', 'chargedAt') ?? '')
    all.push({
      id,
      renewal: str(r, 'billing_reason', 'billingReason') === 'subscription_cycle',
      ts: Number.isFinite(ts) ? ts : 0,
    })
  }
  const pool = all.some((c) => c.renewal) ? all.filter((c) => c.renewal) : all
  pool.sort((a, b) => b.ts - a.ts)
  return pool[0]?.id ?? null
}

const CTRL_RE = /[\u0000-\u0020\u007f]/
function isSafeStripeUrl(raw: string): boolean {
  const s = raw.trim()
  if (!s || CTRL_RE.test(s) || (!s.startsWith('https://checkout.stripe.com/') && !s.startsWith('https://billing.stripe.com/'))) return false
  try {
    const u = new URL(s)
    return u.protocol === 'https:' && !u.username && !u.password && (u.hostname === 'checkout.stripe.com' || u.hostname === 'billing.stripe.com')
  } catch {
    return false
  }
}

const PERIOD_RE = /^(\d{4})-(\d{2})$/
function nextUtcReset(period: string): string {
  const m = PERIOD_RE.exec(period.trim())
  const now = new Date()
  return formatUtcShort(new Date(Date.UTC(m ? Number(m[1]) : now.getUTCFullYear(), m ? Number(m[2]) : now.getUTCMonth() + 1, 1)).toISOString())
}

const cnt = (n: number, one: string, many: string) => `${n.toLocaleString()} ${n === 1 ? one : many}`
const initState = (): BillingState => ({
  tier: 'free',
  status: 'active',
  billingPeriod: new Date().toISOString().slice(0, 7),
  renewalDate: null,
  annualReminderDays: 7,
  byokActive: false,
  generateUsed: 0,
  generateLimit: 25,
  imageUsed: 0,
  imageLimit: 3,
  failedRetriesReleased: 0,
})

function parseBillingSnapshot(
  aiData: unknown,
  billingData: unknown,
): { state: BillingState; cycle: 'monthly' | 'annual'; refundableId: string | null } {
  const base = initState()
  const ai = asObj(aiData)
  const quota = asObj(ai?.quota)
  const gen = asObj(quota?.generate)
  const img = asObj(quota?.image)
  const sub = asObj(billingData)
  const rec = asObj(sub?.billing) ?? sub
  const tier = parseTier(rec?.plan_tier ?? rec?.tier ?? quota?.tier ?? ai?.tier)
  const spec = TIERS.find((t) => t[0] === tier) ?? TIERS[0]
  const rawSt = str(rec, 'billing_status', 'subscription_status', 'status')
  const status =
    rec?.cancel_at_period_end === true && (!rawSt || rawSt === 'active')
      ? 'canceled_at_period_end'
      : rawSt
  return {
    cycle: str(rec, 'billing_cycle', 'billingCycle') === 'annual' ? 'annual' : 'monthly',
    refundableId: selectLatestRefundableChargeId(sub?.charges),
    state: {
      tier,
      status: status ?? base.status,
      billingPeriod: str(quota, 'billingPeriod') ?? base.billingPeriod,
      renewalDate: str(rec, 'renewalDate', 'currentPeriodEnd', 'current_period_end') ?? null,
      annualReminderDays: num(rec, 'annualReminderDays') ?? 7,
      byokActive: bool(ai, 'byokActive') ?? bool(rec, 'byokActive') ?? false,
      generateUsed: num(gen, 'used') ?? num(quota, 'generateUsed') ?? 0,
      generateLimit: num(gen, 'limit') ?? num(quota, 'generateLimit') ?? spec?.[5] ?? 25,
      imageUsed: num(img, 'used') ?? num(quota, 'imageUsed') ?? 0,
      imageLimit: num(img, 'limit') ?? num(quota, 'imageLimit') ?? spec?.[6] ?? 3,
      failedRetriesReleased: num(quota, 'releasedRetries') ?? 0,
    },
  }
}

export const Route = createFileRoute('/app/billing')({
  staleTime: 0,
  loader: () => getBillingPageData(),
  head: () => ({
    meta: [
      { title: 'Billing & AI Quotas — Dante for Creators' },
      { name: 'robots', content: 'noindex, nofollow' },
    ],
  }),
  component: BillingAndQuotaPage,
})

function BillingAndQuotaPage() {
  const initial = Route.useLoaderData()
  const { activeOrg } = useStudioAppContext()
  const initSnap = initial.hydrated ? parseBillingSnapshot(initial.aiData, initial.billingData) : null
  const [b, setB] = useState<BillingState>(() => initSnap?.state ?? initState())
  const [loading, setLoading] = useState(!initial.hydrated)
  const [cycle, setCycle] = useState<'monthly' | 'annual'>(() => initSnap?.cycle ?? 'monthly')
  const [dismissed, setDismissed] = useState(false)
  const [refundableId, setRefundableId] = useState<string | null>(() => initSnap?.refundableId ?? null)
  const [cancelOpen, setCancelOpen] = useState(false)
  const [busy, setBusy] = useState(false)
  const [msg, setMsg] = useState<string | null>(null)
  const [tone, setTone] = useState<'info' | 'success' | 'error'>('info')
  const [receipt, setReceipt] = useState<string | null>(null)
  const epRef = useRef(0)
  const hydratedOrgRef = useRef<string | null | undefined>(
    initial.hydrated ? initial.orgId : undefined,
  )

  useEffect(() => {
    const targetOrg = activeOrg?.id ?? null
    if (hydratedOrgRef.current !== undefined && hydratedOrgRef.current === targetOrg) return
    hydratedOrgRef.current = undefined

    let active = true
    const ep = ++epRef.current
    const ctrl = new AbortController()
    setLoading(true); setB(initState()); setCycle('monthly'); setRefundableId(null); setCancelOpen(false); setReceipt(null); setMsg(null)
    const q = targetOrg ? `?orgId=${encodeURIComponent(targetOrg)}` : ''
    void Promise.all([
      getJson('/api/v1/ai/status', { signal: ctrl.signal }),
      getJson(`/api/v1/billing/status${q}`, { signal: ctrl.signal }),
    ]).then(([aiRes, subRes]) => {
      if (!active || ctrl.signal.aborted || epRef.current !== ep) return
      const snap = parseBillingSnapshot(aiRes.ok ? aiRes.data : null, subRes.ok ? subRes.data : null)
      setRefundableId(snap.refundableId)
      setCycle(snap.cycle)
      setB(snap.state)
      setLoading(false)
    })
    return () => { active = false; ctrl.abort() }
  }, [activeOrg?.id])

  const runAction = async (fn: (ep: number) => Promise<void>) => {
    const ep = epRef.current
    setBusy(true); setMsg(null); setReceipt(null)
    try { await fn(ep) } finally { if (epRef.current === ep) setBusy(false) }
  }

  const openStripe = (kind: 'checkout' | 'portal', tier?: PlanTierId) =>
    void runAction(async (ep) => {
      const fb = kind === 'checkout' ? 'Unable to start Stripe checkout.' : 'Unable to open billing portal.'
      const res = await postJson(
        `/api/v1/billing/${kind}`,
        tier ? { plan_tier: tier, billing_cycle: cycle } : {},
        { fallbackError: fb },
      )
      if (epRef.current !== ep) return
      const url = str(asObj(res.data), 'url', `${kind}_url`, `${kind}Url`)
      if (res.ok && url) {
        if (!isSafeStripeUrl(url)) { setTone('error'); setMsg('Untrusted Stripe URL blocked.'); return }
        window.location.assign(url)
        return
      }
      setTone('error'); setMsg(res.error ?? fb)
    })

  const handleCancel = async () => {
    const ep = epRef.current
    setBusy(true); setMsg(null); setReceipt(null)
    try {
      const fb = 'No active paid subscription to cancel.'
      const res = await postJson('/api/v1/billing/cancel', {}, { fallbackError: fb })
      if (epRef.current !== ep) return
      if (!res.ok) throw new Error(res.error ?? fb)
      setB((p) => ({ ...p, status: 'canceled_at_period_end' }))
      setTone('info')
      setMsg(str(asObj(res.data), 'message') ?? 'Canceled in 1 click. Full access continues until period end.')
      setCancelOpen(false)
    } finally { if (epRef.current === ep) setBusy(false) }
  }

  const handleRefund = () =>
    void runAction(async (ep) => {
      const fb = 'No renewal charge within the last 14 days was found.'
      const res = await postJson(
        '/api/v1/billing/refunds',
        { ...(refundableId ? { charge_id: refundableId } : {}), reason: 'self_serve_14_day_renewal_refund' },
        { fallbackError: fb },
      )
      if (epRef.current !== ep) return
      if (res.ok) {
        setReceipt(str(asObj(res.data), 'refundId', 'refund_id') ?? 'RFND-ISSUED')
        setRefundableId(null); setTone('success')
        setMsg('14-day renewal refund processed immediately.')
      } else { setTone('error'); setMsg(res.error ?? fb) }
    })

  const recTier: PlanTierId | null = b.tier === 'enterprise' ? null : b.tier === 'studio' ? 'enterprise' : 'studio'
  const [statusLabel, statusTone, statusDot] = STATUS_META[b.status] ?? [b.status.replace(/_/g, ' '), 'neutral' as StatusPillTone, false]
  const renewalText = b.renewalDate ? formatUtcShort(b.renewalDate) : null

  return (
    <div className="dapp-stack">
      <PageHeader
        eyebrow="Anti-Dark-Pattern Billing & AI Quota Ledger"
        title="Transparent Usage, 1-Click Cancel & 14-Day Refund"
        description="Track monthly hosted AI metering, compare plans, and cancel or refund directly without contacting support."
        actions={!loading ? (
          <StatusPill tone={b.byokActive ? 'blue' : 'neutral'} dot>
            {b.byokActive ? 'BYOK Active — 0 Platform Credits Used' : 'Dante Hosted AI'}
          </StatusPill>
        ) : null}
      />

      {cycle === 'monthly' && !dismissed ? (
        <div role="status" className="dapp-savings-strip">
          <div className="dapp-flex dapp-gap-2 dapp-grow">
            <SparklesIcon width={15} height={15} />
            <span><strong>Save 20% with annual billing</strong> · {b.annualReminderDays}-day advance email reminder before every renewal</span>
          </div>
          <div className="dapp-flex dapp-gap-2">
            <button type="button" className="dapp-btn dapp-btn-secondary dapp-btn-sm" onClick={() => setCycle('annual')}>Switch to Annual</button>
            <button type="button" className="cs-is cs-g" aria-label="Dismiss annual billing banner" onClick={() => setDismissed(true)}><CloseIcon /></button>
          </div>
        </div>
      ) : null}

      {msg ? <NoticeBanner tone={receipt ? 'success' : tone}>{msg}{receipt ? ` (Receipt: ${receipt})` : ''}</NoticeBanner> : null}

      <SectionBlock
        title={`Real-Time Monthly AI Quota Ledger (${b.billingPeriod})`}
        actions={<span className="dapp-mono-pill dapp-gap-2 tabular"><ClockIcon width={13} height={13} /><span>Resets {nextUtcReset(b.billingPeriod)}</span></span>}
      >
        <SettingsGroup>
          {loading ? <SectionRow layout="stacked"><SkeletonRows rows={3} /></SectionRow> : (
            <>
              <SectionRow layout="inline" label="Text Generation (Scripts, Hooks, Speakability)" description={`${cnt(Math.max(0, b.generateLimit - b.generateUsed), 'run', 'runs')} remaining this cycle`}>
                <SegmentedMeter value={b.generateUsed} max={b.generateLimit} meta={`${b.generateUsed.toLocaleString()} / ${b.generateLimit.toLocaleString()}`} ariaLabel="Text generation monthly quota" />
              </SectionRow>
              <SectionRow layout="inline" label="Thumbnail & Concept Images" description={`${cnt(Math.max(0, b.imageLimit - b.imageUsed), 'run', 'runs')} remaining this cycle`}>
                <SegmentedMeter value={b.imageUsed} max={b.imageLimit} meta={`${b.imageUsed.toLocaleString()} / ${b.imageLimit.toLocaleString()}`} ariaLabel="Thumbnail and concept image monthly quota" />
              </SectionRow>
              <SectionRow layout="inline" label="0-Charge Retry Guarantee" description={`429/5xx errors, timeouts, and safety blocks auto-release with 0 units charged (${cnt(b.failedRetriesReleased, 'retry', 'retries')} released).`}>
                <StatusPill tone="green" dot>Protected</StatusPill>
              </SectionRow>
            </>
          )}
        </SettingsGroup>
      </SectionBlock>

      <SectionBlock
        title="Plan Tiers"
        description="Switch cadence or upgrade your workspace tier at any time."
        actions={
          <TabBar
            ariaLabel="Billing cycle"
            variant="pill"
            value={cycle}
            onChange={(id) => setCycle(id === 'annual' ? 'annual' : 'monthly')}
            items={[{ id: 'monthly', label: 'Monthly' }, { id: 'annual', label: 'Annual · Save 20%' }]}
          />
        }
      >
        <div className="dapp-grid-4">
          {TIERS.map(([id, name, mo, yr, yrCap, , , highlights]) => {
            const isCurrent = !loading && id === b.tier
            const isRec = !loading && !isCurrent && id === recTier
            const caption = cycle === 'annual' && yrCap ? yrCap : id === 'free' ? 'Free forever · local-first' : 'billed monthly'
            return (
              <article key={id} className={`dapp-plan-card${isCurrent ? ' dapp-tier-current' : isRec ? ' dapp-tier-rec' : ''}`}>
                <div className="dapp-stack-sm">
                  <div className="dapp-row-between">
                    <span className="dapp-row-label">{name}</span>
                    {isCurrent ? <StatusPill tone="neutral">Current Plan</StatusPill> : isRec ? <StatusPill tone="blue">Recommended</StatusPill> : null}
                  </div>
                  <div>
                    <div className="dapp-stat-value">{cycle === 'annual' ? yr : mo}</div>
                    <div className="dapp-muted tabular">{caption}</div>
                  </div>
                  <div className="dapp-field">
                    {highlights.map((h) => (
                      <div key={h} className="dapp-flex dapp-gap-2 dapp-muted"><CheckIcon width={14} height={14} /><span>{h}</span></div>
                    ))}
                  </div>
                </div>
                {!isCurrent && id !== 'free' ? (
                  <button
                    type="button"
                    className={`dapp-btn dapp-btn-block ${isRec ? 'dapp-btn-primary' : 'dapp-btn-secondary'}`}
                    disabled={loading || busy}
                    onClick={() => openStripe('checkout', id)}
                  >
                    {RANK[id] > RANK[b.tier] ? `Upgrade to ${name}` : `Switch to ${name}`}
                  </button>
                ) : null}
              </article>
            )
          })}
        </div>
      </SectionBlock>

      <SectionBlock
        title="Anti-Dark-Pattern Subscription Controls"
        description={`No phone calls or retention surveys. We email you ${b.annualReminderDays} days before every annual renewal.`}
        actions={!loading ? (
          <>
            <StatusPill tone={statusTone} dot={statusDot}>{statusLabel}</StatusPill>
            {renewalText ? <span className="dapp-mono-pill tabular">{b.status === 'canceled_at_period_end' ? `Access until ${renewalText}` : `Next billing ${renewalText}`}</span> : null}
          </>
        ) : null}
      >
        <SettingsGroup>
          {loading ? <SectionRow layout="stacked"><SkeletonRows rows={3} /></SectionRow> : (
            <>
              <SectionRow layout="inline" label="Billing Portal & Invoices" description="Download invoices, update payment methods, or review statements in Stripe.">
                <button type="button" className="dapp-btn dapp-btn-primary" disabled={busy} onClick={() => openStripe('portal')}>
                  <span>Manage Billing &amp; Invoices</span><ExternalLinkIcon />
                </button>
              </SectionRow>
              <SectionRow
                layout="inline"
                label={
                  <span className="dapp-flex dapp-gap-2 dapp-wrap">
                    <span>14-Day Renewal Refund</span>
                    <StatusPill tone={refundableId ? 'green' : 'neutral'} dot={Boolean(refundableId)}>
                      {refundableId ? 'Refundable renewal found' : '14-day policy'}
                    </StatusPill>
                  </span>
                }
                description="Self-serve refund for any renewal charge within the last 14 days."
              >
                <button type="button" className="dapp-btn dapp-btn-secondary" disabled={busy} onClick={handleRefund}>
                  1-Click Self-Serve 14-Day Refund
                </button>
              </SectionRow>
              <SectionRow layout="inline" label="Instant Cancellation" description="Cancel in 1 click while keeping full access through period end.">
                <button type="button" className="dapp-btn dapp-btn-danger" disabled={busy || b.status === 'canceled_at_period_end' || b.status === 'canceled'} onClick={() => setCancelOpen(true)}>
                  {b.status === 'canceled' ? 'Subscription Canceled' : b.status === 'canceled_at_period_end' ? 'Cancellation Scheduled' : '1-Click Cancel Subscription'}
                </button>
              </SectionRow>
            </>
          )}
        </SettingsGroup>
      </SectionBlock>

      <ConfirmDialog
        open={cancelOpen}
        title="Cancel subscription?"
        description={<>Full access continues until <strong>{renewalText ?? 'period end'}</strong>, then reverts to Local Free with zero data loss.</>}
        confirmLabel="Cancel Subscription"
        cancelLabel="Keep Plan"
        tone="danger"
        onConfirm={handleCancel}
        onCancel={() => setCancelOpen(false)}
      />
    </div>
  )
}
