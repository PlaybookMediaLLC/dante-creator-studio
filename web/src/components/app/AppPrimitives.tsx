import { Link } from '@tanstack/react-router'
import { type CSSProperties, type ReactNode, useEffect, useId, useRef, useState } from 'react'
import {
  Alert,
  AlertDialog,
  AlertDialogAction,
  AlertDialogCancel,
  AlertDialogContent,
  AlertDialogDescription,
  AlertDialogFooter,
  AlertDialogHeader,
  AlertDialogTitle,
  Badge,
  Button,
  Card,
  Collapsible,
  CollapsibleContent,
  CollapsibleTrigger,
  Input,
  Label,
  Skeleton,
  Switch,
  Table,
  TableBody,
  TableHead,
  TableHeader,
  TableRow,
  Tabs,
  TabsList,
  TabsTrigger,
} from '@/components/ui'
import { cn } from '@/lib/utils'
import { ArrowLeftIcon, CheckIcon, ChevronDownIcon, CopyIcon, DanteMark } from './AppIcons'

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
        <div className="dapp-row">
          <h1>{title}</h1>
          {badge}
        </div>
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

export function SurfaceCard({
  id,
  padding = 'md',
  tone = 'default',
  className,
  style,
  children,
}: SurfaceCardProps) {
  return (
    <Card
      id={id}
      style={style}
      className={cn(
        'grid grid-cols-[minmax(0,1fr)] content-start',
        padding === 'sm' && 'p-4',
        padding === 'none' && 'p-0 gap-0 overflow-hidden',
        tone === 'subtle' && 'bg-secondary',
        tone === 'danger' && 'border-destructive',
        className,
      )}
    >
      {children}
    </Card>
  )
}

export interface SettingsGroupProps {
  id?: string
  className?: string
  style?: CSSProperties
  children: ReactNode
}

export function SettingsGroup({ id, className, style, children }: SettingsGroupProps) {
  return (
    <Card id={id} style={style} className={cn('p-sg p-0 gap-0 overflow-hidden', className)}>
      {children}
    </Card>
  )
}

export interface SectionRowProps {
  label?: ReactNode
  description?: ReactNode
  layout?: 'split' | 'inline' | 'stacked'
  className?: string
  children: ReactNode
}

export function SectionRow({
  label,
  description,
  layout = 'split',
  className,
  children,
}: SectionRowProps) {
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
    <Card className="p-st gap-2.5 p-5 justify-between">
      <div className="dapp-label">{label}</div>
      <div className="dapp-stat-value">{value}</div>
      {meta ? <small>{meta}</small> : null}
      {action ? <div>{action}</div> : null}
    </Card>
  )
}

export type StatusPillTone = 'neutral' | 'green' | 'blue' | 'amber' | 'red'
const BADGE_VARIANT: Record<
  StatusPillTone,
  'secondary' | 'success' | 'info' | 'warning' | 'destructive'
> = {
  neutral: 'secondary',
  green: 'success',
  blue: 'info',
  amber: 'warning',
  red: 'destructive',
}

export interface StatusPillProps {
  tone?: StatusPillTone
  dot?: boolean
  className?: string
  children: ReactNode
}

export function StatusPill({ tone = 'neutral', dot = false, className, children }: StatusPillProps) {
  return (
    <Badge variant={BADGE_VARIANT[tone]} className={cn('p-pl', className)}>
      {dot ? <i className="size-1.5 rounded-full bg-current" aria-hidden="true" /> : null}
      <span>{children}</span>
    </Badge>
  )
}

export interface NoticeBannerProps {
  tone?: 'info' | 'success' | 'error'
  role?: 'status' | 'alert'
  action?: ReactNode
  children: ReactNode
}

export function NoticeBanner({ tone = 'info', role, action, children }: NoticeBannerProps) {
  const variant = tone === 'error' ? 'destructive' : tone === 'success' ? 'success' : 'info'
  return (
    <Alert variant={variant} role={role ?? (tone === 'error' ? 'alert' : 'status')}>
      <div className="dapp-grow">{children}</div>
      {action ? <div className="dapp-row">{action}</div> : null}
    </Alert>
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
    <Card className="p-em items-center text-center border-dashed bg-secondary py-10 px-6 gap-2.5">
      {icon ? (
        <div className="size-10 rounded-xl border border-border bg-card grid place-items-center text-muted-foreground">
          {icon}
        </div>
      ) : null}
      <h3 className="text-sm font-medium text-foreground">{title}</h3>
      <p className="dapp-muted max-w-[44ch]">{description}</p>
      {action ? <div className="pt-1">{action}</div> : null}
    </Card>
  )
}

export interface DataTableProps {
  headers: string[]
  className?: string
  children: ReactNode
}

export function DataTable({ headers, className, children }: DataTableProps) {
  return (
    <Table className={className}>
      <TableHeader>
        <TableRow>
          {headers.map((h) => (
            <TableHead key={h} scope="col">
              {h}
            </TableHead>
          ))}
        </TableRow>
      </TableHeader>
      <TableBody>{children}</TableBody>
    </Table>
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

export function TabBar({
  ariaLabel,
  value,
  onChange,
  items,
  variant = 'underline',
  fullWidth = false,
}: TabBarProps) {
  const tv = variant === 'underline' ? 'line' : 'pill'
  return (
    <Tabs value={value} onValueChange={onChange} className={cn(fullWidth && 'w-full')}>
      <TabsList variant={tv} aria-label={ariaLabel} className={cn(fullWidth && 'w-full')}>
        {items.map((item) => (
          <TabsTrigger key={item.id} value={item.id} variant={tv}>
            <span>{item.label}</span>
            {item.badge !== undefined ? (
              <Badge variant="secondary" className="h-5 min-w-5 px-1.5 text-[11px] tabular-nums">
                {item.badge}
              </Badge>
            ) : null}
          </TabsTrigger>
        ))}
      </TabsList>
    </Tabs>
  )
}

export interface ProgressBarProps {
  label: ReactNode
  value: number
  max: number
  meta?: ReactNode
  tone?: 'accent' | 'ink'
}

export function ProgressBar({ label, value, max, meta }: ProgressBarProps) {
  const labelId = useId()
  const pct = Math.max(0, Math.min(100, Math.round((value / (max > 0 ? max : 1)) * 100)))
  return (
    <div className="grid gap-1.5">
      <div className="flex items-center justify-between gap-2">
        <span id={labelId} className="dapp-row-label">
          {label}
        </span>
        <span className="dapp-muted tabular">{meta ?? `${value} / ${max}`}</span>
      </div>
      <div
        className="h-1.5 w-full overflow-hidden rounded-full bg-secondary"
        role="progressbar"
        aria-labelledby={labelId}
        aria-valuenow={value}
        aria-valuemin={0}
        aria-valuemax={max}
      >
        <div className="h-full rounded-full bg-primary transition-all" style={{ width: `${pct}%` }} />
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

export function ToggleSwitch({
  checked,
  onChange,
  disabled,
  ariaLabel,
  id,
  stateText,
}: ToggleSwitchProps) {
  return (
    <span className="inline-flex items-center gap-2.5">
      {stateText ? <span className="dapp-muted">{stateText}</span> : null}
      <Switch
        id={id}
        checked={checked}
        onCheckedChange={onChange}
        disabled={disabled}
        aria-label={ariaLabel}
      />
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

export function CopyButton({
  value,
  label = 'Copy',
  copiedLabel = 'Copied',
  className,
  size = 'sm',
}: CopyButtonProps) {
  const [copied, setCopied] = useState(false)
  const timer = useRef<number | null>(null)
  useEffect(
    () => () => {
      if (timer.current !== null) window.clearTimeout(timer.current)
    },
    [],
  )
  const copy = () => {
    if (typeof navigator === 'undefined' || !navigator.clipboard) return
    void navigator.clipboard
      .writeText(value)
      .then(() => {
        setCopied(true)
        if (timer.current !== null) window.clearTimeout(timer.current)
        timer.current = window.setTimeout(() => setCopied(false), 1500)
      })
      .catch(() => {})
  }
  return (
    <Button
      variant="secondary"
      size={size === 'sm' ? 'sm' : 'default'}
      className={cn(copied && 'text-[var(--g)]', className)}
      onClick={copy}
    >
      {copied ? <CheckIcon /> : <CopyIcon />}
      <span>{copied ? copiedLabel : label}</span>
    </Button>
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
      <div
        className={`p-mt${ratio > 0.9 ? ' d' : ratio > 0.75 ? ' w' : ''}`}
        role="progressbar"
        aria-valuenow={value}
        aria-valuemin={0}
        aria-valuemax={max}
        aria-label={ariaLabel ?? (typeof label === 'string' ? label : 'Usage meter')}
      >
        {SEG.map((i) => (
          <i key={i} aria-hidden="true" className={i < filled ? 'on' : undefined} />
        ))}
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

export function Disclosure({
  title,
  summary,
  open,
  defaultOpen = false,
  onToggle,
  children,
}: DisclosureProps) {
  const [inner, setInner] = useState(defaultOpen)
  const isOpen = open ?? inner
  const handleOpenChange = (next: boolean) => {
    if (open === undefined) setInner(next)
    onToggle?.(next)
  }
  return (
    <Collapsible open={isOpen} onOpenChange={handleOpenChange} className="w-full">
      <CollapsibleTrigger asChild>
        <button
          type="button"
          className="flex w-full items-center gap-2.5 px-5 py-3.5 text-left text-sm transition-colors hover:bg-secondary cursor-pointer"
        >
          <ChevronDownIcon
            className={cn('text-muted-foreground transition-transform', isOpen && 'rotate-180')}
          />
          <span className="dapp-row-label dapp-grow">{title}</span>
          {summary ? <span className="dapp-muted">{summary}</span> : null}
        </button>
      </CollapsibleTrigger>
      <CollapsibleContent className="px-5 pb-5">{children}</CollapsibleContent>
    </Collapsible>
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
  open,
  title,
  description,
  confirmLabel = 'Confirm',
  cancelLabel = 'Cancel',
  tone = 'danger',
  confirmText,
  confirmPlaceholder,
  onConfirm,
  onCancel,
}: ConfirmDialogProps) {
  const uid = useId()
  const inputId = `${uid}-i`
  const [typed, setTyped] = useState('')
  const [busy, setBusy] = useState(false)
  const [err, setErr] = useState<string | null>(null)

  useEffect(() => {
    if (open) {
      setTyped('')
      setErr(null)
      setBusy(false)
    }
  }, [open])

  const submit = async () => {
    if (busy) return
    setBusy(true)
    setErr(null)
    try {
      await onConfirm()
    } catch (e: unknown) {
      setErr(e instanceof Error ? e.message : 'Action failed. Please try again.')
    } finally {
      setBusy(false)
    }
  }

  return (
    <AlertDialog
      open={open}
      onOpenChange={(next) => {
        if (!next && !busy) onCancel()
      }}
    >
      <AlertDialogContent>
        <AlertDialogHeader>
          <AlertDialogTitle>{title}</AlertDialogTitle>
          <AlertDialogDescription asChild>
            <div className="text-sm text-muted-foreground leading-relaxed">{description}</div>
          </AlertDialogDescription>
        </AlertDialogHeader>
        {confirmText ? (
          <div className="grid gap-1.5">
            <Label htmlFor={inputId}>
              Type <strong className="text-foreground">{confirmText}</strong> to confirm
            </Label>
            <Input
              id={inputId}
              type="text"
              className="font-mono"
              placeholder={confirmPlaceholder ?? confirmText}
              value={typed}
              onChange={(e) => setTyped(e.target.value)}
            />
          </div>
        ) : null}
        {err ? <NoticeBanner tone="error">{err}</NoticeBanner> : null}
        <AlertDialogFooter>
          <AlertDialogCancel disabled={busy} onClick={onCancel}>
            {cancelLabel}
          </AlertDialogCancel>
          <AlertDialogAction
            variant={tone === 'danger' ? 'destructive' : 'default'}
            disabled={busy || (Boolean(confirmText) && typed.trim() !== confirmText)}
            onClick={(e) => {
              e.preventDefault()
              void submit()
            }}
          >
            {busy ? 'Working…' : confirmLabel}
          </AlertDialogAction>
        </AlertDialogFooter>
      </AlertDialogContent>
    </AlertDialog>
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
  dirty,
  saving = false,
  savedLabel = 'All changes saved',
  dirtyLabel = 'You have unsaved changes',
  saveLabel = 'Save changes',
  onDiscard,
  onSave,
}: SettingsSaveBarProps) {
  if (!dirty) {
    return (
      <div className="inline-flex items-center gap-2 text-sm text-muted-foreground" role="status">
        <CheckIcon />
        <span>{savedLabel}</span>
      </div>
    )
  }
  return (
    <Alert aria-label="Unsaved changes">
      <span className="font-medium text-sm">{dirtyLabel}</span>
      <div className="flex items-center gap-2">
        <Button variant="secondary" size="sm" disabled={saving} onClick={onDiscard}>
          Discard
        </Button>
        <Button size="sm" disabled={saving} onClick={onSave}>
          {saving ? 'Saving…' : saveLabel}
        </Button>
      </div>
    </Alert>
  )
}

const SKEL = ['s1', 's2', 's3', 's4', 's5', 's6']
export function SkeletonRows({ rows = 3 }: { rows?: number }) {
  return (
    <output className="grid gap-3 p-sk" aria-busy="true" aria-label="Loading">
      {SKEL.slice(0, Math.max(1, Math.min(rows, SKEL.length))).map((k) => (
        <Skeleton key={k} className="h-11 w-full rounded-2xl" />
      ))}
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

export function AuthCardFrame({
  eyebrow,
  title,
  description,
  children,
  footer,
}: AuthCardFrameProps) {
  return (
    <div className="dapp-auth-split" data-dante-app-shell="auth">
      <div className="da-l">
        <div className="da-t">
          <Button variant="ghost" size="icon" asChild>
            <Link to="/" aria-label="Back to Dante home" title="Back to home">
              <ArrowLeftIcon />
            </Link>
          </Button>
        </div>
        <div className="da-c">
          <section className="da-col" aria-label={typeof title === 'string' ? title : 'Dante Studio'}>
            <header className="da-hd">
              <div className="da-mk cs-g" aria-hidden="true">
                <DanteMark />
              </div>
              {eyebrow ? <div className="dapp-eyebrow">{eyebrow}</div> : null}
              <h1 className="da-ti">{title}</h1>
              {description ? <p className="dapp-muted">{description}</p> : null}
            </header>
            {children}
            {footer !== null && footer !== undefined ? (
              <footer className="dapp-row dapp-muted justify-center">{footer}</footer>
            ) : null}
          </section>
        </div>
      </div>
      <div className="da-art" aria-hidden="true">
        <div className="da-artp" />
      </div>
    </div>
  )
}
