import { breadcrumbScript } from '../data/seo'
import { createFileRoute } from '@tanstack/react-router'
import { BandFrame } from '../components/layout/BandFrame'
import { FinalCtaBand } from '../components/sections/FinalCtaBand'
import { SITE } from '../data/site'
import { getChangelogReleases } from '../server/changelog'

export const Route = createFileRoute('/changelog')({
  loader: () => getChangelogReleases(),
  head: () => ({
    meta: [
      { title: `Release Notes & Changelog — ${SITE.name}` },
      {
        name: 'description',
        content: 'Release notes and version history for Dante for Creators on macOS.',
      },
      { property: 'og:title', content: `Release Notes & Changelog — ${SITE.name}` },
      {
        property: 'og:description',
        content: 'Release notes and version history for Dante for Creators on macOS.',
      },
      { property: 'og:url', content: `${SITE.origin}/changelog` },
    ],
    links: [{ rel: 'canonical', href: `${SITE.origin}/changelog` }],
    scripts: [breadcrumbScript([{ name: 'Home', path: '/' }, { name: 'Release Notes', path: '/changelog' }])],
  }),
  component: ChangelogPage,
})

function ChangelogPage() {
  const releases = Route.useLoaderData()
  return (
    <>
      <BandFrame variant="plain">
        <div className="subpage-hero">
          <p className="eyebrow">Release Notes</p>
          <h1>What’s new in Dante for Creators.</h1>
          <p className="lede">
            Every macOS release is signed, Apple notarized, and published openly
            on GitHub Releases. These notes come from the project changelog and
            list changes to Dante for Mac; build, website, and in-development
            iPhone &amp; iPad work is left out.
          </p>
        </div>
      </BandFrame>

      <BandFrame>
        <div className="pad prose is-left">
          {releases.map((rel) => (
            <section
              key={rel.version}
              className="release"
              aria-labelledby={rel.anchor}
            >
              <p className="eyebrow release-meta">
                <span className="tag-version">v{rel.version}</span>
                <time dateTime={rel.isoDate}>{rel.formattedDate}</time>
              </p>
              <h2 id={rel.anchor}>Version {rel.version}</h2>
              {rel.sections.length === 0 && (
                <p>Maintenance release with build and website fixes only.</p>
              )}
              {rel.sections.map((section) => (
                <div key={section.heading}>
                  <h3>{section.heading}</h3>
                  <ul>
                    {section.entries.map((entry, i) => (
                      <li key={`${i}-${entry}`}>{entry}</li>
                    ))}
                  </ul>
                </div>
              ))}
            </section>
          ))}

          <div className="cta">
            <a
              className="btn btn-raised"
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
