import { afterEach, describe, expect, it, vi } from 'vitest'
import {
  _resetAppcastCacheForTests,
  fetchSparkleAppcast,
  isAllowedAppcastUrl,
  isValidBase64Ed25519Signature,
  UPSTREAM_APPCAST_URL,
  validateAppcastXmlPayload,
} from '../src/server/appcast'

const VALID_SIG = btoa('A'.repeat(64))
const ZERO_SIG = btoa('\0'.repeat(64))

const VALID_APPCAST_XML = `<?xml version="1.0" encoding="UTF-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Dante for Creators Updates</title>
    <item>
      <title>Version 1.9.0</title>
      <sparkle:version>105</sparkle:version>
      <sparkle:shortVersionString>1.9.0</sparkle:shortVersionString>
      <sparkle:releaseNotesLink>https://creators.usedante.app/changelog</sparkle:releaseNotesLink>
      <enclosure url="https://github.com/PlaybookMediaLLC/dante-creator-studio/releases/download/v1.9.0/Dante-for-Creators-macOS-universal.app.zip" length="16500000" type="application/octet-stream" sparkle:edSignature="${VALID_SIG}" />
    </item>
    <item>
      <title>Version 1.8.0</title>
      <sparkle:version>91</sparkle:version>
      <sparkle:shortVersionString>1.8.0</sparkle:shortVersionString>
      <sparkle:releaseNotesLink>https://github.com/PlaybookMediaLLC/textream/releases/tag/v1.8.0</sparkle:releaseNotesLink>
      <enclosure url="https://github.com/PlaybookMediaLLC/textream/releases/download/v1.8.0/Dante-for-Creators-macOS-universal.app.zip" length="15000000" type="application/octet-stream" sparkle:edSignature="${VALID_SIG}" />
    </item>
  </channel>
</rss>
`

afterEach(() => {
  vi.useRealTimers()
  _resetAppcastCacheForTests()
})

describe('Sparkle appcast proxy & validation', () => {
  it('accepts valid HTTPS GitHub release appcast XML with 64-byte EdDSA signature, anchored changelog, and structured description', () => {
    expect(isValidBase64Ed25519Signature(VALID_SIG)).toBe(true)
    expect(isValidBase64Ed25519Signature(ZERO_SIG)).toBe(false)
    expect(isValidBase64Ed25519Signature('not-64-bytes')).toBe(false)
    expect(validateAppcastXmlPayload(VALID_APPCAST_XML)).toBe(true)
    expect(validateAppcastXmlPayload(VALID_APPCAST_XML.replaceAll('/textream/', '/dante-creator-studio/'))).toBe(true)
    expect(validateAppcastXmlPayload(VALID_APPCAST_XML.replaceAll('/dante-creator-studio/', '/textream/'))).toBe(true)
    const anchoredWithDescription = VALID_APPCAST_XML.replace(
      '<sparkle:releaseNotesLink>https://creators.usedante.app/changelog</sparkle:releaseNotesLink>',
      '<sparkle:releaseNotesLink>https://creators.usedante.app/changelog#v1-14-0</sparkle:releaseNotesLink>\n      <description>&lt;h3&gt;Dante for Creators 1.14.0&lt;/h3&gt;&lt;h4&gt;Features&lt;/h4&gt;&lt;ul&gt;&lt;li&gt;Update card&lt;/li&gt;&lt;/ul&gt;</description>',
    )
    expect(validateAppcastXmlPayload(anchoredWithDescription)).toBe(true)
  })

  it.each([
    'http://github.com/PlaybookMediaLLC/dante-creator-studio/releases/download/v1/app.zip',
    'https://github.com.evil.example/PlaybookMediaLLC/dante-creator-studio/releases/download/v1/app.zip',
    'https://user:pass@github.com/PlaybookMediaLLC/dante-creator-studio/releases/download/v1/app.zip',
    'https://github.com:8443/PlaybookMediaLLC/dante-creator-studio/releases/download/v1/app.zip',
    'https://github.com/OtherOrg/dante-creator-studio/releases/download/v1/app.zip',
    'https://github.com/PlaybookMediaLLC/another-repo/releases/download/v1/app.zip',
    'https://github.com/PlaybookMediaLLC/dante-creator-studio-evil/releases/download/v1/app.zip',
    'https://github.com/PlaybookMediaLLC/textream-evil/releases/download/v1/app.zip',
    'https://github.com/PlaybookMediaLLC/dante-creator-studio/../../OtherOrg/evil/releases/download/v1/app.zip',
    'https://github.com/PlaybookMediaLLC/dante-creator-studio/%2e%2e/%2e%2e/OtherOrg/evil/releases/download/v1/app.zip',
  ])('rejects unsafe URLs after the repository rename: %s', (url) => {
    expect(isAllowedAppcastUrl(url)).toBe(false)
  })

  it('rejects untrusted hosts, wrong repos, ports/credentials, weak signatures, bad releaseNotesLink, traversal/entities, comments, and DOCTYPE/XXE', () => {
    expect(isAllowedAppcastUrl('https://github.com/OtherOrg/evil/releases/download/v1/app.zip')).toBe(false)
    expect(isAllowedAppcastUrl('https://user:pass@github.com/PlaybookMediaLLC/textream/releases/download/v1/app.zip')).toBe(false)
    expect(isAllowedAppcastUrl('https://github.com:8443/PlaybookMediaLLC/textream/releases/download/v1/app.zip')).toBe(false)
    expect(isAllowedAppcastUrl('https://github.com/PlaybookMediaLLC/textream/releases/download/v1/app.zip')).toBe(true)

    expect(validateAppcastXmlPayload('not xml')).toBe(false)
    expect(
      validateAppcastXmlPayload(
        VALID_APPCAST_XML.replace('https://github.com', 'http://github.com'),
      ),
    ).toBe(false)
    expect(
      validateAppcastXmlPayload(
        VALID_APPCAST_XML.replace('https://github.com', 'https://evil.example.com'),
      ),
    ).toBe(false)
    expect(
      validateAppcastXmlPayload(
        VALID_APPCAST_XML.replace(VALID_SIG, 'short-invalid-sig'),
      ),
    ).toBe(false)
    expect(
      validateAppcastXmlPayload(
        VALID_APPCAST_XML.replace(
          'https://creators.usedante.app/changelog',
          'javascript:alert(1)',
        ),
      ),
    ).toBe(false)
    // Reject unscoped githubusercontent in releaseNotesLink
    expect(
      validateAppcastXmlPayload(
        VALID_APPCAST_XML.replace(
          'https://creators.usedante.app/changelog',
          'https://objects.githubusercontent.com/attacker-bucket/evil.html',
        ),
      ),
    ).toBe(false)
    // Reject XML entity smuggling of path traversal in releaseNotesLink
    expect(
      validateAppcastXmlPayload(
        VALID_APPCAST_XML.replace(
          'https://creators.usedante.app/changelog',
          'https://github.com/PlaybookMediaLLC/dante-creator-studio/&#46;&#46;/&#46;&#46;/OtherOrg/phishing',
        ),
      ),
    ).toBe(false)
    expect(
      validateAppcastXmlPayload(
        `<?xml version="1.0"?><!DOCTYPE foo [<!ENTITY xxe "bad">]>${VALID_APPCAST_XML}`,
      ),
    ).toBe(false)
    // Commented-out enclosure must not count as a real enclosure
    expect(
      validateAppcastXmlPayload(
        `<?xml version="1.0"?><rss version="2.0"><channel><!-- <enclosure url="https://github.com/PlaybookMediaLLC/textream/releases/download/v1.9.0/a.zip" sparkle:edSignature="${VALID_SIG}" /> --></channel></rss>`,
      ),
    ).toBe(false)
  })

  it('follows allowlisted HTTPS redirects and rejects untrusted redirect targets', async () => {
    // A hop across repository names (current <-> pre-rename path) must be followed.
    const legacyUrl = UPSTREAM_APPCAST_URL.replace('/dante-creator-studio/', '/textream/')
    expect(legacyUrl).not.toBe(UPSTREAM_APPCAST_URL)
    const assetUrl = 'https://release-assets.githubusercontent.com/github-production-release-asset/appcast.xml'
    const feedResponse = new Response(VALID_APPCAST_XML, { status: 200 })
    Object.defineProperty(feedResponse, 'url', { value: assetUrl })
    const allowedRedirectFetch = vi
      .fn()
      .mockResolvedValueOnce(
        new Response(null, { status: 301, headers: { location: legacyUrl } }),
      )
      .mockResolvedValueOnce(
        new Response(null, {
          status: 302,
          headers: {
            location:
              'https://release-assets.githubusercontent.com/github-production-release-asset/appcast.xml',
          },
        }),
      )
      .mockResolvedValueOnce(feedResponse)

    const ok = await fetchSparkleAppcast(allowedRedirectFetch as unknown as typeof fetch)
    expect(ok.ok).toBe(true)
    expect(ok.source).toBe('fresh')
    expect(ok.xml).toBe(VALID_APPCAST_XML)
    expect(allowedRedirectFetch).toHaveBeenCalledTimes(3)
    expect(allowedRedirectFetch).toHaveBeenNthCalledWith(1, UPSTREAM_APPCAST_URL, expect.objectContaining({ redirect: 'manual' }))
    expect(allowedRedirectFetch).toHaveBeenNthCalledWith(2, legacyUrl, expect.objectContaining({ redirect: 'manual' }))
    expect(allowedRedirectFetch).toHaveBeenNthCalledWith(3, assetUrl, expect.objectContaining({ redirect: 'manual' }))

    _resetAppcastCacheForTests()

    const evilRedirectFetch = vi.fn().mockResolvedValueOnce(
      new Response(null, {
        status: 302,
        headers: { location: 'https://evil.example.com/fake-appcast.xml' },
      }),
    )
    const blocked = await fetchSparkleAppcast(evilRedirectFetch as unknown as typeof fetch)
    expect(blocked.ok).toBe(false)
    expect(blocked.status).toBe(502)
    expect(evilRedirectFetch).toHaveBeenCalledTimes(1)
  })

  it('caches valid appcast responses and serves stale cache on upstream failure after TTL expiry', async () => {
    vi.useFakeTimers()
    vi.setSystemTime(new Date('2026-11-28T16:00:00Z'))

    const okFetch = vi.fn(async () => new Response(VALID_APPCAST_XML, { status: 200 }))
    const first = await fetchSparkleAppcast(okFetch as unknown as typeof fetch)
    expect(first.ok).toBe(true)
    expect(first.source).toBe('fresh')

    const cached = await fetchSparkleAppcast(okFetch as unknown as typeof fetch)
    expect(cached.source).toBe('cache')
    expect(okFetch).toHaveBeenCalledTimes(1)

    // Advance past 5-minute TTL and simulate upstream 500 -> stale cache served
    vi.advanceTimersByTime(6 * 60 * 1000)
    const failFetch = vi.fn(async () => new Response('Server Error', { status: 500 }))
    const stale = await fetchSparkleAppcast(failFetch as unknown as typeof fetch)
    expect(stale.ok).toBe(true)
    expect(stale.source).toBe('stale')
    expect(stale.xml).toContain('1.9.0')
  })

  it('backs off on 404/503 and rejects oversized or invalid payloads with 502', async () => {
    const failFetch = vi.fn(async () => new Response('Not Found', { status: 404 }))
    const failed = await fetchSparkleAppcast(failFetch as unknown as typeof fetch)
    expect(failed.ok).toBe(false)
    expect(failed.status).toBe(503)

    const backedOff = await fetchSparkleAppcast(failFetch as unknown as typeof fetch)
    expect(failFetch).toHaveBeenCalledTimes(1)
    expect(backedOff.status).toBe(503)

    _resetAppcastCacheForTests()

    const hugeFetch = vi.fn(
      async () =>
        new Response('A'.repeat(300 * 1024), {
          status: 200,
          headers: { 'content-length': String(300 * 1024) },
        }),
    )
    const huge = await fetchSparkleAppcast(hugeFetch as unknown as typeof fetch)
    expect(huge.ok).toBe(false)
    expect(huge.status).toBe(502)
  })

  it('allows signed GitHub release-asset redirects containing %2F and %2E in query params while blocking them in paths', async () => {
    const signedRedirectUrl =
      'https://release-assets.githubusercontent.com/github-production-release-asset/123456/abcdef?rscd=attachment&rsct=application%2Foctet-stream&sig=abc%2Fdef%2Eghi%3D'
    expect(isAllowedAppcastUrl(signedRedirectUrl)).toBe(true)
    expect(
      isAllowedAppcastUrl(
        'https://release-assets.githubusercontent.com/github-production-release-asset/%2e%2e/evil?rsct=application%2Foctet-stream',
      ),
    ).toBe(false)
    expect(
      isAllowedAppcastUrl(
        'https://release-assets.githubusercontent.com/github-production-release-asset/123%2f456?rsct=application%2Foctet-stream',
      ),
    ).toBe(false)

    let callCount = 0
    const redirectFetch = vi.fn(async (url: string) => {
      callCount += 1
      if (callCount === 1) {
        return new Response(null, {
          status: 302,
          headers: { location: signedRedirectUrl },
        })
      }
      expect(url).toBe(signedRedirectUrl)
      return new Response(VALID_APPCAST_XML, {
        status: 200,
        headers: { 'content-type': 'application/xml' },
      })
    })

    const result = await fetchSparkleAppcast(redirectFetch as unknown as typeof fetch)
    expect(result.ok).toBe(true)
    expect(result.status).toBe(200)
    expect(result.source).toBe('fresh')
    expect(redirectFetch).toHaveBeenCalledTimes(2)
  })
})
