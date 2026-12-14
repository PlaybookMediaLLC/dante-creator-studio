// SPDX-License-Identifier: Apache-2.0
// Fail-closed loopback-only origin & DNS safety guard for local workspace seeding.

import { lookup as defaultDnsLookup } from 'node:dns/promises'

const ASCII_CTRL_OR_SPACE_RE = /[\u0000-\u0020\u007f]/
const PRODUCTION_HOST_RE = /(^|\.)usedante\.app$/i

/**
 * Strips brackets from an IPv6 literal and lowercases the hostname WITHOUT
 * silently stripping trailing dots (which must be explicitly rejected).
 * @param {string} hostname
 * @returns {string}
 */
export function normalizeHostname(hostname) {
  const trimmed = hostname.trim().toLowerCase()
  if (trimmed.startsWith('[') && trimmed.endsWith(']')) {
    return trimmed.slice(1, -1)
  }
  return trimmed
}

/**
 * Returns true strictly for loopback hosts (`localhost`, `127.0.0.1`, `::1`, or `127.x.y.z`).
 * Rejects trailing dots (`localhost.`, `localhost..`), `0.0.0.0`, `[::]`, IPv6-mapped IPv4
 * (`::ffff:127.0.0.1` / `::ffff:7f00:1`), RFC1918 LAN ranges, public domains, and metadata IPs.
 * @param {string} rawHostname
 * @returns {boolean}
 */
export function isStrictLoopbackHost(rawHostname) {
  const host = normalizeHostname(rawHostname)
  if (!host || host.endsWith('.')) return false
  if (host === 'localhost' || host === '127.0.0.1' || host === '::1') {
    return true
  }
  // Standard IPv4 127.0.0.0/8 loopback block (e.g. 127.0.0.2)
  if (/^127\.(?:[0-9]{1,3})\.(?:[0-9]{1,3})\.(?:[0-9]{1,3})$/.test(host)) {
    const octets = host.split('.').map((part) => Number(part))
    return octets.every((n) => Number.isInteger(n) && n >= 0 && n <= 255)
  }
  return false
}

/**
 * Returns true strictly for resolved loopback IP addresses (never accepts hostname strings).
 * @param {string} address
 * @returns {boolean}
 */
export function isStrictLoopbackIp(address) {
  const ip = normalizeHostname(address)
  if (ip === '::1' || ip === '127.0.0.1') return true
  if (/^127\.(?:[0-9]{1,3})\.(?:[0-9]{1,3})\.(?:[0-9]{1,3})$/.test(ip)) {
    const octets = ip.split('.').map((part) => Number(part))
    return octets.every((n) => Number.isInteger(n) && n >= 0 && n <= 255)
  }
  return false
}

/**
 * Validates that a target origin for workspace seeding is strictly a clean
 * local loopback HTTP(S) origin with no credentials, no port 0, no trailing dot,
 * no path/query/hash smuggling, and never targeting production domains.
 *
 * @param {string} rawOrigin
 * @param {string} label
 * @returns {{ ok: true, origin: string, url: URL } | { ok: false, error: string }}
 */
export function validateLoopbackOrigin(rawOrigin, label = 'origin') {
  const trimmed = typeof rawOrigin === 'string' ? rawOrigin.trim() : ''
  if (!trimmed) {
    return { ok: false, error: `${label} is required.` }
  }
  if (ASCII_CTRL_OR_SPACE_RE.test(trimmed)) {
    return { ok: false, error: `${label} contains control characters or whitespace.` }
  }

  let parsed
  try {
    parsed = new URL(trimmed)
  } catch {
    return { ok: false, error: `${label} is not a valid URL: ${trimmed}` }
  }

  if (parsed.protocol !== 'http:' && parsed.protocol !== 'https:') {
    return {
      ok: false,
      error: `${label} must use http:// or https:// (got ${parsed.protocol}).`,
    }
  }

  if (parsed.username || parsed.password) {
    return {
      ok: false,
      error: `${label} must not embed username/password credentials.`,
    }
  }

  if (parsed.port === '0') {
    return {
      ok: false,
      error: `${label} must not use port 0.`,
    }
  }

  if (parsed.pathname !== '/' || parsed.search !== '' || parsed.hash !== '') {
    return {
      ok: false,
      error: `${label} must be a bare origin with no path, query, or hash (e.g. http://127.0.0.1:4173).`,
    }
  }

  const host = normalizeHostname(parsed.hostname)
  if (!host || host.endsWith('.')) {
    return {
      ok: false,
      error: `SAFETY BLOCK: ${label} hostname "${host || parsed.hostname}" must not be empty or end with a trailing dot.`,
    }
  }

  if (PRODUCTION_HOST_RE.test(host)) {
    return {
      ok: false,
      error: `SAFETY BLOCK: refusing to seed production host "${host}" for ${label}. Local loopback only.`,
    }
  }

  if (!isStrictLoopbackHost(host)) {
    return {
      ok: false,
      error: `SAFETY BLOCK: ${label} host "${host}" is not loopback. Only localhost, 127.0.0.1, or [::1] are allowed.`,
    }
  }

  return { ok: true, origin: parsed.origin, url: parsed }
}

/**
 * Validates all three local stack origins (Web, Auth, Go API) fail-closed.
 * @param {{ webOrigin: string, authOrigin: string, apiOrigin: string }} origins
 * @returns {{ webOrigin: string, authOrigin: string, apiOrigin: string }}
 */
export function assertAllOriginsSafe(origins) {
  const web = validateLoopbackOrigin(origins.webOrigin, 'Web origin (--web-origin)')
  if (!web.ok) throw new Error(web.error)

  const auth = validateLoopbackOrigin(origins.authOrigin, 'Auth origin (--auth-origin)')
  if (!auth.ok) throw new Error(auth.error)

  const api = validateLoopbackOrigin(origins.apiOrigin, 'Go API origin (--api-origin)')
  if (!api.ok) throw new Error(api.error)

  return {
    webOrigin: web.origin,
    authOrigin: auth.origin,
    apiOrigin: api.origin,
  }
}

/**
 * Verifies DNS resolution for hostname-based loopback origins (like `localhost`)
 * resolves strictly to loopback IP addresses (`127.0.0.0/8` or `::1`), defending
 * against `/etc/hosts` or resolver hijacking.
 *
 * @param {string} origin
 * @param {(hostname: string, opts: { all: true }) => Promise<Array<{ address: string }>>} [lookupImpl]
 */
export async function assertOriginResolvesToLoopback(origin, lookupImpl = defaultDnsLookup) {
  const checked = validateLoopbackOrigin(origin, 'DNS check origin')
  if (!checked.ok) {
    throw new Error(checked.error)
  }
  const host = normalizeHostname(checked.url.hostname)
  if (isStrictLoopbackIp(host)) {
    return
  }

  let records
  try {
    records = await lookupImpl(host, { all: true })
  } catch (err) {
    throw new Error(
      `SAFETY BLOCK: failed to resolve loopback hostname "${host}": ${err instanceof Error ? err.message : String(err)}`,
    )
  }

  if (!Array.isArray(records) || records.length === 0) {
    throw new Error(`SAFETY BLOCK: hostname "${host}" returned zero DNS records.`)
  }

  for (const rec of records) {
    if (!isStrictLoopbackIp(rec.address)) {
      throw new Error(
        `SAFETY BLOCK: hostname "${host}" resolved to non-loopback address "${rec.address}". Refusing to connect.`,
      )
    }
  }
}

/**
 * Validates an optional local PostgreSQL URL used strictly to mark `@studio.local`
 * dev accounts as email-verified.
 * @param {string} rawUrl
 * @returns {{ ok: true, url: string } | { ok: false, error: string }}
 */
export function validateLoopbackDatabaseUrl(rawUrl) {
  const trimmed = typeof rawUrl === 'string' ? rawUrl.trim() : ''
  if (!trimmed) {
    return { ok: false, error: 'Database URL is empty.' }
  }
  if (ASCII_CTRL_OR_SPACE_RE.test(trimmed)) {
    return { ok: false, error: 'Database URL contains control characters or whitespace.' }
  }
  let parsed
  try {
    parsed = new URL(trimmed)
  } catch {
    return { ok: false, error: 'Database URL is not a valid URL.' }
  }
  if (parsed.protocol !== 'postgres:' && parsed.protocol !== 'postgresql:') {
    return { ok: false, error: `Database URL must use postgres:// or postgresql:// (got ${parsed.protocol}).` }
  }
  if (parsed.port === '0') {
    return { ok: false, error: 'Database URL must not use port 0.' }
  }
  const host = normalizeHostname(parsed.hostname)
  if (!isStrictLoopbackHost(host)) {
    return {
      ok: false,
      error: `SAFETY BLOCK: database host "${host}" is not loopback. Refusing to connect.`,
    }
  }
  return { ok: true, url: trimmed }
}

/**
 * Redacts sensitive tokens for safe terminal/JSON logging while keeping a short
 * recognizable prefix when non-empty.
 * @param {string | null | undefined} value
 * @returns {string}
 */
export function redactToken(value) {
  if (!value || typeof value !== 'string') return '(none)'
  if (value.length <= 12) return '***REDACTED***'
  return `${value.slice(0, 8)}…${value.slice(-4)}`
}

/**
 * Masks the trailing capability token segment of `/review/<token>` or `/handoff/<token>` URLs
 * when secret display is disabled.
 * @param {string | null | undefined} rawUrl
 * @returns {string | null}
 */
export function redactCapabilityUrl(rawUrl) {
  if (!rawUrl || typeof rawUrl !== 'string') return null
  try {
    const parsed = new URL(rawUrl)
    const parts = parsed.pathname.split('/').filter(Boolean)
    if (parts.length >= 2) {
      const last = parts[parts.length - 1]
      parts[parts.length - 1] = redactToken(last)
      return `${parsed.origin}/${parts.join('/')}`
    }
    return parsed.origin
  } catch {
    return '***REDACTED***'
  }
}
