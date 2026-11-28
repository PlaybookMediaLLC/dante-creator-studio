import { createFileRoute, Link, notFound } from '@tanstack/react-router'
import { BandFrame } from '../../components/layout/BandFrame'
import { useDownloadModal } from '../../components/layout/DownloadContext'
import { FinalCtaBand } from '../../components/sections/FinalCtaBand'
import { COMPARISONS } from '../../data/features'
import { SITE } from '../../data/site'

export const Route = createFileRoute('/compare/$competitor')({
  loader: ({ params }) => {
    const spec = COMPARISONS.find((c) => c.slug === params.competitor)
    if (!spec) {
      throw notFound()
    }
    return { spec }
  },
  head: ({ loaderData }) => {
    const spec = loaderData?.spec
    return {
      meta: [
        {
          title: spec
            ? `${spec.cardTitle} — ${SITE.name}`
            : `Compare — ${SITE.name}`,
        },
        {
          name: 'description',
          content: spec?.lede ?? SITE.description,
        },
        ...(spec
          ? [
              { property: 'og:title', content: `${spec.cardTitle} — ${SITE.name}` },
              { property: 'og:url', content: `${SITE.origin}/compare/${spec.slug}` },
            ]
          : []),
      ],
      links: spec
        ? [{ rel: 'canonical', href: `${SITE.origin}/compare/${spec.slug}` }]
        : [],
    }
  },
  component: ComparePage,
})

function ComparePage() {
  const { spec } = Route.useLoaderData()
  const { openDownload } = useDownloadModal()

  return (
    <>
      <BandFrame variant="plain">
        <div className="subpage-hero">
          <p className="eyebrow">Comparison · {spec.cardTitle}</p>
          <h1>{spec.headline}</h1>
          <p className="lede">{spec.lede}</p>
          <div className="cta">
            <button type="button" className="btn dark" onClick={openDownload}>
              Download Dante Free
            </button>
            <Link className="btn light" to="/">
              Back to Overview
            </Link>
          </div>
        </div>
      </BandFrame>

      <BandFrame>
        <div className="pad">
          <h2>Feature-by-feature comparison</h2>
          <div className="table-scroll">
            <table className="compare-table">
              <thead>
                <tr>
                  <th scope="col">Capability</th>
                  <th scope="col">Dante for Creators</th>
                  <th scope="col">{spec.competitor}</th>
                </tr>
              </thead>
              <tbody>
                {spec.rows.map((row) => (
                  <tr key={row.feature}>
                    <th scope="row">{row.feature}</th>
                    <td>{row.dante}</td>
                    <td>{row.other}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        </div>
      </BandFrame>

      <FinalCtaBand />
    </>
  )
}
