import { SITE } from '../data/site'

const GITHUB_REPO_PREFIXES = [
  `/${SITE.githubRepo}/`,
  // Older appcast items still point at the pre-rename repository path.
  '/PlaybookMediaLLC/textream/',
]

const GITHUB_RELEASE_PREFIXES = [
  `/${SITE.githubRepo}/releases/`,
  '/PlaybookMediaLLC/textream/releases/',
]

const ALLOWED_APPCAST_HOSTS = new Set([
  'github.com',
  'objects.githubusercontent.com',
  'release-assets.githubusercontent.com',
  'creators.usedante.app',
])

const ALLOWED_RELEASE_NOTES_HOSTS = new Set([
  'creators.usedante.app',
  'github.com',
])

const SUCCESS_CACHE_TTL_MS = 5 * 60 * 1000
const FAILURE_BACKOFF_TTL_MS = 60 * 1000
const FETCH_TIMEOUT_MS = 3000
const MAX_APPCAST_BYTES = 256 * 1024
const MAX_REDIRECT_HOPS = 5

export const UPSTREAM_APPCAST_URL = `https://github.com/${SITE.githubRepo}/releases/latest/download/appcast.xml`

export interface AppcastFetchResult {
  ok: boolean
  xml?: string
  status: number
  source: 'fresh' | 'cache' | 'stale' | 'unavailable'
}

let cachedAppcast: { xml: string; expiresAt: number } | null = null
let failureBackoffUntil = 0

export function _resetAppcastCacheForTests() {
  cachedAppcast = null
  failureBackoffUntil = 0
}

function hasUnsafePathTraversal(rawUrl: string, pathname: string): boolean {
  const beforeQuery = rawUrl.split(/[?#]/, 1)[0] ?? ''
  if (beforeQuery.includes('\\')) {
    return true
  }
  const authorityAndPath = beforeQuery.split('://', 2)[1] ?? ''
  const firstSlash = authorityAndPath.indexOf('/')
  const rawPath = firstSlash >= 0 ? authorityAndPath.slice(firstSlash) : ''
  const lowerRawPath = rawPath.toLowerCase()
  if (
    lowerRawPath.includes('%2e') ||
    lowerRawPath.includes('%2f') ||
    lowerRawPath.includes('%5c')
  ) {
    return true
  }
  for (const candidate of [rawPath, pathname]) {
    if (candidate.split('/').some((seg) => seg === '.' || seg === '..')) {
      return true
    }
  }
  return false
}

export function isAllowedAppcastUrl(raw: string | undefined): boolean {
  if (!raw || !raw.trim()) return false
  const trimmed = raw.trim()
  try {
    const parsed = new URL(trimmed)
    if (parsed.protocol !== 'https:') return false
    if (parsed.username || parsed.password) return false
    if (parsed.port && parsed.port !== '443') return false
    if (hasUnsafePathTraversal(trimmed, parsed.pathname)) return false
    const host = parsed.hostname.toLowerCase()
    if (!ALLOWED_APPCAST_HOSTS.has(host)) return false
    if (host === 'github.com' && !GITHUB_REPO_PREFIXES.some((prefix) => parsed.pathname.startsWith(prefix))) {
      return false
    }
    return true
  } catch {
    return false
  }
}

export function isAllowedReleaseNotesUrl(raw: string | undefined): boolean {
  if (!raw || !raw.trim()) return false
  const trimmed = raw.trim()
  try {
    const parsed = new URL(trimmed)
    if (parsed.protocol !== 'https:') return false
    if (parsed.username || parsed.password) return false
    if (parsed.port && parsed.port !== '443') return false
    if (hasUnsafePathTraversal(trimmed, parsed.pathname)) return false
    const host = parsed.hostname.toLowerCase()
    if (!ALLOWED_RELEASE_NOTES_HOSTS.has(host)) return false
    if (host === 'creators.usedante.app') {
      return parsed.pathname === '/changelog' || parsed.pathname === '/changelog/'
    }
    if (host === 'github.com') {
      return GITHUB_RELEASE_PREFIXES.some((prefix) => parsed.pathname.startsWith(prefix))
    }
    return false
  } catch {
    return false
  }
}

export function isValidBase64Ed25519Signature(raw: string | undefined): boolean {
  if (!raw) return false
  const trimmed = raw.trim()
  if (!trimmed || trimmed.length % 4 !== 0) return false
  if (!/^[A-Za-z0-9+/]+={0,2}$/.test(trimmed)) return false
  try {
    const binary = atob(trimmed)
    if (binary.length !== 64) return false
    for (let i = 0; i < binary.length; i += 1) {
      if (binary.charCodeAt(i) !== 0) return true
    }
    return false
  } catch {
    return false
  }
}

/**
 * Strips XML comments in guaranteed O(N) time without regex backtracking.
 * Returns null if an unclosed comment (`<!--` without matching `-->`) is found.
 */
function stripXmlComments(input: string): string | null {
  let cursor = 0
  let out = ''
  while (cursor < input.length) {
    const openIdx = input.indexOf('<!--', cursor)
    if (openIdx === -1) {
      out += input.slice(cursor)
      break
    }
    out += input.slice(cursor, openIdx)
    const closeIdx = input.indexOf('-->', openIdx + 4)
    if (closeIdx === -1) {
      return null
    }
    cursor = closeIdx + 3
  }
  return out.trim()
}

/**
 * Validates that an upstream Sparkle appcast payload is well-formed enough to
 * serve safely, contains no DTD/entity declarations, has valid 64-byte Ed25519
 * signatures, and uses allowlisted HTTPS hosts for all enclosures and release notes.
 */
export function validateAppcastXmlPayload(xml: string): boolean {
  if (xml.length > MAX_APPCAST_BYTES) {
    return false
  }
  const trimmed = xml.trim()
  if (!trimmed.startsWith('<?xml') && !trimmed.startsWith('<rss')) {
    return false
  }

  // Reject XML entity expansion / DOCTYPE tricks before stripping comments
  if (/<!DOCTYPE\b|<!ENTITY\b/i.test(trimmed)) {
    return false
  }

  // Strip XML comments in linear time so commented-out enclosures cannot spoof validation
  const withoutComments = stripXmlComments(trimmed)
  if (withoutComments === null) {
    return false
  }

  if (!/<rss\b[^>]*>/i.test(withoutComments) || !/<channel\b[^>]*>/i.test(withoutComments)) {
    return false
  }
  if (!/<\/rss>\s*$/i.test(withoutComments)) {
    return false
  }

  const enclosureMatches = [...withoutComments.matchAll(/<enclosure\b([^>]*)\/?>/gi)]
  if (enclosureMatches.length === 0) {
    return false
  }

  for (const match of enclosureMatches) {
    const attrs = match[1] ?? ''
    const urlMatch = /\burl\s*=\s*(?:"([^"]+)"|'([^']+)')/i.exec(attrs)
    const sigMatch = /\bsparkle:edSignature\s*=\s*(?:"([^"]+)"|'([^']+)')/i.exec(attrs)
    const rawUrl = urlMatch?.[1] ?? urlMatch?.[2]
    const rawSig = sigMatch?.[1] ?? sigMatch?.[2]

    // Reject XML character/entity references inside URLs so `&#46;&#46;` cannot smuggle path traversal.
    if (!rawUrl || rawUrl.includes('&') || !isAllowedAppcastUrl(rawUrl) || !isValidBase64Ed25519Signature(rawSig)) {
      return false
    }
  }

  const releaseNotesOpenCount = [...withoutComments.matchAll(/<sparkle:releaseNotesLink\b/gi)].length
  const releaseNotesMatches = [
    ...withoutComments.matchAll(/<sparkle:releaseNotesLink\b[^>]*>([^<]*)<\/sparkle:releaseNotesLink>/gi),
  ]
  if (releaseNotesMatches.length !== releaseNotesOpenCount) {
    return false
  }
  for (const match of releaseNotesMatches) {
    const link = (match[1] ?? '').trim()
    if (link.includes('&') || !isAllowedReleaseNotesUrl(link)) {
      return false
    }
  }

  return true
}

async function readBoundedText(response: Response, maxBytes: number): Promise<string | null> {
  const declared = Number(response.headers.get('content-length') ?? '')
  if (Number.isFinite(declared) && declared > maxBytes) {
    void response.body?.cancel()
    return null
  }
  if (!response.body) {
    const text = await response.text()
    return text.length <= maxBytes ? text : null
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
        void reader.cancel()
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

async function fetchWithValidatedRedirects(
  startUrl: string,
  fetchImpl: typeof fetch,
): Promise<Response | null> {
  let currentUrl = startUrl
  for (let hop = 0; hop <= MAX_REDIRECT_HOPS; hop += 1) {
    if (!isAllowedAppcastUrl(currentUrl)) {
      return null
    }
    const requestInit: RequestInit & {
      cf?: {
        cacheEverything: boolean
        cacheTtlByStatus: Record<string, number>
      }
    } = {
      headers: {
        Accept: 'application/rss+xml, application/xml, text/xml',
        'User-Agent': 'dante-for-creators-appcast/1.0',
      },
      redirect: 'manual',
      signal: AbortSignal.timeout(FETCH_TIMEOUT_MS),
      cf: {
        cacheEverything: true,
        cacheTtlByStatus: { '200-299': 300, '400-599': 60 },
      },
    }

    const response = await fetchImpl(currentUrl, requestInit)

    if (response.status >= 300 && response.status < 400) {
      const location = response.headers.get('location')
      void response.body?.cancel()
      if (!location) return null
      try {
        currentUrl = new URL(location, currentUrl).toString()
      } catch {
        return null
      }
      continue
    }

    if (response.url && !isAllowedAppcastUrl(response.url)) {
      void response.body?.cancel()
      return null
    }
    return response
  }
  return null
}

export async function fetchSparkleAppcast(
  fetchImpl: typeof fetch = fetch,
): Promise<AppcastFetchResult> {
  const now = Date.now()
  if (cachedAppcast && cachedAppcast.expiresAt > now) {
    return { ok: true, xml: cachedAppcast.xml, status: 200, source: 'cache' }
  }

  if (failureBackoffUntil > now) {
    if (cachedAppcast) {
      return { ok: true, xml: cachedAppcast.xml, status: 200, source: 'stale' }
    }
    return { ok: false, status: 503, source: 'unavailable' }
  }

  try {
    const response = await fetchWithValidatedRedirects(UPSTREAM_APPCAST_URL, fetchImpl)
    if (!response) {
      failureBackoffUntil = Date.now() + FAILURE_BACKOFF_TTL_MS
      if (cachedAppcast) {
        return { ok: true, xml: cachedAppcast.xml, status: 200, source: 'stale' }
      }
      return { ok: false, status: 502, source: 'unavailable' }
    }

    if (!response.ok) {
      void response.body?.cancel()
      failureBackoffUntil = Date.now() + FAILURE_BACKOFF_TTL_MS
      if (cachedAppcast) {
        return { ok: true, xml: cachedAppcast.xml, status: 200, source: 'stale' }
      }
      return { ok: false, status: 503, source: 'unavailable' }
    }

    const body = await readBoundedText(response, MAX_APPCAST_BYTES)
    if (!body || !validateAppcastXmlPayload(body)) {
      failureBackoffUntil = Date.now() + FAILURE_BACKOFF_TTL_MS
      if (cachedAppcast) {
        return { ok: true, xml: cachedAppcast.xml, status: 200, source: 'stale' }
      }
      return { ok: false, status: 502, source: 'unavailable' }
    }

    cachedAppcast = {
      xml: body,
      expiresAt: Date.now() + SUCCESS_CACHE_TTL_MS,
    }
    failureBackoffUntil = 0
    return { ok: true, xml: body, status: 200, source: 'fresh' }
  } catch {
    failureBackoffUntil = Date.now() + FAILURE_BACKOFF_TTL_MS
    if (cachedAppcast) {
      return { ok: true, xml: cachedAppcast.xml, status: 200, source: 'stale' }
    }
    return { ok: false, status: 503, source: 'unavailable' }
  }
}
