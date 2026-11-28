import { afterEach, describe, expect, it, vi } from 'vitest'
import {
  _resetAppcastCacheForTests,
  fetchSparkleAppcast,
  isAllowedAppcastUrl,
  isValidBase64Ed25519Signature,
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
      <enclosure url="https://github.com/PlaybookMediaLLC/textream/releases/download/v1.9.0/Dante-for-Creators-macOS-universal.app.zip" length="16500000" type="application/octet-stream" sparkle:edSignature="${VALID_SIG}" />
    </item>
  </channel>
</rss>
`

afterEach(() => {
  vi.useRealTimers()
  _resetAppcastCacheForTests()
})

describe('Sparkle appcast proxy & validation', () => {
  it('accepts valid HTTPS GitHub release appcast XML with 64-byte EdDSA signature', () => {
    expect(isValidBase64Ed25519Signature(VALID_SIG)).toBe(true)
    expect(isValidBase64Ed25519Signature(ZERO_SIG)).toBe(false)
    expect(isValidBase64Ed25519Signature('not-64-bytes')).toBe(false)
    expect(validateAppcastXmlPayload(VALID_APPCAST_XML)).toBe(true)
  })

  it('rejects untrusted hosts, wrong repos, ports/credentials, weak signatures, bad releaseNotesLink, comments, and DOCTYPE/XXE', () => {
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
    const allowedRedirectFetch = vi
      .fn()
      .mockResolvedValueOnce(
        new Response(null, {
          status: 302,
          headers: {
            location:
              'https://release-assets.githubusercontent.com/github-production-release-asset/appcast.xml',
          },
        }),
      )
      .mockResolvedValueOnce(new Response(VALID_APPCAST_XML, { status: 200 }))

    const ok = await fetchSparkleAppcast(allowedRedirectFetch as unknown as typeof fetch)
    expect(ok.ok).toBe(true)
    expect(ok.source).toBe('fresh')
    expect(allowedRedirectFetch).toHaveBeenCalledTimes(2)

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
})
