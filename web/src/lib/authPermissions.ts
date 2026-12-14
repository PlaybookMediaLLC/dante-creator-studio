import { createAccessControl } from 'better-auth/plugins/access'
import {
  adminAc,
  defaultStatements,
  ownerAc,
} from 'better-auth/plugins/organization/access'

/**
 * Dante Studio Organization RBAC statement catalog extending Better Auth's
 * built-in organization, member, invitation, team, and AC statements.
 */
export const danteAuthStatements = {
  ...defaultStatements,
  script: ['create', 'read', 'update', 'delete', 'export'],
  approval: ['create', 'lock', 'revoke'],
  director: ['host', 'direct', 'cue'],
  brandKit: ['manage'],
  billing: ['read', 'manage', 'refund'],
  ndaPolicy: ['manage'],
  auditLog: ['read'],
  sso: ['manage'],
  scim: ['manage'],
} as const

export const danteAccessControl = createAccessControl(danteAuthStatements)

/** Alias matching Better Auth organization plugin convention. */
export const ac = danteAccessControl

/**
 * Organization Owner: full studio & enterprise governance, including
 * destructive organization actions and billing refunds.
 */
export const ownerRole = danteAccessControl.newRole({
  ...ownerAc.statements,
  script: ['create', 'read', 'update', 'delete', 'export'],
  approval: ['create', 'lock', 'revoke'],
  director: ['host', 'direct', 'cue'],
  brandKit: ['manage'],
  billing: ['read', 'manage', 'refund'],
  ndaPolicy: ['manage'],
  auditLog: ['read'],
  sso: ['manage'],
  scim: ['manage'],
})

/**
 * Organization Admin: manages members, teams, SSO, SCIM, brand kits, NDA
 * policies, audit logs, and billing subscriptions — cannot delete the
 * organization or issue billing refunds (owner-only).
 */
export const adminRole = danteAccessControl.newRole({
  ...adminAc.statements,
  script: ['create', 'read', 'update', 'delete', 'export'],
  approval: ['create', 'lock', 'revoke'],
  director: ['host', 'direct', 'cue'],
  brandKit: ['manage'],
  billing: ['read', 'manage'],
  ndaPolicy: ['manage'],
  auditLog: ['read'],
  sso: ['manage'],
  scim: ['manage'],
})

/**
 * Creator (talent / showrunner / producer): full script lifecycle, approval
 * creation and locking, live Director Console hosting & cueing, and read-only
 * billing visibility. No enterprise governance, member management, or revocation
 * of locked approvals.
 */
export const creatorRole = danteAccessControl.newRole({
  script: ['create', 'read', 'update', 'delete', 'export'],
  approval: ['create', 'lock'],
  director: ['host', 'direct', 'cue'],
  billing: ['read'],
})

/**
 * Editor (scriptwriter / assistant editor): least-privilege drafting, exporting,
 * requesting approvals, and sending Director cues. Cannot delete scripts, lock
 * or revoke approvals, host/direct live sessions, or view billing/audit/SSO.
 */
export const editorRole = danteAccessControl.newRole({
  script: ['create', 'read', 'update', 'export'],
  approval: ['create'],
  director: ['cue'],
})

export const danteRoles = {
  owner: ownerRole,
  admin: adminRole,
  creator: creatorRole,
  editor: editorRole,
} as const

export type DanteRoleName = keyof typeof danteRoles

export type DantePermissionRequest = Parameters<typeof ownerRole.authorize>[0]

export function isDanteRoleName(value: string): value is DanteRoleName {
  return value === 'owner' || value === 'admin' || value === 'creator' || value === 'editor'
}

export function authorizeDanteRole(
  roleName: DanteRoleName,
  permissions: DantePermissionRequest,
  connector: 'AND' | 'OR' = 'AND',
): boolean {
  const role = danteRoles[roleName]
  const result = role.authorize(permissions, connector)
  return result.success
}
