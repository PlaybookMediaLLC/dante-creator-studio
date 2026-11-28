export const SITE = {
  name: 'Dante for Creators',
  shortName: 'Dante',
  company: 'Playbook Interactive Media LLC',
  origin: 'https://creators.usedante.app',
  supportEmail: 'support@playbookinteractivemedia.com',
  githubRepo: 'PlaybookMediaLLC/textream',
  githubUrl: 'https://github.com/PlaybookMediaLLC/textream',
  releasesUrl: 'https://github.com/PlaybookMediaLLC/textream/releases',
  wikiUrl: 'https://github.com/PlaybookMediaLLC/textream/wiki',
  defaultVersion: '1.6.1',
  description:
    'Native, fast, smart teleprompter for Mac, iPhone, and iPad — with Smart Follow speech alignment, 100% offline local AI models, presenter-only camera recording, and zero-relink NLE exports. Completely free.',
} as const

export interface ReleaseInfo {
  version: string
  tag: string
  releaseUrl: string
  dmgUrl: string
  sizeLabel: string
}

export const FALLBACK_RELEASE: ReleaseInfo = {
  version: SITE.defaultVersion,
  tag: `v${SITE.defaultVersion}`,
  releaseUrl: `${SITE.releasesUrl}/tag/v${SITE.defaultVersion}`,
  dmgUrl: `${SITE.releasesUrl}/latest`,
  sizeLabel: 'Universal macOS (Apple Silicon & Intel)',
}

export interface EditorialPillar {
  statement: string
  label: string
  detail: string
  icon: 'notch' | 'cpu' | 'export'
}

export const EDITORIAL_PILLARS: EditorialPillar[] = [
  {
    statement:
      'Pinned directly beneath your MacBook camera so every sentence keeps natural eye contact — and stays completely invisible to Zoom, OBS, and Loom.',
    label: 'Notch & Floating Overlay',
    detail: 'Hidden from screen capture via macOS Window Sharing API',
    icon: 'notch',
  },
  {
    statement:
      'Streaming Smith–Waterman word alignment recovers naturally when you pause, ad-lib, or restart a line — running 100% offline with local GGUF speech models.',
    label: 'Smart Follow & Local AI',
    detail: 'Nemotron 3.5 · Qwen3-ASR 1.7B · Canary 180M · Apple Speech',
    icon: 'cpu',
  },
  {
    statement:
      'Finish a take and hand off clean rough-cut timelines, burned-in marker tables, and synchronized subtitles straight into Final Cut Pro, DaVinci Resolve, or Premiere.',
    label: 'Take Intelligence & NLE Handoff',
    detail: '.FCPXML · .EDL · .SRT · .VTT · Studio Handoff Packs',
    icon: 'export',
  },
]

export interface EcosystemBadge {
  name: string
  accent: string
  kind: 'youtube' | 'fcp' | 'resolve' | 'obs' | 'apple' | 'deck'
}

export const ECOSYSTEM_BADGES: EcosystemBadge[] = [
  { name: 'YouTube', accent: '#c90028', kind: 'youtube' },
  { name: 'Final Cut Pro', accent: '#2f6bff', kind: 'fcp' },
  { name: 'DaVinci Resolve', accent: '#b04b20', kind: 'resolve' },
  { name: 'OBS Studio', accent: '#161616', kind: 'obs' },
  { name: 'Apple Silicon', accent: '#1d1d1f', kind: 'apple' },
  { name: 'Stream Deck', accent: '#2f6bff', kind: 'deck' },
]

export interface FreeEdition {
  id: string
  name: string
  badge?: string
  pills?: { best: string; offer: string }
  price: string
  cadence: string
  subtitle: string
  highlighted?: boolean
  features: string[]
  ctaLabel: string
  ctaKind: 'download' | 'ios'
}

export const FREE_EDITIONS: FreeEdition[] = [
  {
    id: 'mac',
    name: 'Dante for Mac',
    badge: 'macOS 15+',
    price: '$0',
    cadence: 'free forever',
    subtitle: 'Signed & notarized universal build for Apple Silicon and Intel Macs.',
    features: [
      'Snapped-to-notch, floating & external mirror modes',
      'Smart Follow streaming voice alignment + Smart Retake',
      '100% offline local AI GGUF models on Mac',
      'OBS WebSocket v5 auto-sync & Stream Deck support',
      'One-click .FCPXML, .EDL, .SRT & .VTT exports',
      'Hidden from screen sharing by default',
      'Zero accounts, zero telemetry, zero watermarks',
    ],
    ctaLabel: 'Download for Mac',
    ctaKind: 'download',
  },
  {
    id: 'ios',
    name: 'iPhone & iPad',
    badge: 'iOS 26+',
    price: '$0',
    cadence: 'free forever',
    subtitle: 'Presenter-only camera recording and pocket LAN studio remote.',
    features: [
      'Record crisp video with script beside the camera lens',
      'Overlay stays invisible in final Photos recordings',
      'Smart Follow voice tracking & tap-to-scroll fallback',
      'YouTube, Shorts/Reels, Podcast & Keynote presets',
      'Bonjour LAN Studio Remote for controlling Mac',
      'Private iCloud Script Library sync across devices',
      'Beam-splitter glass mirror orientation support',
    ],
    ctaLabel: 'Explore iPhone & iPad',
    ctaKind: 'ios',
  },
  {
    id: 'studio',
    name: 'Complete Studio',
    pills: { best: 'All Platforms', offer: '100% Free' },
    price: '$0',
    cadence: 'everything included',
    subtitle: 'Mac, iPhone, iPad, LAN Director Mode, and every future update — free.',
    highlighted: true,
    features: [
      'Everything in Dante for Mac & iPhone/iPad',
      'Browser-based LAN Director Mode for live producers',
      'Multi-page scripts with [B-ROLL] & [PAUSE] cue cards',
      'Take Summary with WPM pacing & clean-pass metrics',
      'Studio Handoff Packs for zero-friction editor delivery',
      'dante:// deep links & external foot-pedal bindings',
      'Every studio feature unlocked with no subscription',
    ],
    ctaLabel: 'Download Free Suite',
    ctaKind: 'download',
  },
]
