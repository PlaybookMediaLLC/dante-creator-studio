import { Link } from '@tanstack/react-router'
import { type ComponentType, type FormEvent, type RefObject, type SVGProps, useEffect, useRef, useState } from 'react'
import { ThemeToggle } from '../layout/ThemeToggle'
import type { AuthUser, OrganizationSummary } from '../studioAppContext'
import {
  BillingIcon,
  CheckIcon,
  ChevronDownIcon,
  CloseIcon,
  ComposeIcon,
  DanteMark,
  DashedCircleIcon,
  ExternalIcon,
  MoreHorizontalIcon,
  OrgIcon,
  OverviewIcon,
  PlusIcon,
  ScriptsIcon,
  SettingsIcon,
  ShieldLockIcon,
  SidebarToggleIcon,
  SignOutIcon,
} from './AppIcons'

export interface SidebarScriptPreview {
  id: string
  title: string
  project: string
  excerpt: string
  wpm: number
}

type NavTuple = readonly [to: string, label: string, icon: ComponentType<SVGProps<SVGSVGElement>>, exact?: boolean]

const PRIMARY_NAV: readonly NavTuple[] = [
  ['/app', 'Overview', OverviewIcon, true],
  ['/app/studio', 'Scripts Studio', ScriptsIcon],
]

const SETTINGS_NAV: readonly NavTuple[] = [
  ['/app/org', 'Organization & SSO', OrgIcon],
  ['/app/security', 'Security & NDA', ShieldLockIcon],
  ['/app/billing', 'Billing & AI Quotas', BillingIcon],
]

const ALL_NAV: readonly NavTuple[] = [...PRIMARY_NAV, ...SETTINGS_NAV]

export const isSettingsRoute = (p: string): boolean =>
  p.startsWith('/app/org') || p.startsWith('/app/security') || p.startsWith('/app/billing')

export function resolveStudioSectionTitle(p: string): string {
  if (p === '/app' || p === '/app/') return 'Overview'
  if (p.startsWith('/app/reset-password')) return 'Reset Password'
  return ALL_NAV.find(([to, , , exact]) => !exact && p.startsWith(to))?.[1] ?? 'Studio Workspace'
}

const initials = (name: string, fb = 'DC') => {
  const parts = name.trim().split(/[\s.@_-]+/).filter(Boolean)
  return parts.length >= 2
    ? `${parts[0]?.[0] ?? ''}${parts[1]?.[0] ?? ''}`.toUpperCase()
    : name.trim().slice(0, 2).toUpperCase() || fb
}

const isCurrent = (p: string, to: string, exact?: boolean) =>
  exact ? p === '/app' || p === '/app/' : p.startsWith(to)

function useDismiss(open: boolean, ref: RefObject<HTMLElement | null>, close: () => void) {
  const closeRef = useRef(close)
  closeRef.current = close
  useEffect(() => {
    if (!open) return
    const active = () => Boolean(ref.current && ref.current.offsetParent !== null)
    const onPtr = (e: PointerEvent) => { if (active() && !ref.current?.contains(e.target as Node)) closeRef.current() }
    const onKey = (e: KeyboardEvent) => { if (active() && e.key === 'Escape') closeRef.current() }
    document.addEventListener('pointerdown', onPtr)
    window.addEventListener('keydown', onKey)
    return () => { document.removeEventListener('pointerdown', onPtr); window.removeEventListener('keydown', onKey) }
  }, [open, ref])
}

export interface StudioPrimaryRailProps {
  pathname: string
  user: AuthUser
  organizations: OrganizationSummary[]
  activeOrg: OrganizationSummary | null
  collapsed: boolean
  onToggleCollapse: () => void
  onSwitchOrg: (orgId: string) => void
  onQuickCreateOrg: () => void
  onSignOut: () => void
}

export function StudioPrimaryRail({
  pathname, user, organizations, activeOrg, collapsed,
  onToggleCollapse, onSwitchOrg, onQuickCreateOrg, onSignOut,
}: StudioPrimaryRailProps) {
  const [open, setOpen] = useState(false)
  const ref = useRef<HTMLDivElement | null>(null)
  useDismiss(open, ref, () => setOpen(false))

  return (
    <aside className="cs-rail" aria-label="Primary icon rail">
      <Link to="/app" className="cs-rk cs-g" aria-label="Dante Studio home" data-tooltip="Dante Studio"><DanteMark /></Link>
      <span className="cs-rd" aria-hidden="true" />
      <nav className="cs-rg" aria-label="Primary sections">
        {PRIMARY_NAV.map(([to, label, Icon, exact]) => (
          <Link
            key={to}
            to={to as '/'}
            activeOptions={{ exact: Boolean(exact) }}
            className="cs-rb cs-g"
            aria-current={isCurrent(pathname, to, exact) ? 'page' : undefined}
            aria-label={label}
            data-tooltip={label}
          >
            <Icon />
          </Link>
        ))}
        <Link
          to="/app/org"
          className="cs-rb cs-g"
          aria-current={isSettingsRoute(pathname) ? 'page' : undefined}
          aria-label="Settings"
          data-tooltip="Settings"
        >
          <SettingsIcon />
        </Link>
      </nav>
      <span className="cs-rd" aria-hidden="true" />
      <div className="cs-rg">
        {organizations.slice(0, 4).map((org) => {
          const on = org.id === activeOrg?.id
          return (
            <button
              key={org.id}
              type="button"
              className={`cs-ro cs-g${on ? ' is-on' : ''}`}
              aria-label={`Switch to ${org.name}`}
              aria-pressed={on}
              data-tooltip={org.name}
              onClick={() => { if (!on) onSwitchOrg(org.id) }}
            >
              {initials(org.name, 'WS')}
            </button>
          )
        })}
        <button type="button" className="cs-ra cs-g" aria-label="Create new workspace" data-tooltip="New workspace" onClick={onQuickCreateOrg}>
          <PlusIcon />
        </button>
      </div>

      <div className="cs-rf" ref={ref}>
        <button type="button" className="cs-rb cs-g" aria-label={collapsed ? 'Show sidebar' : 'Hide sidebar'} aria-expanded={!collapsed} data-tooltip={collapsed ? 'Show sidebar' : 'Hide sidebar'} onClick={onToggleCollapse}>
          <SidebarToggleIcon />
        </button>
        <button type="button" className="cs-ua cs-g" aria-haspopup="dialog" aria-expanded={open} aria-label="Account & appearance" data-tooltip={user.name} onClick={() => setOpen((v) => !v)}>
          {initials(user.name || user.email)}
        </button>
        <button type="button" className="cs-rb cs-g" aria-label="Sign Out" data-tooltip="Sign Out" onClick={onSignOut}>
          <SignOutIcon />
        </button>
        {open ? (
          <div className="cs-pop ac" role="dialog" aria-label="Account menu">
            <div className="cs-pm">
              <span className="dapp-row-label cs-ell">{user.name}</span>
              <span className="dapp-mono-sm cs-ell">{user.email}</span>
            </div>
            <div className="s-th"><ThemeToggle /></div>
            <div className="cs-pf">
              <Link to="/docs" className="cs-pa dapp-between" onClick={() => setOpen(false)}><span>Creator Guide</span><ExternalIcon /></Link>
              <Link to="/" className="cs-pa dapp-between" onClick={() => setOpen(false)}><span>Public Site</span><ExternalIcon /></Link>
            </div>
            <button type="button" className="cs-pa cs-as" onClick={() => { setOpen(false); onSignOut() }}>
              <SignOutIcon /><span>Sign Out</span>
            </button>
          </div>
        ) : null}
      </div>
    </aside>
  )
}

export interface StudioSidebarContentProps {
  pathname: string
  user: AuthUser
  organizations: OrganizationSummary[]
  activeOrg: OrganizationSummary | null
  recentScripts: SidebarScriptPreview[]
  scriptCount: number
  activeScriptId?: string | null
  isDrawer?: boolean
  orgSelectId: string
  orgMenuOpen: boolean
  showNewOrg: boolean
  newOrgName: string
  shellStatus: string | null
  onOrgMenuOpenChange: (open: boolean) => void
  onCloseDrawer?: () => void
  onSwitchOrg: (orgId: string) => void
  onToggleNewOrg: () => void
  onNewOrgNameChange: (value: string) => void
  onCreateOrg: (event: FormEvent) => void
  onSignOut: () => void
}

export function StudioSidebarContent({
  pathname, user, organizations, activeOrg, recentScripts, scriptCount, activeScriptId, isDrawer = false,
  orgSelectId, orgMenuOpen, showNewOrg, newOrgName, shellStatus,
  onOrgMenuOpenChange, onCloseDrawer, onSwitchOrg, onToggleNewOrg, onNewOrgNameChange, onCreateOrg, onSignOut,
}: StudioSidebarContentProps) {
  const [setupDismissed, setSetupDismissed] = useState(false)
  const [settingsOpen, setSettingsOpen] = useState(true)
  const swRef = useRef<HTMLDivElement | null>(null)
  useDismiss(orgMenuOpen, swRef, () => onOrgMenuOpenChange(false))

  useEffect(() => {
    if (isSettingsRoute(pathname)) setSettingsOpen(true)
  }, [pathname])

  const wsName = activeOrg?.name ?? 'Personal Workspace'
  const wsSub = activeOrg ? `${activeOrg.slug} · Switch workspace` : user.email
  const steps: ReadonlyArray<[string, string, boolean, string]> = [
    ['ws', 'Create studio workspace', organizations.length > 0, '/app/org'],
    ['sc', 'Sync first Script', scriptCount > 0, '/app/studio'],
    ['em', 'Verify account email', user.emailVerified !== false, '/app'],
    ['nd', 'Review Security & NDA', Boolean(user.twoFactorEnabled), '/app/security'],
  ]
  const doneCount = steps.filter((s) => s[2]).length
  const todo = steps.filter((s) => !s[2])
  const close = () => onCloseDrawer?.()

  return (
    <>
      <div className="cs-top dapp-between">
        <Link to="/app" className="cs-brand" onClick={close}>
          <span>Dante</span>
          <span className="cs-badge">Studio</span>
        </Link>
        <div className="dapp-flex">
          <Link to="/app/studio" search={{ new: '1' } as never} className="cs-i cs-g" aria-label="New Script" title="New Script" onClick={close}><ComposeIcon /></Link>
          {isDrawer ? <button type="button" className="cs-i cs-g" aria-label="Close navigation menu" onClick={close}><CloseIcon /></button> : null}
        </div>
      </div>

      <div className="cs-body">
        <div className="cs-org" ref={swRef}>
          <div className="cs-sh dapp-between">
            <span className="cs-st">Workspace</span>
            <div className="dapp-flex">
              <button type="button" className="cs-is cs-g" aria-label="Create workspace" title="Create workspace" onClick={() => { onOrgMenuOpenChange(true); if (!showNewOrg) onToggleNewOrg() }}><PlusIcon /></button>
              <Link to="/app/org" className="cs-is cs-g" aria-label="Organization settings" title="Organization settings" onClick={close}><MoreHorizontalIcon /></Link>
            </div>
          </div>

          <button id={orgSelectId} type="button" className="cs-wr" aria-haspopup="dialog" aria-expanded={orgMenuOpen} aria-label="Active Workspace" onClick={() => onOrgMenuOpenChange(!orgMenuOpen)}>
            <span className="cs-wa cs-g" aria-hidden="true">{initials(wsName, 'DS')}</span>
            <span className="cs-pm">
              <span className="cs-st cs-ell" title={wsName}>{wsName}</span>
              <span className="dapp-muted cs-fade">{wsSub}</span>
            </span>
          </button>

          {orgMenuOpen ? (
            <div className="cs-pop ws" role="dialog" aria-label="Switch workspace">
              <div className="dapp-eyebrow" style={{ padding: '4px 8px 2px' }}>Workspaces</div>
              <div className="cs-pl" role="listbox" aria-label="Organizations">
                {organizations.length > 0 ? organizations.map((org) => {
                  const on = org.id === activeOrg?.id
                  return (
                    <button key={org.id} type="button" role="option" aria-selected={on} className={`cs-po${on ? ' is-on' : ''}`} onClick={() => { if (!on) onSwitchOrg(org.id); onOrgMenuOpenChange(false) }}>
                      <span className="cs-pb cs-g" aria-hidden="true">{initials(org.name, 'WS')}</span>
                      <span className="cs-pm">
                        <span className="cs-ell">{org.name}</span>
                        <span className="dapp-mono-sm cs-ell">{org.slug}</span>
                      </span>
                      {on ? <CheckIcon /> : null}
                    </button>
                  )
                }) : <div className="dapp-muted" style={{ padding: '6px 8px' }}>Personal Workspace · {user.email}</div>}
              </div>
              <div className="cs-pf">
                {!showNewOrg ? (
                  <button type="button" className="cs-pa" onClick={onToggleNewOrg}><PlusIcon /><span>Create new workspace</span></button>
                ) : (
                  <form onSubmit={(e) => { onCreateOrg(e); onOrgMenuOpenChange(false) }} className="dapp-stack-sm" style={{ gap: 8, padding: '6px 4px 2px' }}>
                    <input type="text" required placeholder="Studio or channel name" aria-label="New organization name" className="dapp-input" value={newOrgName} onChange={(e) => onNewOrgNameChange(e.target.value)} />
                    <div className="dapp-flex dapp-gap-2">
                      <button type="submit" className="dapp-btn dapp-btn-primary dapp-btn-sm dapp-grow">Create</button>
                      <button type="button" className="dapp-btn dapp-btn-ghost dapp-btn-sm" onClick={onToggleNewOrg}>Cancel</button>
                    </div>
                  </form>
                )}
              </div>
            </div>
          ) : null}
        </div>

        <div>
          <div className="cs-sh dapp-between">
            <span className="cs-st">Scripts</span>
            <div className="dapp-flex">
              <Link to="/app/studio" search={{ new: '1' } as never} className="cs-is cs-g" aria-label="New Script" title="New Script" onClick={close}><PlusIcon /></Link>
              <Link to="/app/studio" className="cs-is cs-g" aria-label="Open Scripts Studio" title="Open Scripts Studio" onClick={close}><MoreHorizontalIcon /></Link>
            </div>
          </div>
          {recentScripts.length > 0 ? (
            <div className="cs-sl">
              {recentScripts.map((sc) => {
                const on = activeScriptId === sc.id
                return (
                  <Link key={sc.id} to="/app/studio" search={{ script: sc.id } as never} className={`cs-si${on ? ' is-on' : ''}`} aria-current={on ? 'page' : undefined} onClick={close}>
                    <span className="cs-sq">
                      <span className="cs-fade dapp-grow cs-st">{sc.title}</span>
                      <span className="cs-wpm">{sc.wpm}wpm</span>
                    </span>
                    <span className="dapp-flex" style={{ gap: 6, minWidth: 0 }}>
                      <span className="cs-tg cs-g" aria-hidden="true">{initials(sc.project, 'SC')}</span>
                      <span className="cs-cue cs-fade">{sc.excerpt}</span>
                    </span>
                  </Link>
                )
              })}
            </div>
          ) : <Link to="/app/studio" className="dapp-muted" onClick={close}>Sync your first Script in Studio →</Link>}
        </div>

        <nav className="cs-nav" aria-label="Studio sections">
          {PRIMARY_NAV.map(([to, label, , exact]) => {
            const count = to === '/app/studio' && scriptCount > 0 ? scriptCount : null
            return (
              <Link key={to} to={to as '/'} activeOptions={{ exact: Boolean(exact) }} className="cs-ni" aria-current={isCurrent(pathname, to, exact) ? 'page' : undefined} onClick={close}>
                <span>{label}</span>
                {count !== null ? <span className="cs-wpm">{count}</span> : null}
              </Link>
            )
          })}
          <button
            type="button"
            className={`cs-ni cs-set${settingsOpen ? ' is-open' : ''}`}
            aria-expanded={settingsOpen}
            onClick={() => setSettingsOpen((v) => !v)}
          >
            <SettingsIcon />
            <span>Settings</span>
            <ChevronDownIcon className="cs-chv" />
          </button>
          {settingsOpen ? (
            <div className="cs-sub">
              {SETTINGS_NAV.map(([to, label]) => {
                const count = to === '/app/org' && organizations.length > 0 ? organizations.length : null
                return (
                  <Link key={to} to={to as '/'} className="cs-ni" aria-current={isCurrent(pathname, to) ? 'page' : undefined} onClick={close}>
                    <span>{label}</span>
                    {count !== null ? <span className="cs-wpm">{count}</span> : null}
                    {to === '/app/security' ? <span className="cs-dot" aria-hidden="true" /> : null}
                  </Link>
                )
              })}
            </div>
          ) : null}
        </nav>

        {!setupDismissed && doneCount < steps.length ? (
          <section className="cs-su" aria-label="Setup checklist">
            <div className="dapp-between dapp-gap-2">
              <span className="cs-st">Finish setting up</span>
              <button type="button" className="cs-is cs-g" aria-label="Dismiss setup checklist" onClick={() => setSetupDismissed(true)}><CloseIcon /></button>
            </div>
            <div className="dapp-between dapp-gap-2">
              <span className="cs-trk"><span className="cs-fil" style={{ width: `${Math.round((doneCount / steps.length) * 100)}%` }} /></span>
              <span className="cs-wpm">{doneCount} of {steps.length}</span>
            </div>
            <div className="dapp-field">
              {(todo.length ? todo.slice(0, 2) : steps.slice(-2)).map(([id, label, done, to]) => (
                <Link key={id} to={to as '/'} className="dapp-flex dapp-gap-2 cs-stp" onClick={close}>
                  {done ? <CheckIcon style={{ color: '#3b5bdb' }} /> : <DashedCircleIcon className="dapp-muted" />}
                  <span>{label}</span>
                </Link>
              ))}
            </div>
            <Link to={(todo[0]?.[3] ?? '/app/security') as '/'} className="dapp-btn dapp-btn-secondary dapp-btn-sm dapp-btn-block" onClick={close}>
              Continue setup
            </Link>
          </section>
        ) : null}

        {shellStatus ? <p role="status" className="dapp-muted">{shellStatus}</p> : null}
      </div>

      {isDrawer ? (
        <div className="cs-df">
          <span className="cs-ua cs-g" aria-hidden="true">{initials(user.name || user.email)}</span>
          <span className="cs-pm">
            <span className="cs-ell cs-st">{user.name}</span>
            <span className="dapp-mono-sm cs-ell">{user.email}</span>
          </span>
          <button type="button" className="cs-i cs-g" aria-label="Sign Out" title="Sign Out" onClick={onSignOut}><SignOutIcon /></button>
        </div>
      ) : null}
    </>
  )
}
