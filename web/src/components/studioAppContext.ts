import { type CSSProperties, createContext, useContext } from 'react'

export interface AuthUser {
  id: string
  email: string
  name: string
  image?: string | null
  emailVerified?: boolean
  twoFactorEnabled?: boolean
}

export interface AuthSessionMeta {
  id: string
  activeOrganizationId?: string | null
  activeTeamId?: string | null
  expiresAt?: string | null
  ipAddress?: string | null
  userAgent?: string | null
}

export interface AuthSessionState {
  user: AuthUser
  session: AuthSessionMeta
}

export interface OrganizationSummary {
  id: string
  name: string
  slug: string
  role?: string
  seatLimit?: number
  memberCount?: number
}

export interface StudioAppContextValue {
  session: AuthSessionState | null
  organizations: OrganizationSummary[]
  activeOrg: OrganizationSummary | null
  switchOrganization: (orgId: string) => Promise<void>
  refreshSession: () => Promise<void>
  refreshScripts: () => Promise<void>
  signOut: () => Promise<void>
}

export const StudioAppContext = createContext<StudioAppContextValue | null>(null)

export function useStudioAppContext(): StudioAppContextValue {
  const ctx = useContext(StudioAppContext)
  if (!ctx) {
    return {
      session: null,
      organizations: [],
      activeOrg: null,
      switchOrganization: async () => {},
      refreshSession: async () => {},
      refreshScripts: async () => {},
      signOut: async () => {},
    }
  }
  return ctx
}

const BG = 'var(--dapp-card, var(--bg))'
const BD = '1px solid var(--dapp-border, var(--line-strong))'
const FG = 'var(--dapp-fg, var(--text-primary))'

export const appUi: Record<string, CSSProperties> = {
  shell: { maxWidth: 1120, margin: '0 auto', display: 'grid', gap: 24 },
  sidebar: { display: 'flex', flexDirection: 'column', gap: 12 },
  stack: { display: 'grid', gap: 24 },
  card: { background: BG, borderRadius: 14, border: BD, padding: 20, display: 'grid', gap: 14 },
  field: { display: 'grid', gap: 6 },
  label: { fontSize: 12, color: 'var(--dapp-fg-muted, var(--text-secondary))', fontWeight: 500 },
  input: { width: '100%', minHeight: 32, padding: '6px 10px', borderRadius: 7, border: BD, background: BG, color: FG, fontSize: 13 },
  textarea: { width: '100%', padding: '10px 12px', borderRadius: 7, border: BD, background: BG, color: FG, fontSize: 13, lineHeight: 1.55, resize: 'vertical' },
  row: { display: 'flex', flexWrap: 'wrap', alignItems: 'center', gap: 10 },
  rowBetween: { display: 'flex', flexWrap: 'wrap', alignItems: 'center', justifyContent: 'space-between', gap: 12 },
  statusBanner: { padding: '10px 14px', borderRadius: 10, background: 'var(--dapp-subtle, var(--bg-sunken))', border: BD, color: FG, fontSize: 12.5 },
  errorBanner: { padding: '10px 14px', borderRadius: 10, background: 'var(--dapp-red-bg, var(--red-halo))', color: 'var(--dapp-red, var(--red-ink))', fontSize: 12.5 },
}
