import { createFileRoute } from '@tanstack/react-router'
import { useCallback, useEffect, useRef, useState } from 'react'
import { appUi, useStudioAppContext } from '../components/studioAppContext'

type OrgRole = 'owner' | 'admin' | 'creator' | 'editor'

interface OrgTeam {
  id: string
  name: string
}

interface OrgMember {
  id: string
  userId: string
  email: string
  name: string
  role: OrgRole
  team?: string
}

interface SsoProviderItem {
  id: string
  providerId: string
  domain: string
  protocol: 'saml' | 'oidc'
  issuer: string
  verified: boolean
}

interface ApiKeyItem {
  id: string
  name: string
  prefix: string
  scopes: string[]
  createdAt: string
}

interface PronunciationRule {
  term: string
  phonetic: string
}

interface BrandKitItem {
  id: string
  name: string
  primaryHex: string
  accentHex: string
  targetWpm: number
  voiceNotes: string
  pronunciations: PronunciationRule[]
}

function parseVoiceNotesMetadata(voiceNotes: string): {
  targetWpm: number | null
  pronunciations: PronunciationRule[]
} {
  let targetWpm: number | null = null
  const pronunciations: PronunciationRule[] = []
  for (const segment of voiceNotes.split('|')) {
    const trimmed = segment.trim()
    if (!trimmed) continue
    const wpmMatch = /^target_wpm:(\d{2,3})$/i.exec(trimmed)
    if (wpmMatch?.[1]) {
      const parsed = Number(wpmMatch[1])
      if (Number.isFinite(parsed) && parsed >= 80 && parsed <= 240) {
        targetWpm = parsed
      }
      continue
    }
    const pronMatch = /^pronunciation:([^=]+)=(.+)$/i.exec(trimmed)
    if (pronMatch?.[1] && pronMatch[2]) {
      const term = pronMatch[1].trim()
      const phonetic = pronMatch[2].trim()
      if (term && phonetic) {
        pronunciations.push({ term, phonetic })
      }
    }
  }
  return { targetWpm, pronunciations }
}

interface AuditLogEntry {
  id: string
  timestamp: string
  actor: string
  action: string
  target: string
  status: string
}

function asObj(value: unknown): Record<string, unknown> | null {
  return typeof value === 'object' && value !== null && !Array.isArray(value)
    ? (value as Record<string, unknown>)
    : null
}

function postJson(url: string, body: Record<string, unknown>) {
  return fetch(url, {
    method: 'POST',
    credentials: 'include',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify(body),
  })
}

function getJson(url: string, signal?: AbortSignal) {
  return fetch(url, { credentials: 'include', cache: 'no-store', signal })
    .then((r) => (r.ok ? r.json() : null))
    .catch(() => null)
}

function extractApiKeyScopes(record: Record<string, unknown>): string[] {
  if (Array.isArray(record.scopes)) {
    return record.scopes
      .filter((s): s is string => typeof s === 'string' && s.trim().length > 0)
      .map((s) => s.trim())
  }
  let permsObj = asObj(record.permissions)
  if (!permsObj && typeof record.permissions === 'string' && record.permissions.trim().startsWith('{')) {
    try {
      permsObj = asObj(JSON.parse(record.permissions))
    } catch {
      permsObj = null
    }
  }
  if (!permsObj) return []
  const scopes: string[] = []
  for (const [resource, actions] of Object.entries(permsObj)) {
    const cleanResource = resource.trim()
    if (!cleanResource || !Array.isArray(actions)) continue
    for (const action of actions) {
      if (typeof action !== 'string' || !action.trim()) continue
      const scope = `${cleanResource}:${action.trim()}`
      if (!scopes.includes(scope)) scopes.push(scope)
    }
  }
  return scopes
}

const MAX_BRAND_KITS = 16
const AVAILABLE_SCOPES = [
  'scripts:read',
  'scripts:write',
  'director:control',
  'handoff:export',
]

export const Route = createFileRoute('/app/org')({
  head: () => ({
    meta: [
      { title: 'Organization & Enterprise SSO — Dante for Creators' },
      { name: 'robots', content: 'noindex, nofollow' },
    ],
  }),
  component: OrganizationConsolePage,
})

function OrganizationConsolePage() {
  const { activeOrg, session, refreshSession } = useStudioAppContext()
  const orgId = activeOrg?.id ?? null

  const [members, setMembers] = useState<OrgMember[]>([])
  const [teams, setTeams] = useState<OrgTeam[]>([])
  const [activeTeamId, setActiveTeamId] = useState<string | null>(
    session?.session.activeTeamId ?? null,
  )
  const [newTeamName, setNewTeamName] = useState('')
  const [assignTeamId, setAssignTeamId] = useState('')
  const [assignUserId, setAssignUserId] = useState('')
  const [seatCap, setSeatCap] = useState<number>(activeOrg?.seatLimit ?? 25)
  const [inviteEmail, setInviteEmail] = useState('')
  const [inviteRole, setInviteRole] = useState<OrgRole>('creator')
  const [inviteTeamId, setInviteTeamId] = useState('')

  const [ssoProviders, setSsoProviders] = useState<SsoProviderItem[]>([])
  const [ssoDomain, setSsoDomain] = useState('')
  const [ssoProtocol, setSsoProtocol] = useState<'saml' | 'oidc'>('saml')
  const [ssoIssuer, setSsoIssuer] = useState('')
  const [ssoEntryPoint, setSsoEntryPoint] = useState('')
  const [ssoMetadataUrl, setSsoMetadataUrl] = useState('')
  const [ssoClientId, setSsoClientId] = useState('')
  const [ssoClientSecret, setSsoClientSecret] = useState('')

  const [scimToken, setScimToken] = useState<string | null>(null)
  const scimEndpoint =
    typeof window !== 'undefined'
      ? `${window.location.origin}/api/auth/scim/v2`
      : '/api/auth/scim/v2'

  const [apiKeys, setApiKeys] = useState<ApiKeyItem[]>([])
  const [keyName, setKeyName] = useState('')
  const [selectedScopes, setSelectedScopes] = useState<string[]>([
    'scripts:read',
    'director:control',
  ])
  const [createdKeySecret, setCreatedKeySecret] = useState<string | null>(null)

  const [brandKits, setBrandKits] = useState<BrandKitItem[]>([])
  const [kitName, setKitName] = useState('')
  const [kitAccent, setKitAccent] = useState('#3b82f6')
  const [kitWpm, setKitWpm] = useState(145)
  const [pronTerm, setPronTerm] = useState('')
  const [pronPhonetic, setPronPhonetic] = useState('')

  const [auditLogs, setAuditLogs] = useState<AuditLogEntry[]>([])
  const [auditFilter, setAuditFilter] = useState('')
  const [statusMsg, setStatusMsg] = useState<string | null>(null)

  const loadEpochRef = useRef(0)
  const loadAbortRef = useRef<AbortController | null>(null)
  const lastOrgIdRef = useRef<string | null>(orgId)

  useEffect(() => {
    setActiveTeamId(session?.session.activeTeamId ?? null)
  }, [session?.session.activeTeamId])

  useEffect(() => {
    if (lastOrgIdRef.current === orgId) return
    lastOrgIdRef.current = orgId
    setScimToken(null)
    setCreatedKeySecret(null)
    setSsoProviders([])
    setMembers([])
    setTeams([])
    setBrandKits([])
    setAuditLogs([])
    setStatusMsg(null)
    setAssignTeamId('')
    setAssignUserId('')
    setInviteTeamId('')
    setSeatCap(orgId ? (activeOrg?.seatLimit ?? 25) : 25)
  }, [orgId, activeOrg?.seatLimit])

  const loadOrgData = useCallback(async () => {
    const epoch = ++loadEpochRef.current
    loadAbortRef.current?.abort()
    const controller = new AbortController()
    loadAbortRef.current = controller
    const signal = controller.signal

    const keyPromise = getJson('/api/auth/api-key/list', signal)

    if (!orgId) {
      setMembers([])
      setTeams([])
      setSsoProviders([])
      setBrandKits([])
      setAuditLogs([])
      const keyRes = await keyPromise
      if (epoch !== loadEpochRef.current || signal.aborted) return
      const keysArr = Array.isArray(keyRes)
        ? keyRes
        : Array.isArray(asObj(keyRes)?.apiKeys)
          ? (asObj(keyRes)?.apiKeys as unknown[])
          : []
      setApiKeys(
        keysArr
          .map((k) => asObj(k))
          .filter((k): k is Record<string, unknown> => k !== null && typeof k.id === 'string')
          .map((k) => ({
            id: String(k.id),
            name: typeof k.name === 'string' ? k.name : 'Automation Key',
            prefix: typeof k.prefix === 'string' ? k.prefix : 'dante_***',
            scopes: extractApiKeyScopes(k),
            createdAt: typeof k.createdAt === 'string' ? k.createdAt : '',
          })),
      )
      return
    }

    const encodedOrg = encodeURIComponent(orgId)
    const [orgRes, teamsRes, keyRes, kitsRes, auditRes, ssoRes] = await Promise.all([
      getJson(`/api/auth/organization/get-full-organization?organizationId=${encodedOrg}`, signal),
      getJson(`/api/auth/organization/list-teams?organizationId=${encodedOrg}`, signal),
      keyPromise,
      getJson(`/api/v1/orgs/${encodedOrg}/brand-kits`, signal),
      getJson(`/api/v1/orgs/${encodedOrg}/audit-logs`, signal),
      getJson('/api/auth/sso/providers', signal),
    ])

    if (epoch !== loadEpochRef.current || signal.aborted) return

    const teamsRaw = Array.isArray(teamsRes)
      ? teamsRes
      : Array.isArray(asObj(teamsRes)?.teams)
        ? (asObj(teamsRes)?.teams as unknown[])
        : []
    setTeams(
      teamsRaw
        .map((t) => asObj(t))
        .filter((t): t is Record<string, unknown> => t !== null && typeof t.id === 'string')
        .map((t) => ({ id: String(t.id), name: typeof t.name === 'string' ? t.name : 'Team' })),
    )

    const ssoRaw = Array.isArray(ssoRes)
      ? ssoRes
      : Array.isArray(asObj(ssoRes)?.providers)
        ? (asObj(ssoRes)?.providers as unknown[])
        : []
    setSsoProviders(
      ssoRaw
        .map((item) => asObj(item))
        .filter((item): item is Record<string, unknown> => {
          if (item === null) return false
          if ('organizationId' in item && item.organizationId !== undefined) {
            return item.organizationId === orgId
          }
          return true
        })
        .map((item, idx) => ({
          id:
            typeof item.id === 'string'
              ? item.id
              : typeof item.providerId === 'string'
                ? item.providerId
                : `sso-${idx}`,
          providerId:
            typeof item.providerId === 'string' ? item.providerId : `sso-${idx}`,
          domain: typeof item.domain === 'string' ? item.domain : '',
          protocol: item.type === 'oidc' || Boolean(item.oidcConfig) ? 'oidc' : 'saml',
          issuer: typeof item.issuer === 'string' ? item.issuer : '',
          verified: Boolean(item.domainVerified ?? item.verified ?? false),
        })),
    )

    const orgObj = asObj(orgRes)
    if (orgObj && Array.isArray(orgObj.members)) {
      const parsedMembers: OrgMember[] = []
      for (const item of orgObj.members) {
        const rec = asObj(item)
        if (!rec || typeof rec.id !== 'string') continue
        const userObj = asObj(rec.user)
        const rawRole = String(rec.role ?? 'creator')
        const role: OrgRole =
          rawRole === 'owner' ||
          rawRole === 'admin' ||
          rawRole === 'creator' ||
          rawRole === 'editor'
            ? rawRole
            : 'creator'
        parsedMembers.push({
          id: rec.id,
          userId: typeof rec.userId === 'string' ? rec.userId : rec.id,
          email:
            typeof userObj?.email === 'string'
              ? userObj.email
              : typeof rec.email === 'string'
                ? rec.email
                : '',
          name:
            typeof userObj?.name === 'string'
              ? userObj.name
              : typeof rec.name === 'string'
                ? rec.name
                : 'Member',
          role,
          team: typeof rec.team === 'string' ? rec.team : 'Studio',
        })
      }
      setMembers(parsedMembers)
      if (typeof orgObj.seatLimit === 'number') setSeatCap(orgObj.seatLimit)
    } else {
      setMembers([])
    }

    const keysArr = Array.isArray(keyRes)
      ? keyRes
      : Array.isArray(asObj(keyRes)?.apiKeys)
        ? (asObj(keyRes)?.apiKeys as unknown[])
        : []
    setApiKeys(
      keysArr
        .map((k) => asObj(k))
        .filter((k): k is Record<string, unknown> => k !== null && typeof k.id === 'string')
        .map((k) => ({
          id: String(k.id),
          name: typeof k.name === 'string' ? k.name : 'Automation Key',
          prefix: typeof k.prefix === 'string' ? k.prefix : 'dante_***',
          scopes: extractApiKeyScopes(k),
          createdAt: typeof k.createdAt === 'string' ? k.createdAt : '',
        })),
    )

    const kitsObj = asObj(kitsRes)
    const kitsArr = Array.isArray(kitsObj?.brandKits)
      ? kitsObj.brandKits
      : Array.isArray(kitsObj?.brand_kits)
        ? kitsObj.brand_kits
        : Array.isArray(kitsRes)
          ? kitsRes
          : []
    setBrandKits(
      kitsArr
        .map((k) => asObj(k))
        .filter((k): k is Record<string, unknown> => k !== null && typeof k.id === 'string')
        .map((k) => {
          const voiceNotes =
            typeof k.voice_notes === 'string'
              ? k.voice_notes
              : typeof k.voiceNotes === 'string'
                ? k.voiceNotes
                : ''
          const parsedNotes = parseVoiceNotesMetadata(voiceNotes)
          const primaryHex =
            typeof k.primary_color_hex === 'string' && k.primary_color_hex
              ? k.primary_color_hex
              : typeof k.accent_color_hex === 'string' && k.accent_color_hex
                ? k.accent_color_hex
                : typeof k.accentHex === 'string'
                  ? k.accentHex
                  : String(k.accent_hex ?? '#3b82f6')
          const accentHex =
            typeof k.accent_color_hex === 'string' && k.accent_color_hex
              ? k.accent_color_hex
              : primaryHex
          const explicitPronunciations = Array.isArray(k.pronunciations)
            ? k.pronunciations
                .map((p) => asObj(p))
                .filter((p): p is Record<string, unknown> => p !== null)
                .map((p) => ({
                  term: String(p.term ?? ''),
                  phonetic: String(p.phonetic ?? ''),
                }))
                .filter((p) => p.term && p.phonetic)
            : []
          const rawWpm =
            typeof k.targetWpm === 'number'
              ? k.targetWpm
              : typeof k.target_wpm === 'number'
                ? k.target_wpm
                : parsedNotes.targetWpm
          return {
            id: String(k.id),
            name: typeof k.name === 'string' ? k.name : 'Channel Kit',
            primaryHex,
            accentHex,
            targetWpm: rawWpm ?? 145,
            voiceNotes,
            pronunciations:
              explicitPronunciations.length > 0
                ? explicitPronunciations
                : parsedNotes.pronunciations,
          }
        }),
    )

    const auditObj = asObj(auditRes)
    const logsArr = Array.isArray(auditObj?.events)
      ? auditObj.events
      : Array.isArray(auditObj?.logs)
        ? auditObj.logs
        : Array.isArray(auditObj?.audit_logs)
          ? auditObj.audit_logs
          : Array.isArray(auditRes)
            ? auditRes
            : []
    setAuditLogs(
      logsArr
        .map((l) => asObj(l))
        .filter((l): l is Record<string, unknown> => l !== null)
        .map((l, idx) => {
          const targetType = typeof l.target_type === 'string' ? l.target_type.trim() : ''
          const targetId = typeof l.target_id === 'string' ? l.target_id.trim() : ''
          const compositeTarget =
            targetType && targetId
              ? `${targetType}:${targetId}`
              : targetType || targetId || null
          return {
            id: typeof l.id === 'string' ? l.id : `audit-${idx}`,
            timestamp: String(l.createdAt ?? l.created_at ?? l.timestamp ?? ''),
            actor: String(
              l.actorEmail ?? l.actor_email ?? l.actor_user_id ?? l.actor ?? 'system',
            ),
            action: String(l.action ?? 'event'),
            target: String(compositeTarget ?? l.target ?? l.resource ?? 'org'),
            status: String(l.status ?? 'recorded'),
          }
        }),
    )
  }, [orgId])

  useEffect(() => {
    void loadOrgData()
    return () => {
      loadEpochRef.current += 1
      loadAbortRef.current?.abort()
    }
  }, [loadOrgData])

  const handleInviteMember = async (event: React.FormEvent) => {
    event.preventDefault()
    if (!orgId) {
      setStatusMsg('Select or create an organization first.')
      return
    }
    setStatusMsg(null)
    try {
      const res = await postJson('/api/auth/organization/invite-member', {
        organizationId: orgId,
        email: inviteEmail.trim(),
        role: inviteRole,
        teamId: inviteTeamId || undefined,
      })
      if (res.ok) {
        setStatusMsg(`Invitation sent to ${inviteEmail.trim()} as ${inviteRole}.`)
        setInviteEmail('')
        await loadOrgData()
      } else {
        setStatusMsg('Could not invite member.')
      }
    } catch {
      setStatusMsg('Network error inviting member.')
    }
  }

  const handleCreateTeam = async (event: React.FormEvent) => {
    event.preventDefault()
    if (!orgId || !newTeamName.trim()) return
    setStatusMsg(null)
    try {
      const res = await postJson('/api/auth/organization/create-team', {
        name: newTeamName.trim(),
        organizationId: orgId,
      })
      if (res.ok) {
        setNewTeamName('')
        setStatusMsg('Team created.')
        await loadOrgData()
      } else {
        setStatusMsg('Could not create team.')
      }
    } catch {
      setStatusMsg('Network error creating team.')
    }
  }

  const handleSetActiveTeam = async (teamId: string) => {
    setStatusMsg(null)
    try {
      const res = await postJson('/api/auth/organization/set-active-team', { teamId })
      if (res.ok) {
        setActiveTeamId(teamId)
        setStatusMsg('Active team updated.')
        await refreshSession()
      } else {
        setStatusMsg('Join this team before activating it.')
      }
    } catch {
      setStatusMsg('Network error activating team.')
    }
  }

  const handleRemoveTeam = async (teamId: string) => {
    if (!orgId) return
    setStatusMsg(null)
    try {
      const res = await postJson('/api/auth/organization/remove-team', {
        teamId,
        organizationId: orgId,
      })
      if (res.ok) {
        if (activeTeamId === teamId) setActiveTeamId(null)
        setStatusMsg('Team removed.')
        await loadOrgData()
      } else {
        setStatusMsg('Cannot remove the last team or insufficient permissions.')
      }
    } catch {
      setStatusMsg('Network error removing team.')
    }
  }

  const handleAddTeamMember = async (event: React.FormEvent) => {
    event.preventDefault()
    if (!assignTeamId || !assignUserId) return
    setStatusMsg(null)
    try {
      const res = await postJson('/api/auth/organization/add-team-member', {
        teamId: assignTeamId,
        userId: assignUserId,
      })
      if (res.ok) {
        setStatusMsg('Member added to team.')
        await loadOrgData()
      } else {
        setStatusMsg('Could not add member to team.')
      }
    } catch {
      setStatusMsg('Network error adding team member.')
    }
  }

  const handleUpdateRole = async (memberId: string, role: OrgRole) => {
    if (!orgId) {
      setStatusMsg('Select an organization first.')
      return
    }
    setStatusMsg(null)
    try {
      const res = await postJson('/api/auth/organization/update-member-role', {
        organizationId: orgId,
        memberId,
        role,
      })
      if (res.ok) {
        setMembers((prev) => prev.map((m) => (m.id === memberId ? { ...m, role } : m)))
        setStatusMsg(`Updated role to ${role}.`)
      } else {
        setStatusMsg('Failed to update member role.')
      }
    } catch {
      setStatusMsg('Network error updating role.')
    }
  }

  const handleRegisterSso = async (event: React.FormEvent) => {
    event.preventDefault()
    if (!orgId) {
      setStatusMsg('Select or create an organization first.')
      return
    }
    setStatusMsg(null)
    const domain = ssoDomain.trim().toLowerCase()
    const issuer = ssoIssuer.trim()
    const providerId = `${ssoProtocol}-${domain.replace(/[^a-z0-9]/g, '-')}`
    const trimmedMeta = ssoMetadataUrl.trim()

    if (ssoProtocol === 'oidc' && !ssoClientId.trim()) {
      setStatusMsg('OIDC Client ID is required to register an OIDC SSO provider.')
      return
    }

    const samlEntryPoint = ssoEntryPoint.trim() || issuer
    const isPemCert = trimmedMeta.includes('BEGIN CERTIFICATE')

    try {
      const res = await postJson('/api/auth/sso/register', {
        organizationId: orgId,
        providerId,
        domain,
        issuer,
        samlConfig:
          ssoProtocol === 'saml'
            ? {
                entryPoint: samlEntryPoint,
                ...(isPemCert ? { cert: trimmedMeta } : {}),
                idpMetadata: {
                  entityID: issuer,
                  ...(!isPemCert && trimmedMeta ? { metadata: trimmedMeta } : {}),
                },
              }
            : undefined,
        oidcConfig:
          ssoProtocol === 'oidc'
            ? {
                clientId: ssoClientId.trim(),
                ...(ssoClientSecret.trim() ? { clientSecret: ssoClientSecret.trim() } : {}),
                ...(trimmedMeta ? { discoveryEndpoint: trimmedMeta } : {}),
              }
            : undefined,
      })
      const payload: unknown = await res.json().catch(() => null)
      const rec = asObj(payload)
      if (res.ok) {
        const verified = Boolean(rec?.domainVerified ?? rec?.verified ?? false)
        setSsoProviders((prev) => [
          ...prev,
          {
            id: typeof rec?.id === 'string' ? rec.id : providerId,
            providerId: typeof rec?.providerId === 'string' ? rec.providerId : providerId,
            domain,
            protocol: ssoProtocol,
            issuer,
            verified,
          },
        ])
        setSsoDomain('')
        setSsoIssuer('')
        setSsoEntryPoint('')
        setSsoMetadataUrl('')
        setSsoClientId('')
        setSsoClientSecret('')
        setStatusMsg(
          verified
            ? `Registered and verified ${ssoProtocol.toUpperCase()} SSO for ${domain}.`
            : `Registered ${ssoProtocol.toUpperCase()} SSO for ${domain}. Verify DNS TXT to activate.`,
        )
      } else {
        setStatusMsg(
          typeof rec?.message === 'string' && rec.message.trim()
            ? rec.message
            : 'Could not register SSO provider.',
        )
      }
    } catch {
      setStatusMsg('Network error registering SSO provider.')
    }
  }

  const handleGenerateScimToken = async () => {
    if (!orgId) {
      setStatusMsg('Select or create an organization first.')
      return
    }
    setStatusMsg(null)
    try {
      const res = await postJson('/api/auth/scim/generate-token', {
        organizationId: orgId,
        providerId: `scim-${orgId}`,
      })
      const payload: unknown = await res.json().catch(() => null)
      const rec = asObj(payload)
      const tokenVal =
        typeof rec?.scimToken === 'string'
          ? rec.scimToken
          : typeof rec?.token === 'string'
            ? rec.token
            : null
      if (res.ok && tokenVal) {
        setScimToken(tokenVal)
        setStatusMsg('SCIM 2.0 bearer token generated (shown once).')
      } else {
        setStatusMsg('Could not generate SCIM 2.0 token.')
      }
    } catch {
      setStatusMsg('Network error generating SCIM token.')
    }
  }

  const toggleScope = (scope: string) => {
    setSelectedScopes((prev) =>
      prev.includes(scope) ? prev.filter((s) => s !== scope) : [...prev, scope],
    )
  }

  const handleCreateApiKey = async (event: React.FormEvent) => {
    event.preventDefault()
    setStatusMsg(null)
    if (orgId && selectedScopes.length === 0) {
      setStatusMsg('Select at least one API key scope.')
      return
    }
    try {
      const res = orgId
        ? await postJson('/api/auth/api-key/create-org-scoped', {
            name: keyName.trim(),
            organizationId: orgId,
            scopes: selectedScopes,
          })
        : await postJson('/api/auth/api-key/create', {
            name: keyName.trim(),
          })
      const payload: unknown = await res.json().catch(() => null)
      const rec = asObj(payload)
      if (res.ok) {
        if (typeof rec?.key === 'string') setCreatedKeySecret(rec.key)
        setKeyName('')
        setStatusMsg('Scoped machine API key created.')
        await loadOrgData()
      } else {
        const errCode = typeof rec?.error === 'string' ? rec.error : ''
        setStatusMsg(
          errCode === 'FORBIDDEN'
            ? 'Organization owner or admin role is required to create scoped API keys.'
            : 'Could not create scoped machine API key.',
        )
      }
    } catch {
      setStatusMsg('Network error creating API key.')
    }
  }

  const handleRevokeApiKey = async (keyId: string) => {
    try {
      const res = await postJson('/api/auth/api-key/delete', { keyId })
      if (res.ok) {
        setApiKeys((prev) => prev.filter((k) => k.id !== keyId))
        setStatusMsg('Machine API key revoked.')
      } else {
        setStatusMsg('Could not revoke API key.')
      }
    } catch {
      setStatusMsg('Network error revoking API key.')
    }
  }

  const handleCreateBrandKit = async (event: React.FormEvent) => {
    event.preventDefault()
    if (!orgId) {
      setStatusMsg('Select or create an organization first.')
      return
    }
    if (brandKits.length >= MAX_BRAND_KITS) {
      setStatusMsg(`Brand Kit limit reached (${MAX_BRAND_KITS}/${MAX_BRAND_KITS}).`)
      return
    }
    const noteParts: string[] = [`target_wpm:${kitWpm}`]
    if (pronTerm.trim() && pronPhonetic.trim()) {
      noteParts.push(`pronunciation:${pronTerm.trim()}=${pronPhonetic.trim()}`)
    }
    const normalizedHex = /^#[0-9a-fA-F]{6}$/.test(kitAccent.trim())
      ? kitAccent.trim().toLowerCase()
      : '#3b82f6'
    try {
      const res = await postJson(`/api/v1/orgs/${encodeURIComponent(orgId)}/brand-kits`, {
        name: kitName.trim(),
        primary_color_hex: normalizedHex,
        accent_color_hex: normalizedHex,
        voice_notes: noteParts.join(' | ').slice(0, 2000),
      })
      if (res.ok) {
        setKitName('')
        setPronTerm('')
        setPronPhonetic('')
        setStatusMsg('Channel Brand Kit saved.')
        await loadOrgData()
      } else {
        setStatusMsg('Could not save Channel Brand Kit.')
      }
    } catch {
      setStatusMsg('Network error saving Brand Kit.')
    }
  }

  const filteredLogs = auditFilter.trim()
    ? auditLogs.filter(
        (log) =>
          log.action.toLowerCase().includes(auditFilter.toLowerCase()) ||
          log.actor.toLowerCase().includes(auditFilter.toLowerCase()),
      )
    : auditLogs

  return (
    <div style={appUi.stack}>
      <header style={appUi.card}>
        <div style={appUi.rowBetween}>
          <div>
            <p className="eyebrow" style={{ margin: 0 }}>
              Organization &amp; Enterprise Management
            </p>
            <h1 style={{ fontSize: 'var(--text-xl)', marginTop: 4 }}>
              {activeOrg?.name ?? 'Studio Organization'}
            </h1>
          </div>
          <span className="badge tabular">
            Seats: {members.length} / {seatCap}
          </span>
        </div>
        {statusMsg && (
          <p role="status" style={appUi.statusBanner}>
            {statusMsg}
          </p>
        )}
      </header>

      <section style={appUi.card}>
        <div style={appUi.rowBetween}>
          <h2 style={{ fontSize: 'var(--text-lg)' }}>Members, Teams &amp; RBAC Roles</h2>
          <span className="text-secondary" style={{ fontSize: 'var(--text-xs)' }}>
            Roles: owner · admin · creator · editor
          </span>
        </div>

        <form onSubmit={handleInviteMember} style={appUi.row}>
          <input
            type="email"
            required
            placeholder="teammate@studio.tv"
            aria-label="Member email"
            style={{ ...appUi.input, flex: 2, minWidth: 180 }}
            value={inviteEmail}
            onChange={(e) => setInviteEmail(e.target.value)}
          />
          <select
            aria-label="Invite team"
            style={{ ...appUi.input, flex: 1, minWidth: 130 }}
            value={inviteTeamId}
            onChange={(e) => setInviteTeamId(e.target.value)}
          >
            <option value="">Default team</option>
            {teams.map((t) => (
              <option key={t.id} value={t.id}>
                {t.name}
              </option>
            ))}
          </select>
          <select
            aria-label="Member RBAC role"
            style={{ ...appUi.input, width: 120 }}
            value={inviteRole}
            onChange={(e) => setInviteRole(e.target.value as OrgRole)}
          >
            <option value="owner">owner</option>
            <option value="admin">admin</option>
            <option value="creator">creator</option>
            <option value="editor">editor</option>
          </select>
          <button type="submit" className="btn btn-ink">
            Invite Member
          </button>
        </form>

        {members.length === 0 ? (
          <p className="text-secondary">No organization members loaded yet.</p>
        ) : (
          <div style={{ display: 'grid', gap: 8 }}>
            {members.map((member) => (
              <div key={member.id} className="well" style={appUi.rowBetween}>
                <div>
                  <div className="text-medium">{member.name}</div>
                  <div className="text-secondary mono" style={{ fontSize: 'var(--text-xs)' }}>
                    {member.email} · {member.team ?? 'Studio'}
                  </div>
                </div>
                <select
                  aria-label={`Role for ${member.email}`}
                  style={{ ...appUi.input, width: 120 }}
                  value={member.role}
                  onChange={(e) => void handleUpdateRole(member.id, e.target.value as OrgRole)}
                >
                  <option value="owner">owner</option>
                  <option value="admin">admin</option>
                  <option value="creator">creator</option>
                  <option value="editor">editor</option>
                </select>
              </div>
            ))}
          </div>
        )}
      </section>

      <section style={appUi.card}>
        <div style={appUi.rowBetween}>
          <h2 style={{ fontSize: 'var(--text-lg)' }}>Teams</h2>
          <span className="badge tabular">{teams.length} / 20</span>
        </div>
        <form onSubmit={handleCreateTeam} style={appUi.row}>
          <input
            type="text"
            required
            placeholder="New team name (e.g. Production)"
            aria-label="New team name"
            style={{ ...appUi.input, flex: 1, minWidth: 180 }}
            value={newTeamName}
            onChange={(e) => setNewTeamName(e.target.value)}
          />
          <button type="submit" className="btn btn-ink" disabled={!orgId}>
            Create Team
          </button>
        </form>
        {teams.length === 0 ? (
          <p className="text-secondary">No teams loaded yet.</p>
        ) : (
          <div style={{ display: 'grid', gap: 8 }}>
            {teams.map((t) => (
              <div key={t.id} className="well" style={appUi.rowBetween}>
                <div style={appUi.row}>
                  <strong>{t.name}</strong>
                  {activeTeamId === t.id && <span className="badge badge-green">Active</span>}
                </div>
                <div style={appUi.row}>
                  {activeTeamId !== t.id && (
                    <button
                      type="button"
                      className="btn btn-xs btn-raised"
                      onClick={() => void handleSetActiveTeam(t.id)}
                    >
                      Set Active
                    </button>
                  )}
                  <button
                    type="button"
                    className="btn btn-xs btn-muted"
                    disabled={activeTeamId === t.id}
                    onClick={() => void handleRemoveTeam(t.id)}
                  >
                    Remove
                  </button>
                </div>
              </div>
            ))}
          </div>
        )}
        {teams.length > 0 && members.length > 0 && (
          <form onSubmit={handleAddTeamMember} style={appUi.row}>
            <select
              aria-label="Member to add to team"
              style={{ ...appUi.input, flex: 1 }}
              value={assignUserId}
              onChange={(e) => setAssignUserId(e.target.value)}
              required
            >
              <option value="">Select member…</option>
              {members.map((m) => (
                <option key={m.userId} value={m.userId}>
                  {m.name} ({m.email})
                </option>
              ))}
            </select>
            <select
              aria-label="Target team"
              style={{ ...appUi.input, flex: 1 }}
              value={assignTeamId}
              onChange={(e) => setAssignTeamId(e.target.value)}
              required
            >
              <option value="">Select team…</option>
              {teams.map((t) => (
                <option key={t.id} value={t.id}>
                  {t.name}
                </option>
              ))}
            </select>
            <button type="submit" className="btn btn-raised">
              Add to Team
            </button>
          </form>
        )}
      </section>

      <div className="grid grid-2">
        <section style={appUi.card}>
          <h2 style={{ fontSize: 'var(--text-lg)' }}>Enterprise SAML 2.0 / OIDC SSO</h2>
          <form onSubmit={handleRegisterSso} style={{ display: 'grid', gap: 10 }}>
            <div style={appUi.row}>
              <input
                type="text"
                required
                placeholder="Verified domain (acmemedia.com)"
                aria-label="SSO domain"
                style={{ ...appUi.input, flex: 1 }}
                value={ssoDomain}
                onChange={(e) => setSsoDomain(e.target.value)}
              />
              <select
                aria-label="SSO protocol"
                style={{ ...appUi.input, width: 108 }}
                value={ssoProtocol}
                onChange={(e) => setSsoProtocol(e.target.value as 'saml' | 'oidc')}
              >
                <option value="saml">SAML 2.0</option>
                <option value="oidc">OIDC</option>
              </select>
            </div>
            <input
              type="url"
              required
              placeholder="IdP Issuer URL (https://idp.example.com)"
              aria-label="IdP issuer URL"
              style={appUi.input}
              value={ssoIssuer}
              onChange={(e) => setSsoIssuer(e.target.value)}
            />
            {ssoProtocol === 'oidc' ? (
              <>
                <input
                  type="text"
                  required
                  placeholder="OIDC Client ID"
                  aria-label="OIDC client ID"
                  style={appUi.input}
                  value={ssoClientId}
                  onChange={(e) => setSsoClientId(e.target.value)}
                />
                <input
                  type="password"
                  placeholder="OIDC Client Secret (optional for PKCE / private_key_jwt)"
                  aria-label="OIDC client secret"
                  style={appUi.input}
                  value={ssoClientSecret}
                  onChange={(e) => setSsoClientSecret(e.target.value)}
                />
                <input
                  type="url"
                  placeholder="OIDC Discovery Endpoint URL (optional)"
                  aria-label="OIDC discovery URL"
                  style={appUi.input}
                  value={ssoMetadataUrl}
                  onChange={(e) => setSsoMetadataUrl(e.target.value)}
                />
              </>
            ) : (
              <>
                <input
                  type="url"
                  placeholder="SAML SSO Entry Point URL (defaults to IdP Issuer URL)"
                  aria-label="SAML entry point URL"
                  style={appUi.input}
                  value={ssoEntryPoint}
                  onChange={(e) => setSsoEntryPoint(e.target.value)}
                />
                <textarea
                  rows={3}
                  placeholder="SAML IdP Metadata XML or PEM X.509 Certificate"
                  aria-label="SAML IdP metadata XML or certificate"
                  className="mono"
                  style={appUi.textarea}
                  value={ssoMetadataUrl}
                  onChange={(e) => setSsoMetadataUrl(e.target.value)}
                />
              </>
            )}
            <button type="submit" className="btn btn-ink">
              Register &amp; Verify SSO Provider
            </button>
          </form>
          {ssoProviders.length > 0 && (
            <ul style={{ listStyle: 'none', padding: 0, display: 'grid', gap: 6 }}>
              {ssoProviders.map((p) => (
                <li key={p.id} className="well" style={appUi.rowBetween}>
                  <span>
                    <strong>{p.domain}</strong> · {p.protocol.toUpperCase()}
                  </span>
                  <span className={p.verified ? 'badge badge-green' : 'badge'}>
                    {p.verified ? 'Verified' : 'Pending DNS'}
                  </span>
                </li>
              ))}
            </ul>
          )}
        </section>

        <section style={appUi.card}>
          <h2 style={{ fontSize: 'var(--text-lg)' }}>SCIM 2.0 Directory Sync</h2>
          <p className="text-secondary">
            Automatically provision and deprovision seats from Okta or Microsoft Entra ID.
          </p>
          <div style={appUi.field}>
            <label htmlFor="scim-url" style={appUi.label}>
              SCIM 2.0 Base URL
            </label>
            <div style={appUi.row}>
              <input
                id="scim-url"
                type="text"
                readOnly
                className="mono"
                style={{ ...appUi.input, flex: 1 }}
                value={scimEndpoint}
              />
              <button
                type="button"
                className="btn btn-raised"
                onClick={() => {
                  void navigator.clipboard?.writeText(scimEndpoint)
                  setStatusMsg('SCIM 2.0 endpoint copied.')
                }}
              >
                Copy URL
              </button>
            </div>
          </div>
          <button
            type="button"
            className="btn btn-ink"
            onClick={() => void handleGenerateScimToken()}
          >
            Generate SCIM Bearer Token
          </button>
          {scimToken && (
            <div className="well" style={{ display: 'grid', gap: 6 }}>
              <span style={appUi.label}>One-Time SCIM Bearer Token</span>
              <code className="mono" style={{ wordBreak: 'break-all', fontSize: 'var(--text-xs)' }}>
                {scimToken}
              </code>
            </div>
          )}
        </section>
      </div>

      <section style={appUi.card}>
        <h2 style={{ fontSize: 'var(--text-lg)' }}>Scoped Machine API Keys (OBS / CLI / CI)</h2>
        <form onSubmit={handleCreateApiKey} style={{ display: 'grid', gap: 10 }}>
          <div style={appUi.row}>
            <input
              type="text"
              required
              placeholder="Key label (e.g. OBS Studio Rig A)"
              aria-label="API key name"
              style={{ ...appUi.input, flex: 1, minWidth: 200 }}
              value={keyName}
              onChange={(e) => setKeyName(e.target.value)}
            />
            <button type="submit" className="btn btn-ink">
              Create API Key
            </button>
          </div>
          <div style={appUi.row}>
            {AVAILABLE_SCOPES.map((scope) => (
              <label key={scope} className="badge" style={{ cursor: 'pointer', gap: 6 }}>
                <input
                  type="checkbox"
                  checked={selectedScopes.includes(scope)}
                  onChange={() => toggleScope(scope)}
                />
                <span className="mono">{scope}</span>
              </label>
            ))}
          </div>
        </form>
        {createdKeySecret && (
          <div className="well" style={{ display: 'grid', gap: 4 }}>
            <strong style={{ fontSize: 'var(--text-xs)' }}>Copy your new API key now:</strong>
            <code className="mono" style={{ wordBreak: 'break-all' }}>
              {createdKeySecret}
            </code>
          </div>
        )}
        {apiKeys.length > 0 && (
          <div style={{ display: 'grid', gap: 8 }}>
            {apiKeys.map((key) => (
              <div key={key.id} className="well" style={appUi.rowBetween}>
                <div>
                  <strong>{key.name}</strong>{' '}
                  <span className="mono text-secondary">{key.prefix}</span>
                  <div className="text-secondary mono" style={{ fontSize: 'var(--text-2xs)' }}>
                    {key.scopes.length > 0 ? key.scopes.join(', ') : 'No scopes assigned'}
                  </div>
                </div>
                <button
                  type="button"
                  className="btn btn-xs btn-muted"
                  onClick={() => void handleRevokeApiKey(key.id)}
                >
                  Revoke
                </button>
              </div>
            ))}
          </div>
        )}
      </section>

      <section style={appUi.card}>
        <div style={appUi.rowBetween}>
          <h2 style={{ fontSize: 'var(--text-lg)' }}>
            Channel Brand Kits &amp; Shared Pronunciation Dictionaries
          </h2>
          <span className="badge tabular">
            {brandKits.length} / {MAX_BRAND_KITS} Brand Kits
          </span>
        </div>
        <form onSubmit={handleCreateBrandKit} style={{ display: 'grid', gap: 10 }}>
          <div style={appUi.row}>
            <input
              type="text"
              required
              placeholder="Channel Brand Kit name"
              aria-label="Brand kit name"
              style={{ ...appUi.input, flex: 2, minWidth: 180 }}
              value={kitName}
              onChange={(e) => setKitName(e.target.value)}
            />
            <input
              type="color"
              aria-label="Brand accent color"
              style={{ width: 42, height: 34, border: 0, background: 'none' }}
              value={kitAccent}
              onChange={(e) => setKitAccent(e.target.value)}
            />
            <input
              type="number"
              min={80}
              max={240}
              aria-label="Target WPM"
              style={{ ...appUi.input, width: 100 }}
              value={kitWpm}
              onChange={(e) => setKitWpm(Number(e.target.value) || 145)}
            />
          </div>
          <div style={appUi.row}>
            <input
              type="text"
              placeholder="Pronunciation term (e.g. Dante)"
              aria-label="Pronunciation term"
              style={{ ...appUi.input, flex: 1 }}
              value={pronTerm}
              onChange={(e) => setPronTerm(e.target.value)}
            />
            <input
              type="text"
              placeholder="Phonetic cue (e.g. DAHN-tay)"
              aria-label="Pronunciation phonetic cue"
              style={{ ...appUi.input, flex: 1 }}
              value={pronPhonetic}
              onChange={(e) => setPronPhonetic(e.target.value)}
            />
            <button
              type="submit"
              className="btn btn-ink"
              disabled={brandKits.length >= MAX_BRAND_KITS}
            >
              Save Brand Kit
            </button>
          </div>
        </form>
        {brandKits.length > 0 && (
          <div className="grid grid-2">
            {brandKits.map((kit) => (
              <div key={kit.id} className="well" style={{ display: 'grid', gap: 6 }}>
                <div style={appUi.rowBetween}>
                  <strong>{kit.name}</strong>
                  <span className="badge tabular">{kit.targetWpm} WPM</span>
                </div>
                {kit.pronunciations.length > 0 && (
                  <p className="text-secondary mono" style={{ fontSize: 'var(--text-xs)' }}>
                    {kit.pronunciations.map((p) => `${p.term} → ${p.phonetic}`).join(' · ')}
                  </p>
                )}
              </div>
            ))}
          </div>
        )}
      </section>

      <section style={appUi.card}>
        <div style={appUi.rowBetween}>
          <h2 style={{ fontSize: 'var(--text-lg)' }}>Immutable Organization Audit Log</h2>
          <input
            type="search"
            placeholder="Filter actor or action…"
            aria-label="Filter audit logs"
            style={{ ...appUi.input, width: 220 }}
            value={auditFilter}
            onChange={(e) => setAuditFilter(e.target.value)}
          />
        </div>
        {filteredLogs.length === 0 ? (
          <p className="text-secondary">
            Audit events (SSO logins, NDA policy changes, SHA-256 approvals, SCIM syncs) appear here in append-only order.
          </p>
        ) : (
          <div style={{ overflowX: 'auto' }}>
            <table style={{ width: '100%', borderCollapse: 'collapse', fontSize: 'var(--text-xs)' }}>
              <thead>
                <tr style={{ textAlign: 'left', borderBottom: '1px solid var(--line)' }}>
                  <th style={{ padding: '6px 8px' }}>Timestamp</th>
                  <th style={{ padding: '6px 8px' }}>Actor</th>
                  <th style={{ padding: '6px 8px' }}>Action</th>
                  <th style={{ padding: '6px 8px' }}>Target</th>
                  <th style={{ padding: '6px 8px' }}>Status</th>
                </tr>
              </thead>
              <tbody>
                {filteredLogs.map((log) => (
                  <tr key={log.id} style={{ borderBottom: '1px solid var(--line-faint)' }}>
                    <td className="mono tabular" style={{ padding: '6px 8px' }}>
                      {log.timestamp}
                    </td>
                    <td style={{ padding: '6px 8px' }}>{log.actor}</td>
                    <td className="mono" style={{ padding: '6px 8px' }}>
                      {log.action}
                    </td>
                    <td style={{ padding: '6px 8px' }}>{log.target}</td>
                    <td style={{ padding: '6px 8px' }}>{log.status}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}
      </section>
    </div>
  )
}
