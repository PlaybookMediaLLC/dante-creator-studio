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
      signOut: async () => {},
    }
  }
  return ctx
}

export const appUi: Record<string, CSSProperties> = {
  shell: {
    maxWidth: 1240,
    margin: '0 auto',
    padding: '28px var(--outer) 64px',
    display: 'grid',
    gridTemplateColumns: 'minmax(220px, 256px) minmax(0, 1fr)',
    gap: 24,
    alignItems: 'start',
  },
  sidebar: {
    position: 'sticky',
    top: 76,
    display: 'grid',
    gap: 16,
  },
  stack: {
    display: 'grid',
    gap: 20,
  },
  card: {
    background: 'var(--bg)',
    borderRadius: 'var(--radius-md)',
    boxShadow: 'var(--border-inset)',
    padding: 20,
    display: 'grid',
    gap: 14,
  },
  field: {
    display: 'grid',
    gap: 6,
  },
  label: {
    fontSize: 'var(--text-xs)',
    color: 'var(--text-secondary)',
    fontWeight: 500,
  },
  input: {
    width: '100%',
    minHeight: 34,
    padding: '6px 10px',
    borderRadius: 'var(--radius-sm)',
    border: '1px solid var(--line-strong)',
    background: 'var(--bg-subtle)',
    color: 'var(--text-primary)',
    fontSize: 'var(--text-sm)',
  },
  textarea: {
    width: '100%',
    padding: '10px 12px',
    borderRadius: 'var(--radius-sm)',
    border: '1px solid var(--line-strong)',
    background: 'var(--bg-subtle)',
    color: 'var(--text-primary)',
    fontSize: 'var(--text-sm)',
    lineHeight: 1.55,
    resize: 'vertical',
  },
  row: {
    display: 'flex',
    flexWrap: 'wrap',
    alignItems: 'center',
    gap: 10,
  },
  rowBetween: {
    display: 'flex',
    flexWrap: 'wrap',
    alignItems: 'center',
    justifyContent: 'space-between',
    gap: 12,
  },
  statusBanner: {
    padding: '10px 12px',
    borderRadius: 'var(--radius-sm)',
    background: 'var(--bg-sunken)',
    boxShadow: 'var(--border-inset)',
    fontSize: 'var(--text-xs)',
  },
  errorBanner: {
    padding: '10px 12px',
    borderRadius: 'var(--radius-sm)',
    background: 'var(--red-halo)',
    color: 'var(--red-ink)',
    fontSize: 'var(--text-xs)',
  },
}
