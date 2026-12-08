import { SITE } from '../data/site'

/**
 * Canonical URL allowlist, path-traversal security policy & bounded HTTP body
 * reader for all server-side GitHub/Sparkle proxy operations (`ADR-001`, `ADR-004`, `ADR-008`).
 *
 * All server modules (`appcast.ts`, `releases.ts`) MUST delegate HTTPS host,
 * repository-prefix, port, userinfo, traversal, and bounded-read validation here
 * rather than maintaining divergent implementations.
 */

export const GITHUB_REPO_PREFIXES: readonly string[] = [
  `/${SITE.githubRepo}/`,
  // Older appcast items still point at the pre-rename repository path.
  '/PlaybookMediaLLC/textream/',
]

export const GITHUB_RELEASE_PREFIXES: readonly string[] = [
  `/${SITE.githubRepo}/releases/`,
  '/PlaybookMediaLLC/textream/releases/',
]

export const ALLOWED_DOWNLOAD_HOSTS: ReadonlySet<string> = new Set([
  'github.com',
  'objects.githubusercontent.com',
  'release-assets.githubusercontent.com',
])

export const ALLOWED_APPCAST_HOSTS: ReadonlySet<string> = new Set([
  ...ALLOWED_DOWNLOAD_HOSTS,
  'creators.usedante.app',
])

export const ALLOWED_RELEASE_NOTES_HOSTS: ReadonlySet<string> = new Set([
  'creators.usedante.app',
  'github.com',
])

const ASCII_CTRL_OR_SPACE_RE = /[\u0000-\u0020\u007f]/
const UNSAFE_PATH_RE = /\\|%(?:2[ef]|5c|25(?:2[ef]|5c))|(?:^|\/)\.\.?(?:\/|$)/i
const utf8Encoder = new TextEncoder()

export function hasUnsafePathTraversal(rawUrl: string, pathname: string): boolean {
  const qIdx = rawUrl.search(/[?#]/)
  const beforeQuery = qIdx >= 0 ? rawUrl.slice(0, qIdx) : rawUrl
  if (beforeQuery.includes('\\')) {
    return true
  }
  const schemeEnd = beforeQuery.indexOf('://')
  const firstSlash = schemeEnd >= 0 ? beforeQuery.indexOf('/', schemeEnd + 3) : -1
  const rawPath = firstSlash >= 0 ? beforeQuery.slice(firstSlash) : ''
  // Inspect BOTH rawPath and normalized pathname so WHATWG normalization cannot smuggle traversal or encodings.
  return UNSAFE_PATH_RE.test(rawPath) || UNSAFE_PATH_RE.test(pathname)
}

function normalizePathname(pathname: string): string {
  const collapsed = pathname.includes('//') ? pathname.replace(/\/+/g, '/') : pathname
  return collapsed.length > 1 && collapsed.endsWith('/') ? collapsed.slice(0, -1) : collapsed
}

function parseStrictHttpsUrl(raw: string | undefined): { parsed: URL; host: string; normPath: string } | null {
  if (!raw || !raw.trim()) return null
  const trimmed = raw.trim()
  // Reject ASCII control chars (\t, \r, \n, NUL) & embedded spaces before WHATWG URL silently strips them.
  if (ASCII_CTRL_OR_SPACE_RE.test(trimmed)) return null
  try {
    const parsed = new URL(trimmed)
    if (parsed.protocol !== 'https:') return null
    if (parsed.username || parsed.password) return null
    if (parsed.port && parsed.port !== '443') return null
    if (hasUnsafePathTraversal(trimmed, parsed.pathname)) return null
    return {
      parsed,
      host: parsed.hostname.toLowerCase(),
      normPath: normalizePathname(parsed.pathname),
    }
  } catch {
    return null
  }
}

/** Single-parse validator returning the canonical serialized URL string or null (avoids double URL parsing). */
export function parseAllowedGitHubDownloadUrl(raw: string | undefined): string | null {
  const info = parseStrictHttpsUrl(raw)
  if (!info) return null
  const { parsed, host } = info
  if (!ALLOWED_DOWNLOAD_HOSTS.has(host)) return null
  if (host === 'github.com' && !GITHUB_REPO_PREFIXES.some((prefix) => parsed.pathname.startsWith(prefix))) {
    return null
  }
  return parsed.toString()
}

export function isAllowedGitHubDownloadUrl(raw: string | undefined): boolean {
  return parseAllowedGitHubDownloadUrl(raw) !== null
}

export function isAllowedAppcastUrl(raw: string | undefined): boolean {
  const info = parseStrictHttpsUrl(raw)
  if (!info) return false
  const { parsed, host, normPath } = info
  if (!ALLOWED_APPCAST_HOSTS.has(host)) return false
  if (host === 'github.com' && !GITHUB_REPO_PREFIXES.some((prefix) => parsed.pathname.startsWith(prefix))) {
    return false
  }
  // Prevent self-recursion back onto the Worker's own appcast route (percent-decoded, case & slash insensitive).
  if (host === 'creators.usedante.app') {
    let decodedNormPath: string
    try {
      decodedNormPath = normalizePathname(decodeURIComponent(normPath)).toLowerCase()
    } catch {
      return false
    }
    if (decodedNormPath === '/appcast.xml') {
      return false
    }
  }
  return true
}

export function isAllowedReleaseNotesUrl(raw: string | undefined): boolean {
  const info = parseStrictHttpsUrl(raw)
  if (!info) return false
  const { parsed, host, normPath } = info
  if (!ALLOWED_RELEASE_NOTES_HOSTS.has(host)) return false
  if (host === 'creators.usedante.app') {
    return normPath === '/changelog'
  }
  if (host === 'github.com') {
    return GITHUB_RELEASE_PREFIXES.some((prefix) => parsed.pathname.startsWith(prefix))
  }
  return false
}

export function utf8ByteLength(text: string): number {
  return utf8Encoder.encode(text).byteLength
}

/** Canonical bounded UTF-8 response reader shared by appcast.ts and releases.ts (safe cancellation). */
export async function readBoundedText(response: Response, maxBytes: number): Promise<string | null> {
  const declared = Number(response.headers.get('content-length') ?? '')
  if (Number.isFinite(declared) && declared > maxBytes) {
    await response.body?.cancel().catch(() => {})
    return null
  }
  if (!response.body) {
    const text = await response.text()
    return utf8ByteLength(text) <= maxBytes ? text : null
  }

  const reader = response.body.getReader()
  const chunks: Uint8Array[] = []
  let total = 0
  try {
    while (true) {
      const { done, value } = await reader.read()
      if (done) break
      if (!value) continue
      total += value.byteLength
      if (total > maxBytes) {
        await reader.cancel().catch(() => {})
        return null
      }
      chunks.push(value)
    }
  } finally {
    reader.releaseLock()
  }

  const combined = new Uint8Array(total)
  let offset = 0
  for (const chunk of chunks) {
    combined.set(chunk, offset)
    offset += chunk.byteLength
  }
  return new TextDecoder('utf-8').decode(combined)
}
