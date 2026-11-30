export const SITE = {
  name: 'Dante for Creators',
  shortName: 'Dante',
  company: 'Playbook Interactive Media LLC',
  origin: 'https://creators.usedante.app',
  supportEmail: 'support@playbookinteractivemedia.com',
  githubRepo: 'PlaybookMediaLLC/dante-creator-studio',
  githubUrl: 'https://github.com/PlaybookMediaLLC/dante-creator-studio',
  releasesUrl: 'https://github.com/PlaybookMediaLLC/dante-creator-studio/releases',
  wikiUrl: 'https://github.com/PlaybookMediaLLC/dante-creator-studio/wiki',
  /** Fallback only — the live version comes from GitHub Releases at request time. */
  defaultVersion: '1.9.4',
  description:
    'Native, fast teleprompter for Mac with Smart Follow voice tracking, optional offline speech models, and marker and caption exports for Final Cut Pro, DaVinci Resolve, and Premiere Pro. Free. iPhone and iPad coming soon.',
  /** Mac-only wording for the SoftwareApplication JSON-LD record. */
  appDescription:
    'Free native teleprompter for macOS with Smart Follow voice tracking, optional offline speech models, and marker and caption exports for Final Cut Pro, DaVinci Resolve, and Premiere Pro.',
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
      'Pinned directly beneath your MacBook camera so every sentence keeps natural eye contact — and excluded from screen capture by default.',
    label: 'Notch & Floating Overlay',
    detail: 'Excluded from screen capture via macOS window sharing controls',
    icon: 'notch',
  },
  {
    statement:
      'Streaming Smith–Waterman word alignment recovers naturally when you pause, ad-lib, or restart a line — with optional speech models that run fully offline on Apple Silicon.',
    label: 'Smart Follow & Local AI',
    detail: 'Nemotron 3.5 · Qwen3-ASR 1.7B · Canary 180M · Parakeet · Apple Speech',
    icon: 'cpu',
  },
  {
    statement:
      'Finish a take and hand your editor marker files and clean-pass captions for Final Cut Pro, DaVinci Resolve, or Premiere Pro.',
    label: 'Take Summary & NLE Markers',
    detail: '.fcpxml · .edl · .csv · .srt · .vtt',
    icon: 'export',
  },
]

export interface EcosystemBadge {
  name: string
  accent: string
  kind: 'youtube' | 'fcp' | 'resolve' | 'premiere' | 'obs' | 'apple'
}

export const ECOSYSTEM_BADGES: EcosystemBadge[] = [
  { name: 'YouTube', accent: '#c90028', kind: 'youtube' },
  { name: 'Final Cut Pro', accent: '#2f6bff', kind: 'fcp' },
  { name: 'DaVinci Resolve', accent: '#b04b20', kind: 'resolve' },
  { name: 'Premiere Pro', accent: '#6a3fd8', kind: 'premiere' },
  { name: 'OBS Studio', accent: 'var(--ink)', kind: 'obs' },
  { name: 'Apple Silicon', accent: 'var(--ink)', kind: 'apple' },
]

export interface PlatformAvailability {
  id: 'mac' | 'ios'
  name: string
  badge: string
  status: 'available' | 'coming-soon'
  price: string
  cadence: string
  subtitle: string
  features: string[]
}

/** One free product: Mac is available today, iPhone & iPad are not yet on the App Store. */
export const PLATFORMS: PlatformAvailability[] = [
  {
    id: 'mac',
    name: 'Dante for Mac',
    badge: 'macOS 15+',
    status: 'available',
    price: '$0',
    cadence: 'free forever',
    subtitle:
      'Direct download — Developer ID signed and Apple notarized. Universal for Apple Silicon and Intel Macs.',
    features: [
      'Notch-snapped, floating & external mirror display modes',
      'Smart Follow voice tracking with Smart Retake',
      'Optional offline speech models (Apple Silicon recommended)',
      'Take Summary with .fcpxml, .edl, .csv, .srt & .vtt exports',
      'OBS WebSocket v5: prompter starts when OBS records',
      'Remote Connection & Director Mode in any browser on your Wi-Fi',
      'Hidden from screen sharing by default',
      'No accounts, no telemetry, no watermarks',
    ],
  },
  {
    id: 'ios',
    name: 'iPhone & iPad',
    badge: 'iOS 26+',
    status: 'coming-soon',
    price: 'Soon',
    cadence: 'coming to the App Store',
    subtitle: 'Presenter-only camera recording and a pocket remote for Dante on your Mac.',
    features: [
      'Record video with your script beside the camera lens',
      'Overlay never appears in the saved recording',
      'Smart Follow voice tracking & tap-to-scroll',
      'YouTube, Shorts, Podcast & Keynote presets',
      'Studio Remote for Dante on Mac over local Wi-Fi',
    ],
  },
]

/** Planned work that is not shipping yet. Never list these as current features. */
export const ROADMAP_ITEMS: { title: string; detail: string }[] = [
  {
    title: 'iPhone & iPad on the App Store',
    detail: 'Presenter-only camera recording and Studio Remote for your Mac.',
  },
  {
    title: 'iCloud script sync',
    detail: 'Keep your Script Library in step across Mac, iPhone, and iPad.',
  },
  {
    title: 'Studio Handoff Packs',
    detail: 'One bundle with script, markers, and captions for your editor.',
  },
  {
    title: 'Stream Deck integration',
    detail: 'Trigger prompter controls from Elgato Stream Deck keys.',
  },
  {
    title: 'Markdown import',
    detail: 'Bring scripts in from Markdown files with headings as pages.',
  },
]
