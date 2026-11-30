import { afterEach, describe, expect, it, vi } from 'vitest'
import { performance } from 'node:perf_hooks'
import { parseChangelog } from '../src/data/changelog'
import {
  _resetAppcastCacheForTests,
  fetchSparkleAppcast,
  validateAppcastXmlPayload,
} from '../src/server/appcast'
import {
  _resetReleaseCacheForTests,
  fetchLatestRelease,
  mapGitHubRelease,
  sanitizeGitHubUrl,
} from '../src/server/releases'

const VALID_SIG = btoa('B'.repeat(64))

const VALID_ENCLOSURE = `<enclosure url="https://github.com/PlaybookMediaLLC/dante-creator-studio/releases/download/v1.12.0/Dante-for-Creators-macOS-universal.app.zip" length="18500000" type="application/octet-stream" sparkle:edSignature="${VALID_SIG}" />`

const VALID_APPCAST_XML = `<?xml version="1.0" encoding="UTF-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Dante for Creators Updates</title>
    <item>
      <title>Version 1.12.0</title>
      <sparkle:version>120</sparkle:version>
      <sparkle:shortVersionString>1.12.0</sparkle:shortVersionString>
      <sparkle:releaseNotesLink>https://creators.usedante.app/changelog</sparkle:releaseNotesLink>
      ${VALID_ENCLOSURE}
    </item>
  </channel>
</rss>
`

function buildSyntheticChangelog(releaseCount: number): string {
  const blocks: string[] = []
  for (let i = releaseCount; i >= 1; i--) {
    blocks.push(
      `## [1.${i}.0](https://github.com/PlaybookMediaLLC/dante-creator-studio/compare/v1.${i - 1}.0...v1.${i}.0) (2026-11-${String((i % 28) + 1).padStart(2, '0')})\n\n` +
        '### Features\n\n' +
        `* **studio:** add preset layout tuning ([#${i}](https://example.com/${i})) ([abcdef0](https://example.com/c))\n` +
        `* **retake:** improve smart retake detection for pause recovery ([#${i + 1000}](https://example.com/${i}))\n` +
        '* **ci:** internal pipeline tweak\n\n' +
        '### Bug Fixes\n\n' +
        '* **macos:** keep notch overlay crisp on external displays\n',
    )
  }
  return blocks.join('\n')
}

function median(values: number[]): number {
  const sorted = [...values].sort((a, b) => a - b)
  return sorted[Math.floor(sorted.length / 2)] ?? 0
}

afterEach(() => {
  _resetReleaseCacheForTests()
  _resetAppcastCacheForTests()
})

describe('Query, parsing, caching & ReDoS performance guardrails', () => {
  it('parses large changelogs within strict speed budget and linear O(N) scaling', () => {
    const smallDoc = buildSyntheticChangelog(40)
    const largeDoc = buildSyntheticChangelog(400)

    // Warm up JIT
    expect(parseChangelog(smallDoc)).toHaveLength(40)

    const smallSamples: number[] = []
    for (let i = 0; i < 7; i++) {
      const t0 = performance.now()
      const res = parseChangelog(smallDoc)
      smallSamples.push(performance.now() - t0)
      expect(res).toHaveLength(40)
    }
    const smallMs = median(smallSamples)

    const largeSamples: number[] = []
    for (let i = 0; i < 7; i++) {
      const t0 = performance.now()
      const res = parseChangelog(largeDoc)
      largeSamples.push(performance.now() - t0)
      expect(res).toHaveLength(400)
    }
    const largeMs = median(largeSamples)

    // 400 releases (~100 KB markdown) must parse well under 150ms.
    expect(largeMs).toBeLessThan(150)
    // Guard against accidental quadratic O(N^2) regression (10x input must stay under 25x time + 10ms floor).
    expect(largeMs).toBeLessThan(Math.max(10, smallMs * 25))
  })

  it('validates appcast XML quickly and resists quadratic ReDoS / adversarial payloads', () => {
    for (let i = 0; i < 10; i++) {
      expect(validateAppcastXmlPayload(VALID_APPCAST_XML)).toBe(true)
    }

    // Measure pure loop time without Vitest expect() overhead inside the hot loop.
    let validCount = 0
    const t0 = performance.now()
    for (let i = 0; i < 500; i++) {
      if (validateAppcastXmlPayload(VALID_APPCAST_XML)) validCount += 1
    }
    const elapsedMs = performance.now() - t0
    expect(validCount).toBe(500)
    expect(elapsedMs).toBeLessThan(500)

    // Adversarial payloads MUST start with valid <?xml / <rss and include valid enclosures
    // where appropriate so they actually reach comment stripping and releaseNotesLink scanning.
    const adversarialPayloads: Array<{ name: string; xml: string }> = [
      {
        name: 'unclosed_comments_200kb',
        xml: `<?xml version="1.0"?><rss><channel>${'<!--'.repeat(50_000)}${VALID_ENCLOSURE}</channel></rss>`,
      },
      {
        name: 'many_short_comments',
        xml: `<?xml version="1.0"?><rss><channel>${'<!-- x -->'.repeat(2_000)}${VALID_ENCLOSURE}</channel></rss>`,
      },
      {
        name: 'repeated_unclosed_enclosures',
        xml: `<?xml version="1.0"?><rss><channel>${'<enclosure '.repeat(2_000)}/></channel></rss>`,
      },
      {
        name: 'repeated_unclosed_release_notes_tags',
        xml: `<?xml version="1.0"?><rss><channel><item>${VALID_ENCLOSURE}${'<sparkle:releaseNotesLink>'.repeat(4_000)}</item></channel></rss>`,
      },
      {
        name: 'untrusted_release_notes_link_after_valid_enclosure',
        xml: `<?xml version="1.0"?><rss><channel><item>${VALID_ENCLOSURE}<sparkle:releaseNotesLink>https://evil.example.com/${'a/'.repeat(2_000)}</sparkle:releaseNotesLink></item></channel></rss>`,
      },
    ]

    for (const { name, xml } of adversarialPayloads) {
      const start = performance.now()
      const valid = validateAppcastXmlPayload(xml)
      const elapsed = performance.now() - start
      if (name === 'many_short_comments') {
        // Valid XML with 2,000 comments must still validate in linear time (< 50ms).
        expect(valid).toBe(true)
      } else {
        expect(valid, `Adversarial payload ${name} should be rejected`).toBe(false)
      }
      expect(elapsed, `Adversarial payload ${name} took ${elapsed.toFixed(2)}ms (possible ReDoS)`).toBeLessThan(50)
    }
  })

  it('coalesces 100 concurrent release queries into 1 upstream fetch and serves hot cache sub-millisecond', async () => {
    const fetchMock = vi.fn(async () => {
      await new Promise((resolve) => setTimeout(resolve, 15))
      return new Response(
        JSON.stringify({
          tag_name: 'v1.12.0',
          html_url: 'https://github.com/PlaybookMediaLLC/dante-creator-studio/releases/tag/v1.12.0',
          assets: [
            {
              name: 'Dante-for-Creators-macOS-universal.dmg',
              browser_download_url:
                'https://github.com/PlaybookMediaLLC/dante-creator-studio/releases/download/v1.12.0/Dante-for-Creators-macOS-universal.dmg',
              size: 19 * 1024 * 1024,
            },
          ],
        }),
        { status: 200 },
      )
    })

    const results = await Promise.all(
      Array.from({ length: 100 }, () => fetchLatestRelease(fetchMock as unknown as typeof fetch)),
    )
    expect(fetchMock).toHaveBeenCalledTimes(1)
    expect(results.every((r) => r.version === '1.12.0')).toBe(true)

    let hits = 0
    const t0 = performance.now()
    for (let i = 0; i < 1000; i++) {
      const cached = await fetchLatestRelease(fetchMock as unknown as typeof fetch)
      if (cached.version === '1.12.0') hits += 1
    }
    const cacheMs = performance.now() - t0
    expect(hits).toBe(1000)
    expect(cacheMs).toBeLessThan(80)
    expect(fetchMock).toHaveBeenCalledTimes(1)
  })

  it('serves cached Sparkle appcast lookups sub-millisecond and maps 1,000 release payloads rapidly', async () => {
    const okFetch = vi.fn(async () => new Response(VALID_APPCAST_XML, { status: 200 }))
    const initial = await fetchSparkleAppcast(okFetch as unknown as typeof fetch)
    expect(initial.ok).toBe(true)
    expect(initial.source).toBe('fresh')

    let cacheHits = 0
    const tCache0 = performance.now()
    for (let i = 0; i < 1000; i++) {
      const hit = await fetchSparkleAppcast(okFetch as unknown as typeof fetch)
      if (hit.source === 'cache') cacheHits += 1
    }
    const cacheMs = performance.now() - tCache0
    expect(cacheHits).toBe(1000)
    expect(cacheMs).toBeLessThan(80)
    expect(okFetch).toHaveBeenCalledTimes(1)

    const samplePayload = {
      tag_name: 'v1.12.0',
      html_url: 'https://github.com/PlaybookMediaLLC/dante-creator-studio/releases/tag/v1.12.0',
      assets: [
        {
          name: 'Dante-for-Creators-macOS-universal.dmg',
          browser_download_url:
            'https://github.com/PlaybookMediaLLC/dante-creator-studio/releases/download/v1.12.0/Dante-for-Creators-macOS-universal.dmg',
          size: 19 * 1024 * 1024,
        },
      ],
    }

    for (let i = 0; i < 10; i++) {
      mapGitHubRelease(samplePayload)
    }

    let okMappings = 0
    const tMap0 = performance.now()
    for (let i = 0; i < 1000; i++) {
      const mapped = mapGitHubRelease(samplePayload)
      const safe = sanitizeGitHubUrl(
        'https://github.com/PlaybookMediaLLC/dante-creator-studio/releases/tag/v1.12.0',
        'https://creators.usedante.app/',
      )
      if (mapped.version === '1.12.0' && safe.includes('github.com')) okMappings += 1
    }
    const mapMs = performance.now() - tMap0
    expect(okMappings).toBe(1000)
    expect(mapMs).toBeLessThan(1000)
  })
})
