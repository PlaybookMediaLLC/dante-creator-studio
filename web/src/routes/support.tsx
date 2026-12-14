import { createFileRoute } from '@tanstack/react-router'
import { SupportPageContent } from '../components/pages/SupportPageContent'
import { breadcrumbScript } from '../data/seo'
import { SITE } from '../data/site'

export const Route = createFileRoute('/support')({
  head: () => ({
    meta: [
      { title: `Support & Troubleshooting — ${SITE.name}` },
      {
        name: 'description',
        content:
          'Setup help, macOS permissions troubleshooting, and direct email support for Dante for Creators.',
      },
      { property: 'og:title', content: `Support & Troubleshooting — ${SITE.name}` },
      {
        property: 'og:description',
        content:
          'Setup help, macOS permissions troubleshooting, and direct email support for Dante for Creators.',
      },
      { property: 'og:url', content: `${SITE.origin}/support` },
    ],
    links: [{ rel: 'canonical', href: `${SITE.origin}/support` }],
    scripts: [breadcrumbScript([{ name: 'Home', path: '/' }, { name: 'Support', path: '/support' }])],
  }),
  component: SupportPage,
})

function SupportPage() {
  return <SupportPageContent />
}
