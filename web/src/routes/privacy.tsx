import { createFileRoute } from '@tanstack/react-router'
import {
  PRIVACY_DESCRIPTION,
  PrivacyPageContent,
} from '../components/pages/PrivacyPageContent'
import { breadcrumbScript } from '../data/seo'
import { SITE } from '../data/site'

export const Route = createFileRoute('/privacy')({
  head: () => ({
    meta: [
      { title: `Privacy Policy — ${SITE.name}` },
      { name: 'description', content: PRIVACY_DESCRIPTION },
      { property: 'og:title', content: `Privacy Policy — ${SITE.name}` },
      { property: 'og:description', content: PRIVACY_DESCRIPTION },
      { property: 'og:url', content: `${SITE.origin}/privacy` },
    ],
    links: [{ rel: 'canonical', href: `${SITE.origin}/privacy` }],
    scripts: [breadcrumbScript([{ name: 'Home', path: '/' }, { name: 'Privacy Policy', path: '/privacy' }])],
  }),
  component: PrivacyPage,
})

function PrivacyPage() {
  return <PrivacyPageContent />
}
