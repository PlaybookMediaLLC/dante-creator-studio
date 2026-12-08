import { XMLValidator } from 'fast-xml-parser'
import { SITE } from '../data/site'
import {
  isAllowedAppcastUrl,
  isAllowedReleaseNotesUrl,
  readBoundedText,
  utf8ByteLength,
} from './urlPolicy'

export { isAllowedAppcastUrl, isAllowedReleaseNotesUrl }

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

export interface AppcastTraceEvent {
  action: 'ServeFreshCache' | 'ServeBackoffStale' | 'ServeBackoffUnavailable' | 'CoalesceInflight' | 'StartUpstreamFetch' | 'CompleteFetchValid' | 'CompleteFetchInvalidOrFailed'
  cacheState: 'empty' | 'fresh' | 'stale'
  cacheValidated: boolean
  backoffActive: boolean
  inflightCount: number
  source?: AppcastFetchResult['source']
}

let cachedAppcast: { xml: string; expiresAt: number } | null = null
let failureBackoffUntil = 0
let inflightFetch: Promise<AppcastFetchResult> | null = null
let activeInflightCount = 0
let traceSink: ((event: AppcastTraceEvent) => void) | null = null

export function _resetAppcastCacheForTests() {
  cachedAppcast = null
  failureBackoffUntil = 0
  inflightFetch = null
  activeInflightCount = 0
}

export function _setAppcastTraceSinkForTests(sink: ((event: AppcastTraceEvent) => void) | null) {
  traceSink = sink
}

function emitTrace(action: AppcastTraceEvent['action'], source?: AppcastFetchResult['source']) {
  if (!traceSink) return
  const now = Date.now()
  const cacheState: AppcastTraceEvent['cacheState'] =
    cachedAppcast === null ? 'empty' : cachedAppcast.expiresAt > now ? 'fresh' : 'stale'
  try {
    traceSink({
      action,
      cacheState,
      cacheValidated: cachedAppcast !== null,
      backoffActive: failureBackoffUntil > now,
      inflightCount: activeInflightCount,
      source,
    })
  } catch {
    // Test trace hooks must never destabilize production appcast handling.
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

function decodeNumericEntities(input: string): string {
  return input
    .replace(/&#x0*([0-9a-fA-F]{1,6});/gi, (_m, hex: string) => {
      const cp = Number.parseInt(hex, 16)
      return Number.isFinite(cp) && cp > 0 && cp <= 0x10ffff ? String.fromCodePoint(cp) : ''
    })
    .replace(/&#0*(\d{1,7});/g, (_m, dec: string) => {
      const cp = Number.parseInt(dec, 10)
      return Number.isFinite(cp) && cp > 0 && cp <= 0x10ffff ? String.fromCodePoint(cp) : ''
    })
}

function hasUnsafeDescriptionHtml(rawBody: string): boolean {
  // Iteratively decode nested/double-encoded XML & HTML entities up to 3 passes until fixpoint.
  let current = rawBody
  for (let pass = 0; pass < 3; pass += 1) {
    const next = decodeNumericEntities(current)
      .replace(/&amp;/gi, '&')
      .replace(/&lt;/gi, '<')
      .replace(/&gt;/gi, '>')
      .replace(/&quot;/gi, '"')
      .replace(/&#39;|&apos;/gi, "'")
      .replace(/&colon;/gi, ':')
      .replace(/&tab;/gi, '\t')
      .replace(/&newline;/gi, '\n')
    if (next === current) {
      break
    }
    current = next
  }
  const decoded = current.toLowerCase()
  // Strip ASCII control characters (\t, \r, \n, NUL) that HTML/WebKit URL parsers ignore inside schemes.
  const controlStripped = decoded.replace(/[\u0000-\u001f\u007f]+/g, '')

  if (
    /<\/?(?:script|iframe|object|embed|svg|meta|base|link|form|style)\b/.test(controlStripped) ||
    /\b(?:javascript|vbscript)\s*:/.test(controlStripped) ||
    /data\s*:\s*text\/html/.test(controlStripped)
  ) {
    return true
  }
  // Check event-handler attributes (`on*=`) inside HTML tag boundaries (allowing whitespace, `/`, or quotes as delimiters).
  for (const tag of controlStripped.matchAll(/<[a-z][^>]*>/g)) {
    if (/(?:[\s/"'`])on[a-z]+\s*=/.test(tag[0])) {
      return true
    }
  }
  return false
}

/**
 * Validates that an upstream Sparkle appcast payload is well-formed enough to
 * serve safely, contains no DTD/entity/CDATA/PI-smuggling declarations, has valid
 * 64-byte Ed25519 signatures, uses allowlisted HTTPS hosts for all enclosures and
 * release notes, and contains zero active XSS/XHTML payloads.
 */
export function validateAppcastXmlPayload(xml: string): boolean {
  if (utf8ByteLength(xml) > MAX_APPCAST_BYTES) {
    return false
  }
  const trimmed = xml.trim()
  if (!trimmed.startsWith('<?xml') && !trimmed.startsWith('<rss')) {
    return false
  }

  // Reject XML entity expansion / DOCTYPE / CDATA smuggling before stripping comments
  if (/<!DOCTYPE\b|<!ENTITY\b|<!\[CDATA\[/i.test(trimmed)) {
    return false
  }

  // Reject XML processing instructions (`<? ... ?>`) after an optional single leading `<?xml ...?>`
  // declaration so PI-wrapped comment markers (`<?x <!-- ?> ... <?y --> ?>`) cannot smuggle elements.
  let afterXmlDecl = trimmed
  if (trimmed.startsWith('<?xml')) {
    const declEnd = trimmed.indexOf('?>')
    if (declEnd === -1) {
      return false
    }
    const xmlDecl = trimmed.slice(0, declEnd + 2)
    if (xmlDecl.indexOf('<', 1) !== -1) {
      return false
    }
    afterXmlDecl = trimmed.slice(declEnd + 2)
  }
  if (afterXmlDecl.includes('<?')) {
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
  if (!/<\/rss\s*>\s*$/i.test(withoutComments)) {
    return false
  }

  // Reject XHTML namespaces or unescaped active HTML/SVG elements anywhere in the RSS XML tree
  // (RSS 2.0 legitimately uses `<link>` inside `<channel>` / `<item>`, whereas `<xhtml:link>` is blocked by the XHTML namespace check).
  if (
    /http:\/\/www\.w3\.org\/1999\/xhtml/i.test(withoutComments) ||
    /<\/?(?:[A-Za-z_][\w.-]*:)?(?:script|iframe|object|embed|svg|meta|base|form|style)\b/i.test(
      withoutComments,
    )
  ) {
    return false
  }

  const enclosureMatches = [...withoutComments.matchAll(/<enclosure\b([^>]*)\/?>/gi)]
  if (enclosureMatches.length === 0) {
    return false
  }

  for (const match of enclosureMatches) {
    const attrs = match[1] ?? ''
    // Require whitespace boundary before attribute name so `data-url="..."` or `x:url="..."`
    // cannot shadow the real `url="..."` attribute, and reject duplicate attributes.
    const urlMatches = [...attrs.matchAll(/(?:^|\s)url\s*=\s*(?:"([^"]*)"|'([^']*)')/gi)]
    const sigMatches = [
      ...attrs.matchAll(/(?:^|\s)(?:[A-Za-z_][\w.-]*:)?edSignature\s*=\s*(?:"([^"]*)"|'([^']*)')/gi),
    ]
    if (urlMatches.length !== 1 || sigMatches.length !== 1) {
      return false
    }
    const rawUrl = urlMatches[0]?.[1] ?? urlMatches[0]?.[2]
    const rawSig = sigMatches[0]?.[1] ?? sigMatches[0]?.[2]

    // Reject XML character/entity references inside URLs so `&#46;&#46;` cannot smuggle path traversal.
    if (!rawUrl || rawUrl.includes('&') || !isAllowedAppcastUrl(rawUrl) || !isValidBase64Ed25519Signature(rawSig)) {
      return false
    }
  }

  // Match any namespace prefix (or default namespace) for releaseNotesLink so alternate xmlns prefixes
  // like `<s:releaseNotesLink>` cannot bypass validation.
  const releaseNotesOpenCount = [
    ...withoutComments.matchAll(/<(?:[A-Za-z_][\w.-]*:)?releaseNotesLink\b/gi),
  ].length
  const releaseNotesMatches = [
    ...withoutComments.matchAll(
      /<(?:([A-Za-z_][\w.-]*):)?releaseNotesLink\b[^>]*>([^<]*)<\/(?:([A-Za-z_][\w.-]*):)?releaseNotesLink\s*>/gi,
    ),
  ]
  if (releaseNotesMatches.length !== releaseNotesOpenCount) {
    return false
  }
  for (const match of releaseNotesMatches) {
    if ((match[1] ?? '') !== (match[3] ?? '')) {
      return false
    }
    const link = (match[2] ?? '').trim()
    if (link.includes('&') || !isAllowedReleaseNotesUrl(link)) {
      return false
    }
  }

  // Reject `<content:encoded>` outright (unused by Sparkle feed generator, avoids WebView XSS surface).
  if (/<(?:[A-Za-z_][\w.-]*:)?encoded\b/i.test(withoutComments)) {
    return false
  }

  // Fail-closed `<description>` open/close parity (supporting valid XML `</description >` whitespace)
  // plus decoded entity & active HTML XSS scanning.
  const descriptionOpenCount = [...withoutComments.matchAll(/<description\b/gi)].length
  const descriptionMatches = [
    ...withoutComments.matchAll(/<description\b[^>]*>([\s\S]*?)<\/description\s*>/gi),
  ]
  if (descriptionMatches.length !== descriptionOpenCount) {
    return false
  }
  for (const match of descriptionMatches) {
    if (hasUnsafeDescriptionHtml(match[1] ?? '')) {
      return false
    }
  }

  // Enforce strict XML well-formedness on the RAW payload (preserving comment syntax checks)
  // after fast-fail guards reject tag floods.
  if (XMLValidator.validate(trimmed, { allowBooleanAttributes: false }) !== true) {
    return false
  }

  return true
}

async function fetchWithValidatedRedirects(
  startUrl: string,
  fetchImpl: typeof fetch,
): Promise<Response | null> {
  // Share one overall timeout budget across the entire redirect chain (prevents 6x timeout amplification).
  const totalDeadlineSignal = AbortSignal.timeout(FETCH_TIMEOUT_MS)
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
      signal: totalDeadlineSignal,
      cf: {
        cacheEverything: true,
        cacheTtlByStatus: { '200-299': 300, '400-599': 60 },
      },
    }

    const response = await fetchImpl(currentUrl, requestInit)

    if (response.status >= 300 && response.status < 400) {
      const location = response.headers.get('location')
      await response.body?.cancel().catch(() => {})
      if (!location) return null
      try {
        currentUrl = new URL(location, currentUrl).toString()
      } catch {
        return null
      }
      continue
    }

    if (response.url && !isAllowedAppcastUrl(response.url)) {
      await response.body?.cancel().catch(() => {})
      return null
    }
    return response
  }
  return null
}

function handleUpstreamFailure(unavailableStatus: number): AppcastFetchResult {
  failureBackoffUntil = Date.now() + FAILURE_BACKOFF_TTL_MS
  activeInflightCount = Math.max(0, activeInflightCount - 1)
  if (cachedAppcast) {
    emitTrace('CompleteFetchInvalidOrFailed', 'stale')
    return { ok: true, xml: cachedAppcast.xml, status: 200, source: 'stale' }
  }
  emitTrace('CompleteFetchInvalidOrFailed', 'unavailable')
  return { ok: false, status: unavailableStatus, source: 'unavailable' }
}

export async function fetchSparkleAppcast(
  fetchImpl: typeof fetch = fetch,
): Promise<AppcastFetchResult> {
  const now = Date.now()
  if (cachedAppcast && cachedAppcast.expiresAt > now) {
    emitTrace('ServeFreshCache', 'cache')
    return { ok: true, xml: cachedAppcast.xml, status: 200, source: 'cache' }
  }

  if (failureBackoffUntil > now) {
    if (cachedAppcast) {
      emitTrace('ServeBackoffStale', 'stale')
      return { ok: true, xml: cachedAppcast.xml, status: 200, source: 'stale' }
    }
    emitTrace('ServeBackoffUnavailable', 'unavailable')
    return { ok: false, status: 503, source: 'unavailable' }
  }

  // Coalesce concurrent upstream fetches (`ADR-009`, `AppcastProxyCache.tla`) to prevent cache stampedes.
  // Keep `if (inflightFetch) { return inflightFetch }` verbatim for MUT-06 target matching.
  if (inflightFetch) {
    emitTrace('CoalesceInflight')
  }
  if (inflightFetch) {
    return inflightFetch
  }

  inflightFetch = (async (): Promise<AppcastFetchResult> => {
    try {
      activeInflightCount += 1
      emitTrace('StartUpstreamFetch')
      const response = await fetchWithValidatedRedirects(UPSTREAM_APPCAST_URL, fetchImpl)
      if (!response) {
        return handleUpstreamFailure(502)
      }

      if (!response.ok) {
        await response.body?.cancel().catch(() => {})
        return handleUpstreamFailure(503)
      }

      const body = await readBoundedText(response, MAX_APPCAST_BYTES)
      if (!body || !validateAppcastXmlPayload(body)) {
        return handleUpstreamFailure(502)
      }

      cachedAppcast = {
        xml: body,
        expiresAt: Date.now() + SUCCESS_CACHE_TTL_MS,
      }
      failureBackoffUntil = 0
      activeInflightCount = Math.max(0, activeInflightCount - 1)
      emitTrace('CompleteFetchValid', 'fresh')
      return { ok: true, xml: body, status: 200, source: 'fresh' }
    } catch {
      return handleUpstreamFailure(503)
    } finally {
      inflightFetch = null
      activeInflightCount = 0
    }
  })()

  return inflightFetch
}
