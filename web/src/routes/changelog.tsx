import { createFileRoute } from '@tanstack/react-router'
import { BandFrame } from '../components/layout/BandFrame'
import { FinalCtaBand } from '../components/sections/FinalCtaBand'
import { CHANGELOG_RELEASES } from '../data/features'
import { SITE } from '../data/site'

export const Route = createFileRoute('/changelog')({
  head: () => ({
    meta: [
      { title: `Release Notes & Changelog — ${SITE.name}` },
      {
        name: 'description',
        content:
          'Release notes and version history for Dante for Creators on macOS, iPhone, and iPad.',
      },
    ],
    links: [{ rel: 'canonical', href: `${SITE.origin}/changelog` }],
  }),
  component: ChangelogPage,
})

function ChangelogPage() {
  return (
    <>
      <BandFrame variant="plain">
        <div className="subpage-hero">
          <p className="eyebrow">Release Notes</p>
          <h1>What’s new in Dante for Creators.</h1>
          <p className="lede">
            Every macOS universal release is signed, Apple notarized, and
            published openly on GitHub Releases.
          </p>
        </div>
      </BandFrame>

      <BandFrame>
        <div className="pad prose">
          {CHANGELOG_RELEASES.map((rel) => (
            <div key={rel.version} style={{ marginBottom: 44 }}>
              <p className="eyebrow" style={{ marginBottom: 6 }}>
                v{rel.version} · {rel.date}
              </p>
              <h2 style={{ marginTop: 0 }}>{rel.title}</h2>
              <ul>
                {rel.highlights.map((item) => (
                  <li key={item}>{item}</li>
                ))}
              </ul>
            </div>
          ))}

          <div className="cta">
            <a
              className="btn light"
              href={SITE.releasesUrl}
              target="_blank"
              rel="noreferrer"
            >
              Browse all releases on GitHub
            </a>
          </div>
        </div>
      </BandFrame>

      <FinalCtaBand />
    </>
  )
}
