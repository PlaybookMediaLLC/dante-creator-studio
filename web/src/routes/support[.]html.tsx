import { createFileRoute } from '@tanstack/react-router'
import { SupportPageContent } from '../components/pages/SupportPageContent'
import { SITE } from '../data/site'

// Preserves legacy App Store Connect /support.html URL without 404
export const Route = createFileRoute('/support.html')({
  head: () => ({
    meta: [
      { title: `Support & Troubleshooting — ${SITE.name}` },
      {
        name: 'description',
        content:
          'Setup help, macOS/iOS permissions troubleshooting, and direct creator support for Dante for Creators.',
      },
    ],
    links: [{ rel: 'canonical', href: `${SITE.origin}/support` }],
  }),
  component: SupportHtmlPage,
})

function SupportHtmlPage() {
  return <SupportPageContent />
}
