import demosCssUrl from '../styles/demos.css?url'
import { createFileRoute } from '@tanstack/react-router'
import { EveryCreatorSection } from '../components/features/EveryCreatorSection'
import { FeaturesBento } from '../components/features/FeaturesBento'
import { HeroSection } from '../components/hero/HeroSection'
import { FaqSection } from '../components/sections/FaqSection'
import { FinalCtaBand } from '../components/sections/FinalCtaBand'
import { FreeEditionsSection } from '../components/sections/FreeEditionsSection'
import { IosShowcaseSection } from '../components/sections/IosShowcaseSection'
import { PillarsRow } from '../components/sections/PillarsRow'
import { ProofLaurelsSection } from '../components/sections/ProofLaurelsSection'
import { TrustSection } from '../components/sections/TrustSection'
import { FAQ_ITEMS } from '../data/features'
import { safeJsonLd } from '../data/seo'
import { SITE } from '../data/site'

const FAQ_SCHEMA = {
  '@context': 'https://schema.org',
  '@type': 'FAQPage',
  mainEntity: FAQ_ITEMS.map((item) => ({
    '@type': 'Question',
    name: item.question,
    acceptedAnswer: {
      '@type': 'Answer',
      text: item.answer,
    },
  })),
}

export const Route = createFileRoute('/')({
  head: () => ({
    meta: [
      { title: `${SITE.name} — Free Voice-Tracking Teleprompter for Mac` },
      {
        property: 'og:title',
        content: `${SITE.name} — Stay on script. Never lose eye contact.`,
      },
      { property: 'og:description', content: SITE.description },
      { property: 'og:url', content: SITE.origin },
    ],
    links: [
      { rel: 'canonical', href: SITE.origin },
      { rel: 'stylesheet', href: demosCssUrl },
    ],
    scripts: [
      {
        type: 'application/ld+json',
        children: safeJsonLd(FAQ_SCHEMA),
      },
    ],
  }),
  component: HomePage,
})

function HomePage() {
  return (
    <>
      <HeroSection />
      <PillarsRow />
      <FeaturesBento />
      <EveryCreatorSection />
      <TrustSection />
      <IosShowcaseSection />
      <ProofLaurelsSection />
      <FreeEditionsSection />
      <FaqSection />
      <FinalCtaBand />
    </>
  )
}
