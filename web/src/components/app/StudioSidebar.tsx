import { Link } from '@tanstack/react-router'
import { type ComponentType, type FormEvent, type SVGProps, useEffect, useState } from 'react'
import {
  Avatar,
  AvatarFallback,
  Badge,
  Button,
  Card,
  Collapsible,
  CollapsibleContent,
  CollapsibleTrigger,
  Input,
  Popover,
  PopoverContent,
  PopoverTrigger,
  Separator,
  Tooltip,
  TooltipContent,
  TooltipProvider,
  TooltipTrigger,
} from '@/components/ui'
import { cn } from '@/lib/utils'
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

type NavTuple = readonly [
  to: string,
  label: string,
  icon: ComponentType<SVGProps<SVGSVGElement>>,
  exact?: boolean,
]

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
  pathname,
  user,
  organizations,
  activeOrg,
  collapsed,
  onToggleCollapse,
  onSwitchOrg,
  onQuickCreateOrg,
  onSignOut,
}: StudioPrimaryRailProps) {
  const [accountOpen, setAccountOpen] = useState(false)

  return (
    <TooltipProvider delayDuration={120}>
      <aside className="cs-rail" aria-label="Primary icon rail">
        <Tooltip>
          <TooltipTrigger asChild>
            <Link to="/app" className="cs-rk cs-g" aria-label="Dante Studio home">
              <DanteMark />
            </Link>
          </TooltipTrigger>
          <TooltipContent side="right">Dante Studio</TooltipContent>
        </Tooltip>

        <Separator className="w-5 my-1" />

        <nav className="cs-rg" aria-label="Primary sections">
          {PRIMARY_NAV.map(([to, label, Icon, exact]) => (
            <Tooltip key={to}>
              <TooltipTrigger asChild>
                <Link
                  to={to as '/'}
                  activeOptions={{ exact: Boolean(exact) }}
                  className="cs-rb cs-g"
                  aria-current={isCurrent(pathname, to, exact) ? 'page' : undefined}
                  aria-label={label}
                >
                  <Icon />
                </Link>
              </TooltipTrigger>
              <TooltipContent side="right">{label}</TooltipContent>
            </Tooltip>
          ))}
          <Tooltip>
            <TooltipTrigger asChild>
              <Link
                to="/app/org"
                className="cs-rb cs-g"
                aria-current={isSettingsRoute(pathname) ? 'page' : undefined}
                aria-label="Settings"
              >
                <SettingsIcon />
              </Link>
            </TooltipTrigger>
            <TooltipContent side="right">Settings</TooltipContent>
          </Tooltip>
        </nav>

        <Separator className="w-5 my-1" />

        <div className="cs-rg">
          {organizations.slice(0, 4).map((org) => {
            const on = org.id === activeOrg?.id
            return (
              <Tooltip key={org.id}>
                <TooltipTrigger asChild>
                  <button
                    type="button"
                    className={`cs-ro cs-g${on ? ' is-on' : ''}`}
                    aria-label={`Switch to ${org.name}`}
                    aria-pressed={on}
                    onClick={() => {
                      if (!on) onSwitchOrg(org.id)
                    }}
                  >
                    {initials(org.name, 'WS')}
                  </button>
                </TooltipTrigger>
                <TooltipContent side="right">{org.name}</TooltipContent>
              </Tooltip>
            )
          })}
          <Tooltip>
            <TooltipTrigger asChild>
              <button
                type="button"
                className="cs-ra cs-g"
                aria-label="Create new workspace"
                onClick={onQuickCreateOrg}
              >
                <PlusIcon />
              </button>
            </TooltipTrigger>
            <TooltipContent side="right">New workspace</TooltipContent>
          </Tooltip>
        </div>

        <div className="cs-rf">
          <Tooltip>
            <TooltipTrigger asChild>
              <button
                type="button"
                className="cs-rb cs-g"
                aria-label={collapsed ? 'Show sidebar' : 'Hide sidebar'}
                aria-expanded={!collapsed}
                onClick={onToggleCollapse}
              >
                <SidebarToggleIcon />
              </button>
            </TooltipTrigger>
            <TooltipContent side="right">{collapsed ? 'Show sidebar' : 'Hide sidebar'}</TooltipContent>
          </Tooltip>

          <Popover open={accountOpen} onOpenChange={setAccountOpen}>
            <Tooltip>
              <TooltipTrigger asChild>
                <PopoverTrigger asChild>
                  <button
                    type="button"
                    className="rounded-full outline-none focus-visible:ring-2 focus-visible:ring-ring/50 cursor-pointer"
                    aria-label="Account & appearance"
                  >
                    <Avatar className="size-8">
                      <AvatarFallback className="bg-primary text-primary-foreground text-xs">
                        {initials(user.name || user.email)}
                      </AvatarFallback>
                    </Avatar>
                  </button>
                </PopoverTrigger>
              </TooltipTrigger>
              <TooltipContent side="right">{user.name}</TooltipContent>
            </Tooltip>
            <PopoverContent side="right" align="end" className="w-60 p-3 grid gap-2.5">
              <div className="grid gap-0.5 px-1">
                <span className="text-sm font-medium truncate">{user.name}</span>
                <span className="text-xs font-mono text-muted-foreground truncate">{user.email}</span>
              </div>
              <div className="s-th">
                <ThemeToggle />
              </div>
              <Separator />
              <div className="grid gap-0.5">
                <Button variant="ghost" size="sm" className="justify-between rounded-xl px-2.5" asChild>
                  <Link to="/docs" onClick={() => setAccountOpen(false)}>
                    <span>Creator Guide</span>
                    <ExternalIcon />
                  </Link>
                </Button>
                <Button variant="ghost" size="sm" className="justify-between rounded-xl px-2.5" asChild>
                  <Link to="/" onClick={() => setAccountOpen(false)}>
                    <span>Public Site</span>
                    <ExternalIcon />
                  </Link>
                </Button>
              </div>
              <Separator />
              <Button
                variant="ghost"
                size="sm"
                className="justify-start rounded-xl px-2.5 text-destructive hover:text-destructive hover:bg-destructive/10"
                onClick={() => {
                  setAccountOpen(false)
                  onSignOut()
                }}
              >
                <SignOutIcon />
                <span>Sign Out</span>
              </Button>
            </PopoverContent>
          </Popover>

          <Tooltip>
            <TooltipTrigger asChild>
              <button type="button" className="cs-rb cs-g" aria-label="Sign Out" onClick={onSignOut}>
                <SignOutIcon />
              </button>
            </TooltipTrigger>
            <TooltipContent side="right">Sign Out</TooltipContent>
          </Tooltip>
        </div>
      </aside>
    </TooltipProvider>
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
  pathname,
  user,
  organizations,
  activeOrg,
  recentScripts,
  scriptCount,
  activeScriptId,
  isDrawer = false,
  orgSelectId,
  orgMenuOpen,
  showNewOrg,
  newOrgName,
  shellStatus,
  onOrgMenuOpenChange,
  onCloseDrawer,
  onSwitchOrg,
  onToggleNewOrg,
  onNewOrgNameChange,
  onCreateOrg,
  onSignOut,
}: StudioSidebarContentProps) {
  const [setupDismissed, setSetupDismissed] = useState(false)
  const [settingsOpen, setSettingsOpen] = useState(true)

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
          <Badge variant="secondary" className="px-2 py-0 text-[11px]">
            Studio
          </Badge>
        </Link>
        <div className="dapp-flex">
          <Button variant="ghost" size="icon-sm" asChild>
            <Link
              to="/app/studio"
              search={{ new: '1' } as never}
              aria-label="New Script"
              title="New Script"
              onClick={close}
            >
              <ComposeIcon />
            </Link>
          </Button>
          {isDrawer ? (
            <Button variant="ghost" size="icon-sm" aria-label="Close navigation menu" onClick={close}>
              <CloseIcon />
            </Button>
          ) : null}
        </div>
      </div>

      <div className="cs-body">
        <div className="cs-org">
          <div className="cs-sh dapp-between">
            <span className="cs-st">Workspace</span>
            <div className="dapp-flex">
              <Button
                variant="ghost"
                size="icon-sm"
                className="size-6"
                aria-label="Create workspace"
                title="Create workspace"
                onClick={() => {
                  onOrgMenuOpenChange(true)
                  if (!showNewOrg) onToggleNewOrg()
                }}
              >
                <PlusIcon />
              </Button>
              <Button variant="ghost" size="icon-sm" className="size-6" asChild>
                <Link to="/app/org" aria-label="Organization settings" title="Organization settings" onClick={close}>
                  <MoreHorizontalIcon />
                </Link>
              </Button>
            </div>
          </div>

          <Popover open={orgMenuOpen} onOpenChange={onOrgMenuOpenChange}>
            <PopoverTrigger asChild>
              <button
                id={orgSelectId}
                type="button"
                className="cs-wr"
                aria-label="Active Workspace"
              >
                <span className="cs-wa cs-g" aria-hidden="true">
                  {initials(wsName, 'DS')}
                </span>
                <span className="cs-pm">
                  <span className="cs-st cs-ell" title={wsName}>
                    {wsName}
                  </span>
                  <span className="dapp-muted cs-fade">{wsSub}</span>
                </span>
              </button>
            </PopoverTrigger>
            <PopoverContent align="start" className="w-60 p-2 grid gap-1.5">
              <div className="px-2 py-1 text-xs font-medium text-muted-foreground">Workspaces</div>
              <div className="cs-pl" role="listbox" aria-label="Organizations">
                {organizations.length > 0 ? (
                  organizations.map((org) => {
                    const on = org.id === activeOrg?.id
                    return (
                      <button
                        key={org.id}
                        type="button"
                        role="option"
                        aria-selected={on}
                        className={`cs-po${on ? ' is-on' : ''}`}
                        onClick={() => {
                          if (!on) onSwitchOrg(org.id)
                          onOrgMenuOpenChange(false)
                        }}
                      >
                        <span className="cs-pb cs-g" aria-hidden="true">
                          {initials(org.name, 'WS')}
                        </span>
                        <span className="cs-pm">
                          <span className="cs-ell">{org.name}</span>
                          <span className="dapp-mono-sm cs-ell">{org.slug}</span>
                        </span>
                        {on ? <CheckIcon /> : null}
                      </button>
                    )
                  })
                ) : (
                  <div className="px-2 py-1.5 text-xs text-muted-foreground">
                    Personal Workspace · {user.email}
                  </div>
                )}
              </div>
              <Separator />
              {!showNewOrg ? (
                <Button
                  variant="ghost"
                  size="sm"
                  className="justify-start rounded-xl px-2.5"
                  onClick={onToggleNewOrg}
                >
                  <PlusIcon />
                  <span>Create new workspace</span>
                </Button>
              ) : (
                <form
                  onSubmit={(e) => {
                    onCreateOrg(e)
                    onOrgMenuOpenChange(false)
                  }}
                  className="grid gap-2 p-1"
                >
                  <Input
                    type="text"
                    required
                    placeholder="Studio or channel name"
                    aria-label="New organization name"
                    className="h-9"
                    value={newOrgName}
                    onChange={(e) => onNewOrgNameChange(e.target.value)}
                  />
                  <div className="flex items-center gap-1.5">
                    <Button type="submit" size="xs" className="flex-1">
                      Create
                    </Button>
                    <Button variant="ghost" size="xs" onClick={onToggleNewOrg}>
                      Cancel
                    </Button>
                  </div>
                </form>
              )}
            </PopoverContent>
          </Popover>
        </div>

        <div>
          <div className="cs-sh dapp-between">
            <span className="cs-st">Scripts</span>
            <div className="dapp-flex">
              <Button variant="ghost" size="icon-sm" className="size-6" asChild>
                <Link
                  to="/app/studio"
                  search={{ new: '1' } as never}
                  aria-label="New Script"
                  title="New Script"
                  onClick={close}
                >
                  <PlusIcon />
                </Link>
              </Button>
              <Button variant="ghost" size="icon-sm" className="size-6" asChild>
                <Link
                  to="/app/studio"
                  aria-label="Open Scripts Studio"
                  title="Open Scripts Studio"
                  onClick={close}
                >
                  <MoreHorizontalIcon />
                </Link>
              </Button>
            </div>
          </div>
          {recentScripts.length > 0 ? (
            <div className="cs-sl">
              {recentScripts.map((sc) => {
                const on = activeScriptId === sc.id
                return (
                  <Link
                    key={sc.id}
                    to="/app/studio"
                    search={{ script: sc.id } as never}
                    className={`cs-si${on ? ' is-on' : ''}`}
                    aria-current={on ? 'page' : undefined}
                    onClick={close}
                  >
                    <span className="cs-sq">
                      <span className="cs-fade dapp-grow cs-st">{sc.title}</span>
                      <span className="cs-wpm">{sc.wpm}wpm</span>
                    </span>
                    <span className="flex items-center gap-1.5 min-w-0">
                      <span className="cs-tg cs-g" aria-hidden="true">
                        {initials(sc.project, 'SC')}
                      </span>
                      <span className="cs-cue cs-fade">{sc.excerpt}</span>
                    </span>
                  </Link>
                )
              })}
            </div>
          ) : (
            <Link to="/app/studio" className="dapp-muted" onClick={close}>
              Sync your first Script in Studio →
            </Link>
          )}
        </div>

        <nav className="cs-nav" aria-label="Studio sections">
          {PRIMARY_NAV.map(([to, label, , exact]) => {
            const count = to === '/app/studio' && scriptCount > 0 ? scriptCount : null
            return (
              <Link
                key={to}
                to={to as '/'}
                activeOptions={{ exact: Boolean(exact) }}
                className="cs-ni"
                aria-current={isCurrent(pathname, to, exact) ? 'page' : undefined}
                onClick={close}
              >
                <span>{label}</span>
                {count !== null ? <span className="cs-wpm">{count}</span> : null}
              </Link>
            )
          })}
          <Collapsible open={settingsOpen} onOpenChange={setSettingsOpen}>
            <CollapsibleTrigger asChild>
              <button
                type="button"
                className={cn('cs-ni cs-set', settingsOpen && 'is-open')}
              >
                <SettingsIcon />
                <span>Settings</span>
                <ChevronDownIcon className="cs-chv" />
              </button>
            </CollapsibleTrigger>
            <CollapsibleContent className="cs-sub">
              {SETTINGS_NAV.map(([to, label]) => {
                const count = to === '/app/org' && organizations.length > 0 ? organizations.length : null
                return (
                  <Link
                    key={to}
                    to={to as '/'}
                    className="cs-ni"
                    aria-current={isCurrent(pathname, to) ? 'page' : undefined}
                    onClick={close}
                  >
                    <span>{label}</span>
                    {count !== null ? <span className="cs-wpm">{count}</span> : null}
                    {to === '/app/security' ? <span className="cs-dot" aria-hidden="true" /> : null}
                  </Link>
                )
              })}
            </CollapsibleContent>
          </Collapsible>
        </nav>

        {!setupDismissed && doneCount < steps.length ? (
          <Card className="cs-su p-4 gap-2.5" aria-label="Setup checklist">
            <div className="dapp-between dapp-gap-2">
              <span className="cs-st">Finish setting up</span>
              <Button
                variant="ghost"
                size="icon-sm"
                className="size-6"
                aria-label="Dismiss setup checklist"
                onClick={() => setSetupDismissed(true)}
              >
                <CloseIcon />
              </Button>
            </div>
            <div className="dapp-between dapp-gap-2">
              <span className="cs-trk">
                <span
                  className="cs-fil"
                  style={{ width: `${Math.round((doneCount / steps.length) * 100)}%` }}
                />
              </span>
              <span className="cs-wpm">
                {doneCount} of {steps.length}
              </span>
            </div>
            <div className="dapp-field">
              {(todo.length ? todo.slice(0, 2) : steps.slice(-2)).map(([id, label, done, to]) => (
                <Link key={id} to={to as '/'} className="dapp-flex dapp-gap-2 cs-stp" onClick={close}>
                  {done ? <CheckIcon /> : <DashedCircleIcon className="dapp-muted" />}
                  <span>{label}</span>
                </Link>
              ))}
            </div>
            <Button variant="secondary" size="sm" className="w-full" asChild>
              <Link to={(todo[0]?.[3] ?? '/app/security') as '/'} onClick={close}>
                Continue setup
              </Link>
            </Button>
          </Card>
        ) : null}

        {shellStatus ? (
          <p role="status" className="dapp-muted">
            {shellStatus}
          </p>
        ) : null}
      </div>

      {isDrawer ? (
        <div className="cs-df">
          <Avatar className="size-8">
            <AvatarFallback className="bg-primary text-primary-foreground text-xs">
              {initials(user.name || user.email)}
            </AvatarFallback>
          </Avatar>
          <span className="cs-pm">
            <span className="cs-ell cs-st">{user.name}</span>
            <span className="dapp-mono-sm cs-ell">{user.email}</span>
          </span>
          <Button variant="ghost" size="icon-sm" aria-label="Sign Out" title="Sign Out" onClick={onSignOut}>
            <SignOutIcon />
          </Button>
        </div>
      ) : null}
    </>
  )
}
