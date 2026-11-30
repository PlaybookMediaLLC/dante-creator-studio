import { createFileRoute } from '@tanstack/react-router'
import { BandFrame } from '../components/layout/BandFrame'
import { FinalCtaBand } from '../components/sections/FinalCtaBand'
import { CHANGELOG_RELEASES, formatReleaseDate } from '../data/changelog'
import { SITE } from '../data/site'

export const Route = createFileRoute('/changelog')({
  head: () => ({
    meta: [
      { title: `Release Notes & Changelog — ${SITE.name}` },
      {
        name: 'description',
        content: 'Release notes and version history for Dante for Creators on macOS.',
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
            Every macOS release is signed, Apple notarized, and published openly
            on GitHub Releases. These notes come straight from the project
            changelog.
          </p>
        </div>
      </BandFrame>

      <BandFrame>
        <div className="pad prose">
          {CHANGELOG_RELEASES.map((rel) => (
            <section key={rel.version} className="release" aria-labelledby={`v${rel.version}`}>
              <p className="eyebrow">
                <time dateTime={rel.isoDate}>{formatReleaseDate(rel.isoDate)}</time>
              </p>
              <h2 id={`v${rel.version}`}>Version {rel.version}</h2>
              {rel.sections.map((section) => (
                <div key={section.heading}>
                  <h3>{section.heading}</h3>
                  <ul>
                    {section.entries.map((entry) => (
                      <li key={entry}>{entry}</li>
                    ))}
                  </ul>
                </div>
              ))}
            </section>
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
