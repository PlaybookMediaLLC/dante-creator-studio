import { createFileRoute } from '@tanstack/react-router'
import {
  PRIVACY_DESCRIPTION,
  PrivacyPageContent,
} from '../components/pages/PrivacyPageContent'
import { SITE } from '../data/site'

// Preserves legacy App Store Connect /privacy.html URL without 404
export const Route = createFileRoute('/privacy.html')({
  head: () => ({
    meta: [
      { title: `Privacy Policy — ${SITE.name}` },
      { name: 'description', content: PRIVACY_DESCRIPTION },
    ],
    links: [{ rel: 'canonical', href: `${SITE.origin}/privacy` }],
  }),
  component: PrivacyHtmlPage,
})

function PrivacyHtmlPage() {
  return <PrivacyPageContent />
}
