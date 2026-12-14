import { createFileRoute } from '@tanstack/react-router'
import { useEffect, useState } from 'react'
import { appUi, useStudioAppContext } from '../components/studioAppContext'

type PlanTierId = 'free' | 'pro' | 'studio' | 'enterprise'

interface PlanTierSpec {
  id: PlanTierId
  name: string
  price: string
  generateLimit: number
  imageLimit: number
  highlights: string[]
}

const PLAN_TIERS: PlanTierSpec[] = [
  {
    id: 'free',
    name: 'Local Free',
    price: '$0 / mo',
    generateLimit: 25,
    imageLimit: 3,
    highlights: [
      'Full local macOS & iOS teleprompter',
      'Smart Follow & Classic Auto-Scroll',
      '25 hosted AI text runs + BYOK unlimited',
    ],
  },
  {
    id: 'pro',
    name: 'Creator Pro',
    price: '$15 / mo',
    generateLimit: 300,
    imageLimit: 40,
    highlights: [
      'Cross-OS Script Sync & Client Approval Links',
      '300 AI text runs + 40 thumbnail renders / mo',
      'Zero-Drift Editor Handoff Packs (FCPXML/EDL)',
    ],
  },
  {
    id: 'studio',
    name: 'Studio',
    price: '$49 / mo',
    generateLimit: 1200,
    imageLimit: 150,
    highlights: [
      'Up to 16 Channel Brand Kits & Pronunciations',
      'Global Remote Director Console + IFB cues',
      '1,200 AI text + 150 Pro 4K image runs / mo',
    ],
  },
  {
    id: 'enterprise',
    name: 'Enterprise',
    price: '$199+ / mo',
    generateLimit: 10000,
    imageLimit: 1000,
    highlights: [
      'SAML 2.0 / OIDC SSO & SCIM 2.0 Directory Sync',
      'Enterprise NDA Local-Only Media Shield',
      '10,000 AI text + 1,000 image runs & Audit Log',
    ],
  },
]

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

function asObj(v: unknown): Record<string, unknown> | null {
  return typeof v === 'object' && v !== null && !Array.isArray(v)
    ? (v as Record<string, unknown>)
    : null
}

function parseTier(raw: unknown): PlanTierId {
  if (raw === 'creator_pro' || raw === 'pro') return 'pro'
  if (raw === 'studio' || raw === 'enterprise') return raw
  return 'free'
}

function selectLatestRefundableChargeId(chargesRaw: unknown): string | null {
  if (!Array.isArray(chargesRaw)) return null
  const candidates: Array<{ chargeId: string; isRenewal: boolean; chargedAtMs: number }> = []
  for (const item of chargesRaw) {
    const rec = asObj(item)
    if (!rec) continue
    const chargeId =
      typeof rec.charge_id === 'string'
        ? rec.charge_id.trim()
        : typeof rec.chargeId === 'string'
          ? rec.chargeId.trim()
          : ''
    if (!chargeId) continue
    if (rec.refunded_at || rec.refundedAt) continue
    const reason =
      typeof rec.billing_reason === 'string'
        ? rec.billing_reason
        : typeof rec.billingReason === 'string'
          ? rec.billingReason
          : ''
    const chargedAtRaw =
      typeof rec.charged_at === 'string'
        ? rec.charged_at
        : typeof rec.chargedAt === 'string'
          ? rec.chargedAt
          : ''
    const parsedTime = chargedAtRaw ? Date.parse(chargedAtRaw) : 0
    candidates.push({
      chargeId,
      isRenewal: reason === 'subscription_cycle',
      chargedAtMs: Number.isFinite(parsedTime) ? parsedTime : 0,
    })
  }
  const renewals = candidates.filter((c) => c.isRenewal)
  const pool = renewals.length > 0 ? renewals : candidates
  if (pool.length === 0) return null
  pool.sort((a, b) => b.chargedAtMs - a.chargedAtMs)
  return pool[0]?.chargeId ?? null
}

const STRIPE_URL_CTRL_RE = /[\u0000-\u0020\u007f]/

function isSafeStripeUrl(raw: string): boolean {
  const trimmed = raw.trim()
  if (!trimmed || STRIPE_URL_CTRL_RE.test(trimmed)) return false
  if (
    !trimmed.startsWith('https://checkout.stripe.com/') &&
    !trimmed.startsWith('https://billing.stripe.com/')
  ) {
    return false
  }
  try {
    const parsed = new URL(trimmed)
    return (
      parsed.protocol === 'https:' &&
      !parsed.username &&
      !parsed.password &&
      (parsed.hostname === 'checkout.stripe.com' || parsed.hostname === 'billing.stripe.com')
    )
  } catch {
    return false
  }
}

export const Route = createFileRoute('/app/billing')({
  head: () => ({
    meta: [
      { title: 'Billing & AI Quotas — Dante for Creators' },
      { name: 'robots', content: 'noindex, nofollow' },
    ],
  }),
  component: BillingAndQuotaPage,
})

function createDefaultBillingState(): BillingState {
  return {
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
  }
}

function BillingAndQuotaPage() {
  const { activeOrg } = useStudioAppContext()
  const [billing, setBilling] = useState<BillingState>(createDefaultBillingState)
  const [billingCycle, setBillingCycle] = useState<'monthly' | 'annual'>('monthly')
  const [latestRefundableChargeId, setLatestRefundableChargeId] = useState<string | null>(null)
  const [busy, setBusy] = useState(false)
  const [statusMsg, setStatusMsg] = useState<string | null>(null)
  const [refundReceipt, setRefundReceipt] = useState<string | null>(null)

  useEffect(() => {
    let active = true
    const controller = new AbortController()
    setBilling(createDefaultBillingState())
    setLatestRefundableChargeId(null)
    setRefundReceipt(null)
    setStatusMsg(null)

    const orgQuery = activeOrg?.id ? `?orgId=${encodeURIComponent(activeOrg.id)}` : ''
    Promise.all([
      fetch('/api/v1/ai/status', {
        credentials: 'include',
        cache: 'no-store',
        signal: controller.signal,
      })
        .then((r) => (r.ok ? r.json() : null))
        .catch(() => null),
      fetch(`/api/v1/billing/status${orgQuery}`, {
        credentials: 'include',
        cache: 'no-store',
        signal: controller.signal,
      })
        .then((r) => (r.ok ? r.json() : null))
        .catch(() => null),
    ]).then(([aiData, subData]) => {
      if (!active || controller.signal.aborted) return
      const aiObj = asObj(aiData)
      const quota = asObj(aiObj?.quota)
      const genQuota = asObj(quota?.generate)
      const imgQuota = asObj(quota?.image)
      const subObj = asObj(subData)
      const billingRec = asObj(subObj?.billing) ?? subObj
      const tier = parseTier(
        billingRec?.plan_tier ?? billingRec?.tier ?? quota?.tier ?? aiObj?.tier,
      )
      const spec = PLAN_TIERS.find((p) => p.id === tier) ?? PLAN_TIERS[0]
      setLatestRefundableChargeId(selectLatestRefundableChargeId(subObj?.charges))
      const rawStatus =
        typeof billingRec?.billing_status === 'string'
          ? billingRec.billing_status
          : typeof billingRec?.subscription_status === 'string'
            ? billingRec.subscription_status
            : typeof billingRec?.status === 'string'
              ? billingRec.status
              : null
      const effectiveStatus =
        billingRec?.cancel_at_period_end === true && (!rawStatus || rawStatus === 'active')
          ? 'canceled_at_period_end'
          : rawStatus
      setBilling((prev) => ({
        tier,
        status: effectiveStatus ?? prev.status,
        billingPeriod:
          typeof quota?.billingPeriod === 'string'
            ? quota.billingPeriod
            : prev.billingPeriod,
        renewalDate:
          typeof billingRec?.renewalDate === 'string'
            ? billingRec.renewalDate
            : typeof billingRec?.currentPeriodEnd === 'string'
              ? billingRec.currentPeriodEnd
              : typeof billingRec?.current_period_end === 'string'
                ? billingRec.current_period_end
                : null,
        annualReminderDays:
          typeof billingRec?.annualReminderDays === 'number'
            ? billingRec.annualReminderDays
            : 7,
        byokActive: Boolean(aiObj?.byokActive ?? billingRec?.byokActive),
        generateUsed:
          typeof genQuota?.used === 'number'
            ? genQuota.used
            : typeof quota?.generateUsed === 'number'
              ? quota.generateUsed
              : 0,
        generateLimit:
          typeof genQuota?.limit === 'number'
            ? genQuota.limit
            : typeof quota?.generateLimit === 'number'
              ? quota.generateLimit
              : (spec?.generateLimit ?? 25),
        imageUsed:
          typeof imgQuota?.used === 'number'
            ? imgQuota.used
            : typeof quota?.imageUsed === 'number'
              ? quota.imageUsed
              : 0,
        imageLimit:
          typeof imgQuota?.limit === 'number'
            ? imgQuota.limit
            : typeof quota?.imageLimit === 'number'
              ? quota.imageLimit
              : (spec?.imageLimit ?? 3),
        failedRetriesReleased:
          typeof quota?.releasedRetries === 'number' ? quota.releasedRetries : 0,
      }))
    })
    return () => {
      active = false
      controller.abort()
    }
  }, [activeOrg?.id])

  const handleCheckout = async (planTier: PlanTierId) => {
    setBusy(true)
    setStatusMsg(null)
    try {
      const res = await fetch('/api/v1/billing/checkout', {
        method: 'POST',
        credentials: 'include',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({
          plan_tier: planTier,
          billing_cycle: billingCycle,
        }),
      })
      const payload: unknown = await res.json().catch(() => null)
      const rec = asObj(payload)
      const rawUrl =
        typeof rec?.url === 'string'
          ? rec.url
          : typeof rec?.checkout_url === 'string'
            ? rec.checkout_url
            : typeof rec?.checkoutUrl === 'string'
              ? rec.checkoutUrl
              : null
      if (res.ok && rawUrl) {
        if (!isSafeStripeUrl(rawUrl)) {
          setStatusMsg('Received an untrusted checkout URL. Redirect blocked for your safety.')
          return
        }
        window.location.assign(rawUrl)
        return
      }
      setStatusMsg(
        typeof asObj(rec?.error)?.message === 'string'
          ? String(asObj(rec?.error)?.message)
          : 'Unable to start Stripe checkout right now.',
      )
    } catch {
      setStatusMsg('Network error while starting Stripe checkout.')
    } finally {
      setBusy(false)
    }
  }

  const handleBillingPortal = async () => {
    setBusy(true)
    setStatusMsg(null)
    try {
      const res = await fetch('/api/v1/billing/portal', {
        method: 'POST',
        credentials: 'include',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({}),
      })
      const payload: unknown = await res.json().catch(() => null)
      const rec = asObj(payload)
      const rawUrl =
        typeof rec?.url === 'string'
          ? rec.url
          : typeof rec?.portal_url === 'string'
            ? rec.portal_url
            : typeof rec?.portalUrl === 'string'
              ? rec.portalUrl
              : null
      if (res.ok && rawUrl) {
        if (!isSafeStripeUrl(rawUrl)) {
          setStatusMsg('Received an untrusted billing portal URL. Redirect blocked for your safety.')
          return
        }
        window.location.assign(rawUrl)
        return
      }
      setStatusMsg(
        typeof asObj(rec?.error)?.message === 'string'
          ? String(asObj(rec?.error)?.message)
          : 'Unable to open Stripe billing portal right now.',
      )
    } catch {
      setStatusMsg('Network error while opening Stripe billing portal.')
    } finally {
      setBusy(false)
    }
  }

  const handleOneClickCancel = async () => {
    setBusy(true)
    setStatusMsg(null)
    try {
      const res = await fetch('/api/v1/billing/cancel', {
        method: 'POST',
        credentials: 'include',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({}),
      })
      const payload: unknown = await res.json().catch(() => null)
      const rec = asObj(payload)
      if (res.ok) {
        setBilling((prev) => ({ ...prev, status: 'canceled_at_period_end' }))
        setStatusMsg(
          typeof rec?.message === 'string'
            ? rec.message
            : 'Subscription canceled in 1 click. You keep full access until the end of your current billing period.',
        )
      } else {
        setStatusMsg(
          typeof asObj(rec?.error)?.message === 'string'
            ? String(asObj(rec?.error)?.message)
            : 'No active paid subscription to cancel, or billing service is offline.',
        )
      }
    } catch {
      setStatusMsg('Network error while canceling subscription.')
    } finally {
      setBusy(false)
    }
  }

  const handleSelfServeRefund = async () => {
    setBusy(true)
    setStatusMsg(null)
    setRefundReceipt(null)
    try {
      const res = await fetch('/api/v1/billing/refunds', {
        method: 'POST',
        credentials: 'include',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({
          ...(latestRefundableChargeId ? { charge_id: latestRefundableChargeId } : {}),
          reason: 'self_serve_14_day_renewal_refund',
        }),
      })
      const payload: unknown = await res.json().catch(() => null)
      const rec = asObj(payload)
      if (res.ok) {
        const id =
          typeof rec?.refundId === 'string'
            ? rec.refundId
            : typeof rec?.refund_id === 'string'
              ? rec.refund_id
              : 'RFND-ISSUED'
        setRefundReceipt(id)
        setStatusMsg(
          '14-day renewal refund processed immediately. No support ticket or retention survey required.',
        )
      } else {
        setStatusMsg(
          typeof asObj(rec?.error)?.message === 'string'
            ? String(asObj(rec?.error)?.message)
            : 'No renewal charge within the last 14 days was found for this workspace.',
        )
      }
    } catch {
      setStatusMsg('Network error while requesting 14-day renewal refund.')
    } finally {
      setBusy(false)
    }
  }

  const genPct = Math.min(
    100,
    Math.round((billing.generateUsed / Math.max(1, billing.generateLimit)) * 100),
  )
  const imgPct = Math.min(
    100,
    Math.round((billing.imageUsed / Math.max(1, billing.imageLimit)) * 100),
  )

  return (
    <div style={appUi.stack}>
      <header style={appUi.card}>
        <div style={appUi.rowBetween}>
          <div>
            <p className="eyebrow" style={{ margin: 0 }}>
              Anti-Dark-Pattern Billing &amp; AI Quota Ledger
            </p>
            <h1 style={{ fontSize: 'var(--text-xl)', marginTop: 4 }}>
              Transparent Usage, 1-Click Cancel &amp; 14-Day Refund
            </h1>
          </div>
          <div style={appUi.row}>
            <span className="badge badge-green">
              {billing.annualReminderDays}-Day Annual Renewal Reminder Active
            </span>
            <span className={billing.byokActive ? 'badge badge-ink' : 'badge'}>
              {billing.byokActive ? 'BYOK Mode Active (0 Dante Quota Used)' : 'Dante Hosted AI'}
            </span>
          </div>
        </div>
        {statusMsg && (
          <p role="status" style={appUi.statusBanner}>
            {statusMsg}
            {refundReceipt ? ` (Receipt: ${refundReceipt})` : ''}
          </p>
        )}
      </header>

      <section style={appUi.card}>
        <div style={appUi.rowBetween}>
          <h2 style={{ fontSize: 'var(--text-lg)' }}>
            Real-Time Monthly AI Quota Meter ({billing.billingPeriod})
          </h2>
          <span className="badge badge-green">
            0 units charged for failed or safety-blocked retries
          </span>
        </div>

        <div className="grid grid-2">
          <div className="well" style={{ display: 'grid', gap: 8 }}>
            <div style={appUi.rowBetween}>
              <strong>Text Generation (Scripts, Hooks, Speakability)</strong>
              <span className="mono tabular">
                {billing.generateUsed} / {billing.generateLimit}
              </span>
            </div>
            <div
              role="progressbar"
              aria-label="Monthly AI text generation quota"
              aria-valuenow={billing.generateUsed}
              aria-valuemin={0}
              aria-valuemax={billing.generateLimit}
              style={{
                height: 8,
                borderRadius: 'var(--radius-pill)',
                background: 'var(--fill-hover)',
                overflow: 'hidden',
              }}
            >
              <div
                style={{
                  width: `${genPct}%`,
                  height: '100%',
                  background: 'var(--accent)',
                }}
              />
            </div>
          </div>

          <div className="well" style={{ display: 'grid', gap: 8 }}>
            <div style={appUi.rowBetween}>
              <strong>Thumbnail &amp; Concept Images</strong>
              <span className="mono tabular">
                {billing.imageUsed} / {billing.imageLimit}
              </span>
            </div>
            <div
              role="progressbar"
              aria-label="Monthly AI image generation quota"
              aria-valuenow={billing.imageUsed}
              aria-valuemin={0}
              aria-valuemax={billing.imageLimit}
              style={{
                height: 8,
                borderRadius: 'var(--radius-pill)',
                background: 'var(--fill-hover)',
                overflow: 'hidden',
              }}
            >
              <div
                style={{
                  width: `${imgPct}%`,
                  height: '100%',
                  background: 'var(--fg)',
                }}
              />
            </div>
          </div>
        </div>

        <p className="text-secondary" style={{ fontSize: 'var(--text-xs)' }}>
          Idempotent atomic quota ledger guarantee: upstream 429/5xx errors, network timeouts, and safety-blocked candidates automatically release their pre-reservation with{' '}
          <strong>0 units charged</strong> ({billing.failedRetriesReleased} retries auto-released this cycle).
        </p>
      </section>

      <section style={appUi.card}>
        <div style={appUi.rowBetween}>
          <h2 style={{ fontSize: 'var(--text-lg)' }}>Plan Tiers</h2>
          <div className="segmented" role="group" aria-label="Billing cycle">
            <button
              type="button"
              aria-pressed={billingCycle === 'monthly'}
              onClick={() => setBillingCycle('monthly')}
            >
              Monthly
            </button>
            <button
              type="button"
              aria-pressed={billingCycle === 'annual'}
              onClick={() => setBillingCycle('annual')}
            >
              Annual
            </button>
          </div>
        </div>
        <div className="grid grid-4">
          {PLAN_TIERS.map((plan) => {
            const isCurrent = plan.id === billing.tier
            return (
              <article
                key={plan.id}
                className="panel"
                style={{
                  display: 'grid',
                  gap: 10,
                  alignContent: 'start',
                  boxShadow: isCurrent ? 'var(--border-inset-strong)' : 'var(--border-inset)',
                }}
              >
                <div style={appUi.rowBetween}>
                  <strong>{plan.name}</strong>
                  {isCurrent && <span className="badge badge-ink">Current</span>}
                </div>
                <div className="tabular" style={{ fontSize: 'var(--text-xl)', fontWeight: 500 }}>
                  {plan.price}
                </div>
                <ul
                  style={{
                    paddingLeft: 16,
                    display: 'grid',
                    gap: 4,
                    fontSize: 'var(--text-xs)',
                    color: 'var(--text-secondary)',
                  }}
                >
                  {plan.highlights.map((item) => (
                    <li key={item}>{item}</li>
                  ))}
                </ul>
                {!isCurrent && plan.id !== 'free' && (
                  <button
                    type="button"
                    className="btn btn-sm btn-ink btn-block"
                    disabled={busy}
                    onClick={() => void handleCheckout(plan.id)}
                  >
                    Upgrade to {plan.name}
                  </button>
                )}
              </article>
            )
          })}
        </div>
      </section>

      <section style={appUi.card}>
        <div style={appUi.rowBetween}>
          <h2 style={{ fontSize: 'var(--text-lg)' }}>Anti-Dark-Pattern Subscription Controls</h2>
          <span className="badge">
            Status: {billing.status}
            {billing.renewalDate ? ` · Renews ${billing.renewalDate}` : ''}
          </span>
        </div>
        <p className="text-secondary">
          No phone calls, no hidden retention flows, and no surprise annual charges. We email you 7 days before every annual renewal and offer instant self-serve cancellation and 14-day renewal refunds.
        </p>
        <div style={appUi.row}>
          <button
            type="button"
            className="btn btn-raised"
            disabled={busy}
            onClick={() => void handleBillingPortal()}
          >
            Manage Billing &amp; Invoices
          </button>
          <button
            type="button"
            className="btn btn-raised"
            disabled={busy}
            onClick={() => void handleOneClickCancel()}
          >
            1-Click Cancel Subscription
          </button>
          <button
            type="button"
            className="btn btn-ink"
            disabled={busy}
            onClick={() => void handleSelfServeRefund()}
          >
            1-Click Self-Serve 14-Day Renewal Refund
          </button>
        </div>
      </section>
    </div>
  )
}
