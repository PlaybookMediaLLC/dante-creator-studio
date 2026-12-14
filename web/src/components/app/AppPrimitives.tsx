import { Link } from '@tanstack/react-router'
import { type CSSProperties, type ReactNode, useEffect, useId, useRef, useState } from 'react'
import { ArrowLeftIcon, CheckIcon, ChevronDownIcon, CopyIcon, DanteMark } from './AppIcons'

const cn = (base: string, extra?: string) => (extra ? `${base} ${extra}` : base)

export interface PageHeaderProps {
  eyebrow?: ReactNode
  title: ReactNode
  description?: ReactNode
  badge?: ReactNode
  actions?: ReactNode
}

export function PageHeader({ eyebrow, title, description, badge, actions }: PageHeaderProps) {
  return (
    <header className="p-hd">
      <div>
        {eyebrow ? <div className="dapp-eyebrow">{eyebrow}</div> : null}
        <div className="dapp-row"><h1>{title}</h1>{badge}</div>
        {description ? <p>{description}</p> : null}
      </div>
      {actions ? <div className="dapp-row dapp-gap-2">{actions}</div> : null}
    </header>
  )
}

export interface SectionBlockProps {
  id?: string
  title: ReactNode
  description?: ReactNode
  actions?: ReactNode
  children: ReactNode
}

export function SectionBlock({ id, title, description, actions, children }: SectionBlockProps) {
  return (
    <section id={id} className="dapp-stack-sm">
      <div className="p-sh">
        <div>
          <h2 className="dapp-section-title">{title}</h2>
          {description ? <p className="dapp-section-desc">{description}</p> : null}
        </div>
        {actions ? <div className="dapp-row dapp-gap-2">{actions}</div> : null}
      </div>
      {children}
    </section>
  )
}

export interface SurfaceCardProps {
  id?: string
  padding?: 'sm' | 'md' | 'none'
  tone?: 'default' | 'subtle' | 'danger'
  className?: string
  style?: CSSProperties
  children: ReactNode
}

export function SurfaceCard({ id, padding = 'md', tone = 'default', className, style, children }: SurfaceCardProps) {
  const pad = padding === 'sm' ? ' p-sm' : padding === 'none' ? ' p-0' : ''
  const t = tone === 'subtle' ? ' p-sub' : tone === 'danger' ? ' p-dng' : ''
  return <div id={id} className={cn(`dapp-card${pad}${t}`, className)} style={style}>{children}</div>
}

export interface SettingsGroupProps {
  id?: string
  className?: string
  style?: CSSProperties
  children: ReactNode
}

export function SettingsGroup({ id, className, style, children }: SettingsGroupProps) {
  return <div id={id} className={cn('p-sg', className)} style={style}>{children}</div>
}

export interface SectionRowProps {
  label?: ReactNode
  description?: ReactNode
  layout?: 'split' | 'inline' | 'stacked'
  className?: string
  children: ReactNode
}

export function SectionRow({ label, description, layout = 'split', className, children }: SectionRowProps) {
  const lay = layout === 'split' ? ' s' : layout === 'inline' ? ' i' : ''
  return (
    <div className={cn(`p-sr${lay}`, className)}>
      {label || description ? (
        <div className="c">
          {label ? <div className="dapp-row-label">{label}</div> : null}
          {description ? <div className="dapp-muted">{description}</div> : null}
        </div>
      ) : null}
      <div className={layout === 'inline' ? 'dapp-row' : 'b'}>{children}</div>
    </div>
  )
}

export interface StatCardProps {
  label: ReactNode
  value: ReactNode
  meta?: ReactNode
  action?: ReactNode
}

export function StatCard({ label, value, meta, action }: StatCardProps) {
  return (
    <div className="p-st">
      <div className="dapp-label">{label}</div>
      <div className="dapp-stat-value">{value}</div>
      {meta ? <small>{meta}</small> : null}
      {action ? <div>{action}</div> : null}
    </div>
  )
}

export type StatusPillTone = 'neutral' | 'green' | 'blue' | 'amber' | 'red'
const PILL_TONE: Record<StatusPillTone, string> = { neutral: 'n', green: 'g', blue: 'b', amber: 'a', red: 'r' }

export interface StatusPillProps {
  tone?: StatusPillTone
  dot?: boolean
  className?: string
  children: ReactNode
}

export function StatusPill({ tone = 'neutral', dot = false, className, children }: StatusPillProps) {
  return (
    <span className={cn(`p-pl ${PILL_TONE[tone]}`, className)}>
      {dot ? <i aria-hidden="true" /> : null}
      <span>{children}</span>
    </span>
  )
}

export interface NoticeBannerProps {
  tone?: 'info' | 'success' | 'error'
  role?: 'status' | 'alert'
  action?: ReactNode
  children: ReactNode
}

export function NoticeBanner({ tone = 'info', role, action, children }: NoticeBannerProps) {
  return (
    <div role={role ?? (tone === 'error' ? 'alert' : 'status')} className={`dapp-row-between p-bn ${tone[0]}`}>
      <div className="dapp-grow">{children}</div>
      {action ? <div className="dapp-row">{action}</div> : null}
    </div>
  )
}

export interface EmptyStateProps {
  icon?: ReactNode
  title: ReactNode
  description: ReactNode
  action?: ReactNode
}

export function EmptyState({ icon, title, description, action }: EmptyStateProps) {
  return (
    <div className="p-em">
      {icon ? <div className="p-emi cs-g">{icon}</div> : null}
      <h3>{title}</h3>
      <p className="dapp-muted">{description}</p>
      {action ? <div>{action}</div> : null}
    </div>
  )
}

export interface DataTableProps {
  headers: string[]
  className?: string
  children: ReactNode
}

export function DataTable({ headers, className, children }: DataTableProps) {
  return (
    <div className={cn('p-tw', className)}>
      <table>
        <thead><tr>{headers.map((h) => <th key={h} scope="col">{h}</th>)}</tr></thead>
        <tbody>{children}</tbody>
      </table>
    </div>
  )
}

export interface TabBarItem {
  id: string
  label: string
  badge?: string | number
}

export interface TabBarProps {
  ariaLabel: string
  value: string
  onChange: (id: string) => void
  items: TabBarItem[]
  variant?: 'underline' | 'pill'
  fullWidth?: boolean
}

export function TabBar({ ariaLabel, value, onChange, items, variant = 'underline', fullWidth = false }: TabBarProps) {
  return (
    <div className={`dapp-tabs dapp-tabs-${variant}${fullWidth ? ' is-full' : ''}`} role="tablist" aria-label={ariaLabel}>
      {items.map((item) => (
        <button key={item.id} type="button" role="tab" aria-selected={value === item.id} onClick={() => onChange(item.id)}>
          <span>{item.label}</span>
          {item.badge !== undefined ? <span className="p-tb">{item.badge}</span> : null}
        </button>
      ))}
    </div>
  )
}

export interface ProgressBarProps {
  label: ReactNode
  value: number
  max: number
  meta?: ReactNode
  tone?: 'accent' | 'ink'
}

export function ProgressBar({ label, value, max, meta, tone = 'ink' }: ProgressBarProps) {
  const labelId = useId()
  const pct = Math.max(0, Math.min(100, Math.round((value / (max > 0 ? max : 1)) * 100)))
  return (
    <div className="p-pg">
      <div><span id={labelId} className="dapp-row-label">{label}</span><span className="dapp-muted tabular">{meta ?? `${value} / ${max}`}</span></div>
      <div className="p-pgt" role="progressbar" aria-labelledby={labelId} aria-valuenow={value} aria-valuemin={0} aria-valuemax={max}>
        <i className={tone === 'accent' ? 'a' : undefined} style={{ width: `${pct}%` }} />
      </div>
    </div>
  )
}

export interface ToggleSwitchProps {
  checked: boolean
  onChange: (next: boolean) => void
  disabled?: boolean
  ariaLabel: string
  id?: string
  stateText?: string
}

export function ToggleSwitch({ checked, onChange, disabled, ariaLabel, id, stateText }: ToggleSwitchProps) {
  return (
    <span className="dapp-flex dapp-gap-2">
      {stateText ? <span className="dapp-muted">{stateText}</span> : null}
      <button id={id} type="button" role="switch" aria-checked={checked} aria-label={ariaLabel} disabled={disabled} className="p-sw" onClick={() => onChange(!checked)}>
        <i aria-hidden="true" />
      </button>
    </span>
  )
}

export interface CopyButtonProps {
  value: string
  label?: string
  copiedLabel?: string
  className?: string
  size?: 'sm' | 'md'
}

export function CopyButton({ value, label = 'Copy', copiedLabel = 'Copied', className, size = 'sm' }: CopyButtonProps) {
  const [copied, setCopied] = useState(false)
  const timer = useRef<number | null>(null)
  useEffect(() => () => { if (timer.current !== null) window.clearTimeout(timer.current) }, [])
  const copy = () => {
    if (typeof navigator === 'undefined' || !navigator.clipboard) return
    void navigator.clipboard.writeText(value).then(() => {
      setCopied(true)
      if (timer.current !== null) window.clearTimeout(timer.current)
      timer.current = window.setTimeout(() => setCopied(false), 1500)
    }).catch(() => {})
  }
  return (
    <button type="button" className={cn(`dapp-btn dapp-btn-secondary${size === 'sm' ? ' dapp-btn-sm' : ''}${copied ? ' p-cp ok' : ''}`, className)} onClick={copy}>
      {copied ? <CheckIcon /> : <CopyIcon />}<span>{copied ? copiedLabel : label}</span>
    </button>
  )
}

const SEG = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11]

export interface SegmentedMeterProps {
  value: number
  max: number
  label?: ReactNode
  meta?: ReactNode
  ariaLabel?: string
}

export function SegmentedMeter({ value, max, label, meta, ariaLabel }: SegmentedMeterProps) {
  const ratio = Math.max(0, Math.min(1, value / (max > 0 ? max : 1)))
  const filled = value > 0 ? Math.max(1, Math.round(ratio * 12)) : 0
  return (
    <div className="dapp-flex dapp-gap-2">
      {label ? <span className="dapp-muted">{label}</span> : null}
      <div className={`p-mt${ratio > 0.9 ? ' d' : ratio > 0.75 ? ' w' : ''}`} role="progressbar" aria-valuenow={value} aria-valuemin={0} aria-valuemax={max} aria-label={ariaLabel ?? (typeof label === 'string' ? label : 'Usage meter')}>
        {SEG.map((i) => <i key={i} aria-hidden="true" className={i < filled ? 'on' : undefined} />)}
      </div>
      <span className="dapp-mono-sm tabular">{meta ?? `${value}/${max}`}</span>
    </div>
  )
}

export interface DisclosureProps {
  title: ReactNode
  summary?: ReactNode
  open?: boolean
  defaultOpen?: boolean
  onToggle?: (open: boolean) => void
  children: ReactNode
}

export function Disclosure({ title, summary, open, defaultOpen = false, onToggle, children }: DisclosureProps) {
  const [inner, setInner] = useState(defaultOpen)
  const panelId = useId()
  const isOpen = open ?? inner
  return (
    <div className={`p-dc${isOpen ? ' open' : ''}`}>
      <button type="button" aria-expanded={isOpen} aria-controls={panelId} onClick={() => { const n = !isOpen; if (open === undefined) setInner(n); onToggle?.(n) }}>
        <ChevronDownIcon /><span className="dapp-row-label dapp-grow">{title}</span>
        {summary ? <span className="dapp-muted">{summary}</span> : null}
      </button>
      <div id={panelId} inert={!isOpen} aria-hidden={!isOpen}><div>{children}</div></div>
    </div>
  )
}

export interface ConfirmDialogProps {
  open: boolean
  title: string
  description: ReactNode
  confirmLabel?: string
  cancelLabel?: string
  tone?: 'danger' | 'primary'
  confirmText?: string
  confirmPlaceholder?: string
  onConfirm: () => Promise<void> | void
  onCancel: () => void
}

export function ConfirmDialog({
  open, title, description, confirmLabel = 'Confirm', cancelLabel = 'Cancel',
  tone = 'danger', confirmText, confirmPlaceholder, onConfirm, onCancel,
}: ConfirmDialogProps) {
  const ref = useRef<HTMLDialogElement | null>(null)
  const uid = useId()
  const titleId = `${uid}-t`
  const descId = `${uid}-d`
  const inputId = `${uid}-i`
  const [typed, setTyped] = useState('')
  const [busy, setBusy] = useState(false)
  const [err, setErr] = useState<string | null>(null)

  useEffect(() => {
    const el = ref.current
    if (!el) return
    if (open) {
      setTyped(''); setErr(null); setBusy(false)
      if (!el.open && typeof el.showModal === 'function') { try { el.showModal() } catch {} }
    } else if (el.open) el.close()
  }, [open])

  const submit = async () => {
    if (busy) return
    setBusy(true); setErr(null)
    try { await onConfirm() }
    catch (e: unknown) { setErr(e instanceof Error ? e.message : 'Action failed. Please try again.') }
    finally { setBusy(false) }
  }

  return (
    <dialog
      ref={ref}
      className="p-dg"
      aria-labelledby={titleId}
      aria-describedby={descId}
      onCancel={(e) => { e.preventDefault(); if (!busy) onCancel() }}
      onClose={() => { if (open && !busy) onCancel() }}
      onPointerDown={(e) => { if (e.target === ref.current && !busy) onCancel() }}
    >
      <div>
        <h2 id={titleId} className="dapp-section-title">{title}</h2>
        <div id={descId} className="dapp-muted">{description}</div>
        {confirmText ? (
          <div className="dapp-field">
            <label htmlFor={inputId} className="dapp-label">Type <strong>{confirmText}</strong> to confirm</label>
            <input id={inputId} type="text" className="dapp-input mono" placeholder={confirmPlaceholder ?? confirmText} value={typed} onChange={(e) => setTyped(e.target.value)} />
          </div>
        ) : null}
        {err ? <NoticeBanner tone="error">{err}</NoticeBanner> : null}
        <footer>
          <button type="button" className="dapp-btn dapp-btn-secondary" disabled={busy} onClick={onCancel}>{cancelLabel}</button>
          <button type="button" className={`dapp-btn ${tone === 'danger' ? 'dapp-btn-danger-solid' : 'dapp-btn-primary'}`} disabled={busy || (Boolean(confirmText) && typed.trim() !== confirmText)} onClick={() => void submit()}>
            {busy ? 'Working…' : confirmLabel}
          </button>
        </footer>
      </div>
    </dialog>
  )
}

export interface SettingsSaveBarProps {
  dirty: boolean
  saving?: boolean
  savedLabel?: string
  dirtyLabel?: string
  saveLabel?: string
  onDiscard: () => void
  onSave: () => void
}

export function SettingsSaveBar({
  dirty, saving = false, savedLabel = 'All changes saved', dirtyLabel = 'You have unsaved changes',
  saveLabel = 'Save changes', onDiscard, onSave,
}: SettingsSaveBarProps) {
  if (!dirty) return <div className="dapp-flex dapp-gap-2 dapp-eyebrow" role="status"><CheckIcon /><span>{savedLabel}</span></div>
  return (
    <section className="dapp-row-between p-sb" aria-label="Unsaved changes">
      <span className="dapp-row-label">{dirtyLabel}</span>
      <div className="dapp-row">
        <button type="button" className="dapp-btn dapp-btn-secondary dapp-btn-sm" disabled={saving} onClick={onDiscard}>Discard</button>
        <button type="button" className="dapp-btn dapp-btn-primary dapp-btn-sm" disabled={saving} onClick={onSave}>{saving ? 'Saving…' : saveLabel}</button>
      </div>
    </section>
  )
}

const SKEL = ['s1', 's2', 's3', 's4', 's5', 's6']
export function SkeletonRows({ rows = 3 }: { rows?: number }) {
  return (
    <output className="dapp-stack-sm p-sk" aria-busy="true" aria-label="Loading">
      {SKEL.slice(0, Math.max(1, Math.min(rows, SKEL.length))).map((k) => <span key={k} />)}
    </output>
  )
}

export interface AuthCardFrameProps {
  eyebrow?: ReactNode
  title: ReactNode
  description?: ReactNode
  children: ReactNode
  footer?: ReactNode | null
}

export function AuthCardFrame({ eyebrow, title, description, children, footer }: AuthCardFrameProps) {
  return (
    <div className="dapp-auth-split" data-dante-app-shell="auth">
      <div className="da-l">
        <div className="da-t">
          <Link to="/" className="cs-i cs-g" aria-label="Back to Dante home" title="Back to home"><ArrowLeftIcon /></Link>
        </div>
        <div className="da-c">
          <section className="da-col" aria-label={typeof title === 'string' ? title : 'Dante Studio'}>
            <header className="da-hd">
              <div className="da-mk cs-g" aria-hidden="true"><DanteMark /></div>
              {eyebrow ? <div className="dapp-eyebrow">{eyebrow}</div> : null}
              <h1 className="da-ti">{title}</h1>
              {description ? <p className="dapp-muted">{description}</p> : null}
            </header>
            {children}
            {footer !== null && footer !== undefined ? <footer className="dapp-row dapp-muted" style={{ justifyContent: 'center' }}>{footer}</footer> : null}
          </section>
        </div>
      </div>
      <div className="da-art" aria-hidden="true"><div className="da-artp" /></div>
    </div>
  )
}
