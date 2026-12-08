import { writeFileSync } from 'node:fs'
import fc from 'fast-check'
import { afterEach, describe, expect, it, vi } from 'vitest'
import { isPublicEntry, parseChangelog } from '../src/data/changelog'
import { FALLBACK_RELEASE } from '../src/data/site'
import { Route as AppcastRoute } from '../src/routes/appcast[.]xml'
import {
  type AppcastTraceEvent,
  _resetAppcastCacheForTests,
  _setAppcastTraceSinkForTests,
  fetchSparkleAppcast,
  isAllowedAppcastUrl,
  isAllowedReleaseNotesUrl,
  validateAppcastXmlPayload,
} from '../src/server/appcast'
import {
  _resetReleaseCacheForTests,
  fetchLatestRelease,
  formatMegabytes,
  mapGitHubRelease,
  sanitizeGitHubUrl,
} from '../src/server/releases'
import { isAllowedGitHubDownloadUrl } from '../src/server/urlPolicy'
import { forall, shrinkString } from './helpers/pbt'

const VALID_SIG = btoa('C'.repeat(64))
const VALID_ENCLOSURE_URL =
  'https://github.com/PlaybookMediaLLC/dante-creator-studio/releases/download/v1.20.0/Dante-for-Creators-macOS-universal.app.zip'

const VALID_APPCAST_XML = `<?xml version="1.0" encoding="UTF-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Dante for Creators Updates</title>
    <link>https://creators.usedante.app/changelog</link>
    <item>
      <title>Version 1.20.0</title>
      <sparkle:version>200</sparkle:version>
      <sparkle:shortVersionString>1.20.0</sparkle:shortVersionString>
      <sparkle:releaseNotesLink>https://creators.usedante.app/changelog#v1-20-0</sparkle:releaseNotesLink>
      <enclosure url="${VALID_ENCLOSURE_URL}" length="18500000" type="application/octet-stream" sparkle:edSignature="${VALID_SIG}" />
    </item>
  </channel>
</rss>
`

afterEach(() => {
  vi.useRealTimers()
  vi.restoreAllMocks()
  _setAppcastTraceSinkForTests(null)
  _resetAppcastCacheForTests()
  _resetReleaseCacheForTests()
})

describe('GP-09 Canonical URL Policy & Adversarial Security (INV-01, INC-002)', () => {
  it('enforces identical strict URL allowlist across appcast and releases', () => {
    const hostileUrls = [
      '',
      '   ',
      'http://github.com/PlaybookMediaLLC/dante-creator-studio/releases/download/v1.0.0/a.dmg',
      'javascript:alert(1)',
      'data:text/html,<script>alert(1)</script>',
      'file:///etc/passwd',
      'https://github.com/AttackerOrg/malware/releases/download/v1.0.0/evil.dmg',
      'https://github.com/PlaybookMediaLLC/dante-creator-studio-evil/releases/download/v1/a.dmg',
      'https://user:pass@github.com/PlaybookMediaLLC/dante-creator-studio/releases/download/v1/a.dmg',
      'https://github.com:8443/PlaybookMediaLLC/dante-creator-studio/releases/download/v1/a.dmg',
      'https://github.com/PlaybookMediaLLC/dante-creator-studio/../../AttackerOrg/evil/a.dmg',
      'https://github.com/PlaybookMediaLLC/dante-creator-studio/%2e%2e/%2e%2e/AttackerOrg/evil.dmg',
      'https://github.com/PlaybookMediaLLC/dante-creator-studio/releases%2f..%2fevil.dmg',
      'https://github.com/PlaybookMediaLLC/dante-creator-studio/releases\\..\\evil.dmg',
      'https://127.0.0.1/PlaybookMediaLLC/dante-creator-studio/a.dmg',
      'https://169.254.169.254/latest/meta-data/',
      'https://[::1]/appcast.xml',
      'https://github.com/PlaybookMediaLLC/dante-creator-studio/releases/%2\tf../evil.dmg',
      'https://github.com/PlaybookMediaLLC/dante-creator-studio/releases/.\t./evil.dmg',
      'https://github.com/PlaybookMediaLLC/dante-creator-studio/releases/v1\r\n/evil.dmg',
      'https://github.com/PlaybookMediaLLC/dante-creator-studio/releases/%252e%252e/evil.dmg',
    ]

    for (const url of hostileUrls) {
      expect(isAllowedGitHubDownloadUrl(url), `urlPolicy should reject ${url}`).toBe(false)
      expect(isAllowedAppcastUrl(url), `appcast should reject ${url}`).toBe(false)
      expect(sanitizeGitHubUrl(url, FALLBACK_RELEASE.dmgUrl), `releases should reject ${url}`).toBe(
        FALLBACK_RELEASE.dmgUrl,
      )
    }

    // Prevent worker self-recursion onto /appcast.xml (including slash, case & percent-encoded variants)
    expect(isAllowedAppcastUrl('https://creators.usedante.app/appcast.xml')).toBe(false)
    expect(isAllowedAppcastUrl('https://creators.usedante.app//appcast.xml')).toBe(false)
    expect(isAllowedAppcastUrl('https://creators.usedante.app/appcast.xml/')).toBe(false)
    expect(isAllowedAppcastUrl('https://creators.usedante.app/APPCAST.XML')).toBe(false)
    expect(isAllowedAppcastUrl('https://creators.usedante.app/%61ppcast.xml')).toBe(false)
    expect(isAllowedAppcastUrl('https://creators.usedante.app/releases/app.zip')).toBe(true)

    // Legitimate repo and legacy rename URLs still pass identically
    const validUrls = [
      'https://github.com/PlaybookMediaLLC/dante-creator-studio/releases/download/v1.20.0/Dante.dmg',
      'https://github.com/PlaybookMediaLLC/textream/releases/download/v1.8.0/Dante.dmg',
      'https://objects.githubusercontent.com/github-production-release-asset/1234/asset?sig=a%2Fb',
      'https://release-assets.githubusercontent.com/github-production-release-asset/5678/asset?sig=x%2Ey',
    ]
    for (const url of validUrls) {
      expect(isAllowedGitHubDownloadUrl(url)).toBe(true)
      expect(isAllowedAppcastUrl(url)).toBe(true)
      expect(sanitizeGitHubUrl(url, FALLBACK_RELEASE.dmgUrl)).toBe(url)
    }
  })

  it('property: rejects any generated non-allowlisted host, non-https scheme, or traversal segment', () => {
    const schemes = ['http', 'ftp', 'javascript', 'data', 'ws', 'file']
    const badHosts = ['evil.example', 'github.com.evil.com', '127.0.0.1', 'localhost', '169.254.169.254']
    const traversals = ['..', '.', '%2e%2e', '%2f', '%5c', '\\']

    forall(
      (rng) => {
        const mode = rng.int(0, 3)
        const slug = rng.string('abcdefghijklmnopqrstuvwxyz0123456789-_', 1, 16)
        if (mode === 0) {
          return `${rng.pick(schemes)}://github.com/PlaybookMediaLLC/dante-creator-studio/${slug}`
        }
        if (mode === 1) {
          return `https://${rng.pick(badHosts)}/PlaybookMediaLLC/dante-creator-studio/${slug}`
        }
        if (mode === 2) {
          return `https://github.com/PlaybookMediaLLC/dante-creator-studio/${rng.pick(traversals)}/${slug}`
        }
        const otherOrg = `org-${slug}`
        return `https://github.com/${otherOrg}/dante-creator-studio/releases/${slug}`
      },
      (url) => {
        expect(isAllowedGitHubDownloadUrl(url)).toBe(false)
        expect(isAllowedAppcastUrl(url)).toBe(false)
        expect(isAllowedReleaseNotesUrl(url)).toBe(false)
        expect(sanitizeGitHubUrl(url, FALLBACK_RELEASE.dmgUrl)).toBe(FALLBACK_RELEASE.dmgUrl)
      },
      { examples: 200, seed: 1337, shrink: shrinkString },
    )
  })
})

describe('GP-09 Appcast XML Security & Anti-Smuggling (INV-02, INC-003)', () => {
  it('rejects XML attribute-boundary shadowing, namespace-prefix bypass, CDATA, and description XSS', () => {
    // 1. Attribute-name boundary bypass (`data-url=` preceding real malicious `url=`)
    const shadowedUrl = VALID_APPCAST_XML.replace(
      `url="${VALID_ENCLOSURE_URL}"`,
      `data-url="${VALID_ENCLOSURE_URL}" url="https://evil.example.com/trojan.zip"`,
    )
    expect(validateAppcastXmlPayload(shadowedUrl)).toBe(false)

    // 2. Duplicate url attributes on enclosure
    const duplicateUrl = VALID_APPCAST_XML.replace(
      `url="${VALID_ENCLOSURE_URL}"`,
      `url="${VALID_ENCLOSURE_URL}" url="https://evil.example.com/trojan.zip"`,
    )
    expect(validateAppcastXmlPayload(duplicateUrl)).toBe(false)

    // 3. Alternate namespace prefix on releaseNotesLink (`<s:releaseNotesLink>`)
    const altNs = VALID_APPCAST_XML.replace(
      '<sparkle:releaseNotesLink>https://creators.usedante.app/changelog#v1-20-0</sparkle:releaseNotesLink>',
      '<s:releaseNotesLink>javascript:alert(1)</s:releaseNotesLink>',
    )
    expect(validateAppcastXmlPayload(altNs)).toBe(false)

    // 4. Default-namespace `<releaseNotesLink>` with untrusted URL
    const defaultNs = VALID_APPCAST_XML.replace(
      '<sparkle:releaseNotesLink>https://creators.usedante.app/changelog#v1-20-0</sparkle:releaseNotesLink>',
      '<releaseNotesLink>https://phishing.example.com/notes</releaseNotesLink>',
    )
    expect(validateAppcastXmlPayload(defaultNs)).toBe(false)

    // 5. CDATA smuggling (including benign CDATA inside non-description tags), PI comment smuggling & <content:encoded>
    const cdataPayload = VALID_APPCAST_XML.replace(
      '<title>Version 1.20.0</title>',
      '<title>Version 1.20.0</title><description><![CDATA[<script>alert(1)</script>]]></description>',
    )
    expect(validateAppcastXmlPayload(cdataPayload)).toBe(false)

    const benignCdataTitle = VALID_APPCAST_XML.replace(
      '<title>Version 1.20.0</title>',
      '<title><![CDATA[Version 1.20.0]]></title>',
    )
    expect(validateAppcastXmlPayload(benignCdataTitle)).toBe(false)

    const piCommentSmuggle = VALID_APPCAST_XML.replace(
      '</item>',
      '</item><?x <!-- ?><item><enclosure url="https://evil.example.com/trojan.zip" sparkle:edSignature="bad"/></item><?y --> ?>',
    )
    expect(validateAppcastXmlPayload(piCommentSmuggle)).toBe(false)

    const xhtmlNamespaceSmuggle = VALID_APPCAST_XML.replace(
      '<title>Version 1.20.0</title>',
      '<title>Version 1.20.0</title><xhtml:script xmlns:xhtml="http://www.w3.org/1999/xhtml">alert(1)</xhtml:script>',
    )
    expect(validateAppcastXmlPayload(xhtmlNamespaceSmuggle)).toBe(false)

    const contentEncoded = VALID_APPCAST_XML.replace(
      '<title>Version 1.20.0</title>',
      '<title>Version 1.20.0</title><content:encoded>&lt;script&gt;alert(1)&lt;/script&gt;</content:encoded>',
    )
    expect(validateAppcastXmlPayload(contentEncoded)).toBe(false)

    // 6. Active script / event handler inside <description> (named, decimal, hex, leading-zero, double-encoded entities)
    const xssDesc = VALID_APPCAST_XML.replace(
      '<title>Version 1.20.0</title>',
      '<title>Version 1.20.0</title><description>&lt;script&gt;alert(1)&lt;/script&gt;</description>',
    )
    expect(validateAppcastXmlPayload(xssDesc)).toBe(false)

    const numericEntityXss = VALID_APPCAST_XML.replace(
      '<title>Version 1.20.0</title>',
      '<title>Version 1.20.0</title><description>&#60;script&#62;alert(1)&#60;/script&#62;</description >',
    )
    expect(validateAppcastXmlPayload(numericEntityXss)).toBe(false)

    const leadingZeroNumericXss = VALID_APPCAST_XML.replace(
      '<title>Version 1.20.0</title>',
      '<title>Version 1.20.0</title><description>&#00000060;script&#00000062;alert(1)&#00000060;/script&#00000062;</description>',
    )
    expect(validateAppcastXmlPayload(leadingZeroNumericXss)).toBe(false)

    const leadingZeroHexXss = VALID_APPCAST_XML.replace(
      '<title>Version 1.20.0</title>',
      '<title>Version 1.20.0</title><description>&#X0003C;script&#X0003E;alert(1)&#X0003C;/script&#X0003E;</description>',
    )
    expect(validateAppcastXmlPayload(leadingZeroHexXss)).toBe(false)

    const doubleEncodedJsUri = VALID_APPCAST_XML.replace(
      '<title>Version 1.20.0</title>',
      '<title>Version 1.20.0</title><description>&lt;a href="&amp;#106;avascript&amp;colon;alert(1)"&gt;click&lt;/a&gt;</description>',
    )
    expect(validateAppcastXmlPayload(doubleEncodedJsUri)).toBe(false)

    const hexEntityIframe = VALID_APPCAST_XML.replace(
      '<title>Version 1.20.0</title>',
      '<title>Version 1.20.0</title><description>&#x3c;iframe src="https://evil.example"&gt;</description>',
    )
    expect(validateAppcastXmlPayload(hexEntityIframe)).toBe(false)

    const onErrorDesc = VALID_APPCAST_XML.replace(
      '<title>Version 1.20.0</title>',
      '<title>Version 1.20.0</title><description>&lt;img src=x onerror=alert(1)&gt;</description>',
    )
    expect(validateAppcastXmlPayload(onErrorDesc)).toBe(false)

    // Slash-delimited attribute without whitespace & tab-smuggled javascript: scheme
    const slashOnErrorDesc = VALID_APPCAST_XML.replace(
      '<title>Version 1.20.0</title>',
      '<title>Version 1.20.0</title><description>&lt;img/src=x/onerror=alert(1)&gt;</description>',
    )
    expect(validateAppcastXmlPayload(slashOnErrorDesc)).toBe(false)

    const tabJsSchemeDesc = VALID_APPCAST_XML.replace(
      '<title>Version 1.20.0</title>',
      '<title>Version 1.20.0</title><description>&lt;a href="java&#x09;script:alert(1)"&gt;click&lt;/a&gt;</description>',
    )
    expect(validateAppcastXmlPayload(tabJsSchemeDesc)).toBe(false)

    // Unclosed <description> must fail closed
    const unclosedDesc = VALID_APPCAST_XML.replace(
      '<title>Version 1.20.0</title>',
      '<title>Version 1.20.0</title><description>safe text',
    )
    expect(validateAppcastXmlPayload(unclosedDesc)).toBe(false)

    // 7. Multi-byte UTF-8 overflow (char length < 256 KiB but byteLength > 256 KiB)
    const emojiPad = '😀'.repeat(70_000) // 140k UTF-16 code units, 280k UTF-8 bytes
    const utf8Overflow = VALID_APPCAST_XML.replace(
      '<title>Version 1.20.0</title>',
      `<title>${emojiPad}</title>`,
    )
    expect(utf8Overflow.length).toBeLessThan(256 * 1024)
    expect(validateAppcastXmlPayload(utf8Overflow)).toBe(false)
  })
})

describe('GP-09 Concurrency, Coalescing & Formal State-Machine Conformance (INV-03, INC-001, AppcastProxyCache.tla)', () => {
  it('coalesces 100 concurrent cold appcast requests into 1 upstream fetch', async () => {
    const fetchMock = vi.fn(async () => {
      await new Promise((resolve) => setTimeout(resolve, 20))
      return new Response(VALID_APPCAST_XML, { status: 200 })
    })

    const results = await Promise.all(
      Array.from({ length: 100 }, () => fetchSparkleAppcast(fetchMock as unknown as typeof fetch)),
    )

    expect(fetchMock).toHaveBeenCalledTimes(1)
    expect(results.every((r) => r.ok && r.status === 200 && r.xml === VALID_APPCAST_XML)).toBe(true)
  })

  it('rejects untrusted post-redirect response.url even on HTTP 200', async () => {
    const spoofedFetch = vi.fn(async () => {
      const resp = new Response(VALID_APPCAST_XML, { status: 200 })
      Object.defineProperty(resp, 'url', { value: 'https://evil.example.com/appcast.xml' })
      return resp
    })
    const res = await fetchSparkleAppcast(spoofedFetch as unknown as typeof fetch)
    expect(res.ok).toBe(false)
    expect(res.status).toBe(502)
  })

  it('rejects streaming responses exceeding 256 KiB without Content-Length and exceeds max redirect hops', async () => {
    const stream = new ReadableStream<Uint8Array>({
      start(controller) {
        for (let i = 0; i < 6; i += 1) {
          controller.enqueue(new Uint8Array(64 * 1024).fill(65))
        }
        controller.close()
      },
    })
    const streamFetch = vi.fn(async () => new Response(stream, { status: 200 }))
    const oversized = await fetchSparkleAppcast(streamFetch as unknown as typeof fetch)
    expect(oversized.ok).toBe(false)
    expect(oversized.status).toBe(502)

    _resetAppcastCacheForTests()
    const loopFetch = vi.fn(async () =>
      new Response(null, {
        status: 302,
        headers: {
          location: 'https://github.com/PlaybookMediaLLC/dante-creator-studio/releases/latest/download/appcast.xml',
        },
      }),
    )
    const looped = await fetchSparkleAppcast(loopFetch as unknown as typeof fetch)
    expect(looped.ok).toBe(false)
    expect(looped.status).toBe(502)
    expect(loopFetch).toHaveBeenCalledTimes(6) // initial + 5 hops max
  })

  it('conforms to AppcastProxyCache.tla state-machine invariants across randomized event traces', async () => {
    vi.useFakeTimers()
    vi.setSystemTime(new Date('2026-12-07T18:00:00Z'))

    type UpstreamMode = 'valid' | 'invalid_xml' | 'http_500' | 'evil_redirect'
    let upstreamBehavior: UpstreamMode = 'valid'
    let concurrentActive = 0
    let maxConcurrentObserved = 0
    let validatedCacheExists = false

    const trackedFetch = vi.fn(async () => {
      concurrentActive += 1
      maxConcurrentObserved = Math.max(maxConcurrentObserved, concurrentActive)
      await Promise.resolve()
      try {
        if (upstreamBehavior === 'valid') {
          return new Response(VALID_APPCAST_XML, { status: 200 })
        }
        if (upstreamBehavior === 'invalid_xml') {
          return new Response('<?xml version="1.0"?><!DOCTYPE x><rss></rss>', { status: 200 })
        }
        if (upstreamBehavior === 'evil_redirect') {
          return new Response(null, { status: 302, headers: { location: 'https://evil.example/a.xml' } })
        }
        return new Response('boom', { status: 500 })
      } finally {
        concurrentActive -= 1
      }
    })

    const steps: Array<{ action: 'burst' | 'advance_ttl' | 'advance_backoff'; mode?: UpstreamMode }> = [
      { action: 'burst', mode: 'invalid_xml' },
      { action: 'advance_backoff' },
      { action: 'burst', mode: 'evil_redirect' },
      { action: 'advance_backoff' },
      { action: 'burst', mode: 'valid' },
      { action: 'burst', mode: 'http_500' }, // served from fresh cache
      { action: 'advance_ttl' },
      { action: 'burst', mode: 'http_500' }, // falls back to validated stale cache
      { action: 'advance_backoff' },
      { action: 'burst', mode: 'invalid_xml' }, // rejects invalid, still serves validated stale
      { action: 'advance_backoff' },
      { action: 'burst', mode: 'valid' }, // recovers to fresh
    ]

    for (const step of steps) {
      if (step.action === 'advance_ttl') {
        vi.advanceTimersByTime(6 * 60 * 1000)
        continue
      }
      if (step.action === 'advance_backoff') {
        vi.advanceTimersByTime(65 * 1000)
        continue
      }
      upstreamBehavior = step.mode!
      const batch = await Promise.all([
        fetchSparkleAppcast(trackedFetch as unknown as typeof fetch),
        fetchSparkleAppcast(trackedFetch as unknown as typeof fetch),
        fetchSparkleAppcast(trackedFetch as unknown as typeof fetch),
      ])
      if (upstreamBehavior === 'valid') {
        validatedCacheExists = true
      }
      for (const res of batch) {
        // Invariant: NoUntrustedPayloadServed
        if (res.ok) {
          expect(res.xml).toBe(VALID_APPCAST_XML)
          expect(validateAppcastXmlPayload(res.xml!)).toBe(true)
        } else {
          expect(validatedCacheExists).toBe(false)
        }
      }
    }

    // Invariant: BoundedConcurrentUpstreamFetches (inflightCount <= 1)
    expect(maxConcurrentObserved).toBe(1)
  })

  it('serves /appcast.xml route GET & HEAD with strict headers and shorter stale Cache-Control', async () => {
    vi.useFakeTimers()
    vi.setSystemTime(new Date('2026-12-07T18:00:00Z'))

    vi.stubGlobal('fetch', vi.fn(async () => new Response(VALID_APPCAST_XML, { status: 200 })))
    const handlers = (
      AppcastRoute.options as unknown as {
        server: { handlers: { GET: () => Promise<Response>; HEAD: () => Promise<Response> } }
      }
    ).server.handlers

    const getRes = await handlers.GET()
    expect(getRes.status).toBe(200)
    expect(getRes.headers.get('Content-Type')).toContain('application/rss+xml')
    expect(getRes.headers.get('X-Content-Type-Options')).toBe('nosniff')
    expect(getRes.headers.get('Content-Security-Policy')).toBe("default-src 'none'; sandbox")
    expect(getRes.headers.get('Strict-Transport-Security')).toContain('max-age=63072000')
    expect(getRes.headers.get('Cache-Control')).toContain('max-age=300')
    expect(await getRes.text()).toBe(VALID_APPCAST_XML)

    const headRes = await handlers.HEAD()
    expect(headRes.status).toBe(200)
    expect(await headRes.text()).toBe('')

    // Expire cache and simulate upstream failure -> stale cache gets shorter 60s TTL
    vi.advanceTimersByTime(6 * 60 * 1000)
    vi.stubGlobal('fetch', vi.fn(async () => new Response('err', { status: 500 })))
    const staleRes = await handlers.GET()
    expect(staleRes.status).toBe(200)
    expect(staleRes.headers.get('Cache-Control')).toContain('max-age=60')
  })

  it('handles release boundary conditions, manual redirects, malformed JSON shapes, and 100-way coalescing', async () => {
    expect(formatMegabytes(Number.NaN)).toBe(FALLBACK_RELEASE.sizeLabel)
    expect(formatMegabytes(-5)).toBe(FALLBACK_RELEASE.sizeLabel)
    expect(formatMegabytes(Number.POSITIVE_INFINITY)).toBe(FALLBACK_RELEASE.sizeLabel)
    expect(mapGitHubRelease({}).version).toBe(FALLBACK_RELEASE.version)

    const hugeFetch = vi.fn(
      async () =>
        new Response('x'.repeat(600 * 1024), {
          status: 200,
          headers: { 'content-length': String(600 * 1024) },
        }),
    )
    const fallback = await fetchLatestRelease(hugeFetch as unknown as typeof fetch)
    expect(fallback).toEqual(FALLBACK_RELEASE)

    // 3xx redirect must NOT be followed and must fall back cleanly
    _resetReleaseCacheForTests()
    const redirectFetch = vi.fn(async (_input: RequestInfo | URL, init?: RequestInit) => {
      expect(init?.redirect).toBe('manual')
      return new Response(null, { status: 302, headers: { location: 'https://evil.example/api' } })
    })
    expect(await fetchLatestRelease(redirectFetch as unknown as typeof fetch)).toEqual(FALLBACK_RELEASE)

    // Malformed array / non-array assets JSON must return fallback + enter 60s backoff
    _resetReleaseCacheForTests()
    const malformedFetch = vi.fn(async () => new Response(JSON.stringify({ tag_name: 'v1.99.0', assets: 'not-an-array' }), { status: 200 }))
    expect(await fetchLatestRelease(malformedFetch as unknown as typeof fetch)).toEqual(FALLBACK_RELEASE)
    // Immediate retry within 60s backoff must NOT hammer upstream
    expect(await fetchLatestRelease(malformedFetch as unknown as typeof fetch)).toEqual(FALLBACK_RELEASE)
    expect(malformedFetch).toHaveBeenCalledTimes(1)

    // 100 concurrent cold release requests coalesce into 1 upstream fetch
    _resetReleaseCacheForTests()
    const coalescedFetch = vi.fn(async () => {
      await new Promise((resolve) => setTimeout(resolve, 15))
      return new Response(
        JSON.stringify({
          tag_name: 'v1.25.0',
          published_at: '2026-12-07T00:00:00Z',
          html_url: 'https://github.com/PlaybookMediaLLC/dante-creator-studio/releases/tag/v1.25.0',
          assets: [
            {
              name: 'Dante-for-Creators-macOS-universal.dmg',
              browser_download_url:
                'https://github.com/PlaybookMediaLLC/dante-creator-studio/releases/download/v1.25.0/Dante-for-Creators-macOS-universal.dmg',
              size: 16 * 1024 * 1024,
            },
          ],
        }),
        { status: 200 },
      )
    })
    const batch = await Promise.all(
      Array.from({ length: 100 }, () => fetchLatestRelease(coalescedFetch as unknown as typeof fetch)),
    )
    expect(coalescedFetch).toHaveBeenCalledTimes(1)
    expect(batch.every((r) => r.version === '1.25.0')).toBe(true)
  })
})

describe('GP-10 Changelog Multi-Scope Filtering & Boundary Cases (INV-04, INC-004)', () => {
  it('filters multi-scope internal commits (**web,tooling:**, **tooling:**) while keeping user-facing scopes', () => {
    expect(isPublicEntry('**tooling:** match /docs selector')).toBe(false)
    expect(isPublicEntry('**web,tooling:** address PR2 independent review findings')).toBe(false)
    expect(isPublicEntry('**ci,docs,guardrails:** tighten workflows')).toBe(false)
    expect(isPublicEntry('**web,app:** polish download modal and fix in-app links')).toBe(true)
    expect(isPublicEntry('**macos:** improve notch alignment')).toBe(true)
    expect(isPublicEntry('**retake:** recover cleanly after pause')).toBe(true)

    const sampleMd =
      '# [1.20.0](https://example.com) (2026-12-07)\n\n### Bug Fixes\n\n' +
      '* **web,tooling:** internal PR fix\n' +
      '* **tooling:** internal script tweak\n' +
      '* **macos:** real creator fix\n'
    const parsed = parseChangelog(sampleMd)
    expect(parsed).toHaveLength(1)
    expect(parsed[0]!.sections).toEqual([{ heading: 'Bug Fixes', entries: ['macos: real creator fix'] }])
  })
})

describe('GP-09 fast-check Property-Based Security & Live TLA+ Trace Conformance', () => {
  it('fast-check: rejects arbitrary non-https schemes, hostile hosts, credentials, ports, and traversals', () => {
    fc.assert(
      fc.property(
        fc.constantFrom('http', 'ftp', 'javascript', 'data', 'ws', 'file'),
        fc.constantFrom('evil.example', 'github.com.evil.com', '127.0.0.1', 'localhost', '169.254.169.254'),
        fc.stringMatching(/^[a-z0-9_-]{1,16}$/),
        fc.integer({ min: 1, max: 65535 }).filter((p) => p !== 443),
        (scheme, badHost, slug, badPort) => {
          const candidates = [
            `${scheme}://github.com/PlaybookMediaLLC/dante-creator-studio/${slug}`,
            `https://${badHost}/PlaybookMediaLLC/dante-creator-studio/${slug}`,
            `https://github.com:${badPort}/PlaybookMediaLLC/dante-creator-studio/${slug}`,
            `https://user:${slug}@github.com/PlaybookMediaLLC/dante-creator-studio/${slug}`,
            `https://github.com/PlaybookMediaLLC/dante-creator-studio/../${slug}`,
          ]
          for (const url of candidates) {
            expect(isAllowedGitHubDownloadUrl(url)).toBe(false)
            expect(isAllowedAppcastUrl(url)).toBe(false)
            expect(isAllowedReleaseNotesUrl(url)).toBe(false)
          }
        },
      ),
      { numRuns: 100, seed: 20261208 },
    )
  })

  it('fast-check: fast-xml-parser rejects malformed, unclosed, or boolean-attribute XML payloads', () => {
    fc.assert(
      fc.property(fc.stringMatching(/^[a-z]{2,10}$/), (tag) => {
        const unclosed = VALID_APPCAST_XML.replace(
          '<title>Version 1.20.0</title>',
          `<title>Version 1.20.0</title><${tag}>broken`,
        )
        const mismatched = VALID_APPCAST_XML.replace(
          '<title>Version 1.20.0</title>',
          `<title>Version 1.20.0</title><${tag}>broken</other_${tag}>`,
        )
        const booleanAttr = VALID_APPCAST_XML.replace(
          '<item>',
          `<item ${tag}>`,
        )
        expect(validateAppcastXmlPayload(unclosed)).toBe(false)
        expect(validateAppcastXmlPayload(mismatched)).toBe(false)
        expect(validateAppcastXmlPayload(booleanAttr)).toBe(false)
      }),
      { numRuns: 50, seed: 20261208 },
    )
  })

  it('captures real appcast.ts runtime trace across randomized steps for AppcastProxyCache_Trace.tla', async () => {
    vi.useFakeTimers()
    vi.setSystemTime(new Date('2026-12-08T12:00:00Z'))
    const captured: AppcastTraceEvent[] = []
    _setAppcastTraceSinkForTests((ev) => {
      captured.push(ev)
    })

    let mode: 'valid' | 'fail' = 'fail'
    const fetchMock = vi.fn(async () => {
      await Promise.resolve()
      if (mode === 'valid') {
        return new Response(VALID_APPCAST_XML, { status: 200 })
      }
      return new Response('err', { status: 500 })
    })

    // Sequence exercises StartUpstreamFetch, CoalesceInflight, CompleteFetchInvalidOrFailed,
    // ServeBackoffUnavailable, CompleteFetchValid, ServeFreshCache, and ServeBackoffStale.
    const tracePlan: Array<'burst_fail' | 'burst_valid' | 'wait_backoff' | 'wait_ttl'> = [
      'burst_fail',
      'burst_fail',
      'wait_backoff',
      'burst_valid',
      'burst_fail',
      'wait_ttl',
      'burst_fail',
      'burst_fail',
      'wait_backoff',
      'burst_valid',
    ]

    for (const op of tracePlan) {
      if (op === 'wait_backoff') {
        vi.advanceTimersByTime(65 * 1000)
        continue
      }
      if (op === 'wait_ttl') {
        vi.advanceTimersByTime(6 * 60 * 1000)
        continue
      }
      mode = op === 'burst_valid' ? 'valid' : 'fail'
      await Promise.all([
        fetchSparkleAppcast(fetchMock as unknown as typeof fetch),
        fetchSparkleAppcast(fetchMock as unknown as typeof fetch),
      ])
    }

    expect(captured.length).toBeGreaterThanOrEqual(10)
    expect(captured.every((ev) => ev.inflightCount <= 1)).toBe(true)
    expect(captured.every((ev) => ev.cacheState === 'empty' || ev.cacheValidated)).toBe(true)

    const outPath = process.env.DANTE_APPCAST_TRACE_OUT
    if (outPath) {
      writeFileSync(outPath, JSON.stringify(captured, null, 2), 'utf-8')
    }
  })
})

