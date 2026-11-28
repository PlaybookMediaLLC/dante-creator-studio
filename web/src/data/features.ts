export interface FeatureCategory {
  title: string
  items: string[]
}

export const ALL_FEATURE_CATEGORIES: FeatureCategory[] = [
  {
    title: 'Prompter & Notch',
    items: [
      'MacBook notch-snapped overlay',
      'Translucent floating glass window',
      'External beam-splitter mirror output',
      'Hidden from Zoom, OBS & Loom shares',
      'Instant 3-2-1 filming countdown',
      'Customizable width, font scale & opacity',
      'Reading guide focal bar',
      'Keyboard & foot-pedal transport',
    ],
  },
  {
    title: 'Smart Follow & AI',
    items: [
      'Streaming Smith–Waterman word alignment',
      'Smart Retake automatic line rewind',
      'Offline Nemotron 3.5 Streaming model',
      'Offline Qwen3-ASR 1.7B model',
      'Offline Canary 180M Flash model',
      'Native Apple Speech fallback',
      'Ad-lib & pause recovery without drift',
      'Real-time WPM pacing feedback',
    ],
  },
  {
    title: 'Scripts & Presets',
    items: [
      'Multi-page Creator Script Library',
      'Live read-time & WPM calculator',
      'YouTube Studio 16:9 preset',
      'Shorts / Reels / TikTok 9:16 preset',
      'Podcast & Keynote presets',
      'Inline [B-ROLL], [PAUSE] & [CTA] cues',
      'Markdown import & clean copy',
      'Private iCloud sync across Apple devices',
    ],
  },
  {
    title: 'Take Export & NLE',
    items: [
      'Post-take Studio Summary card',
      'Final Cut Pro .FCPXML rough-cut markers',
      'DaVinci Resolve & Premiere .EDL export',
      'Word-timed .SRT & .VTT subtitles',
      'One-click Studio Handoff Pack bundle',
      'Retake & stumble timestamp logging',
      'OBS WebSocket v5 auto-start/stop sync',
      'LAN Director browser control server',
    ],
  },
]

export interface FormatPreset {
  id: string
  label: string
  columnWidth: string
  targetWpm: string
  fontSize: string
  cueStyle: string
  description: string
}

export const CREATOR_PRESETS: FormatPreset[] = [
  {
    id: 'youtube',
    label: 'YouTube',
    columnWidth: '460 pt centered',
    targetWpm: '150 WPM',
    fontSize: '26 pt · 1.45×',
    cueStyle: '[B-ROLL] + Chapter markers',
    description: 'Balanced focal width beneath the MacBook lens for natural 16:9 talking-head delivery.',
  },
  {
    id: 'shorts',
    label: 'Shorts',
    columnWidth: '340 pt tight',
    targetWpm: '175 WPM',
    fontSize: '28 pt · 1.35×',
    cueStyle: '[HOOK] + High-energy pacing',
    description: 'Tight eye-line column built for rapid 60-second vertical hooks with zero horizontal eye sweep.',
  },
  {
    id: 'podcast',
    label: 'Podcast',
    columnWidth: '540 pt relaxed',
    targetWpm: '135 WPM',
    fontSize: '24 pt · 1.55×',
    cueStyle: '[TOPIC] + Ad-read callouts',
    description: 'Generous outline spacing designed for conversational riffing and sponsor reads.',
  },
  {
    id: 'keynote',
    label: 'Keynote',
    columnWidth: '620 pt stage',
    targetWpm: '130 WPM',
    fontSize: '32 pt · 1.5×',
    cueStyle: '[SLIDE] + [PAUSE] cues',
    description: 'High-contrast large typography readable at arm’s length or across a beam-splitter glass rig.',
  },
]

export interface FaqItem {
  question: string
  answer: string
}

export const FAQ_ITEMS: FaqItem[] = [
  {
    question: 'Is Dante for Creators really 100% free?',
    answer:
      'Yes. Dante for Mac, iPhone, and iPad is completely free with no watermarks, no time limits, no accounts, and no subscription paywalls blocking Smart Follow, offline AI models, or NLE exports.',
  },
  {
    question: 'Which Macs and iOS devices are supported?',
    answer:
      'Dante for Mac ships as a Developer ID signed and Apple notarized Universal binary supporting both Apple Silicon (M1/M2/M3/M4) and Intel Macs on macOS 15 Sequoia and later. The companion app supports iPhone and iPad on iOS/iPadOS 26+.',
  },
  {
    question: 'Does my voice audio or script ever leave my device?',
    answer:
      'No. When you use offline local GGUF speech models on Mac or on-device Apple Speech, microphone audio and scripts stay 100% on your hardware. Dante has no backend servers collecting scripts, takes, or recordings.',
  },
  {
    question: 'Will viewers see the teleprompter when I screen-share or record in OBS?',
    answer:
      'No. On macOS, Dante configures its overlay window with NSWindow.SharingType.none so Zoom, OBS, Loom, and macOS screen recordings exclude the teleprompter automatically. On iPhone and iPad, presenter-only capture saves clean video to Photos without the script overlay.',
  },
  {
    question: 'What happens if I pause, ad-lib, or stumble over a sentence?',
    answer:
      'Smart Follow runs a streaming Smith–Waterman alignment engine that waits calmly when you pause or improvise and snaps back the moment you rejoin the script. If you restart a sentence, Smart Retake detects the re-read and marks the clean pass automatically.',
  },
  {
    question: 'How does Dante connect with Final Cut Pro, DaVinci Resolve, and Premiere Pro?',
    answer:
      'After any take, Dante’s Take Summary exports clean .FCPXML timelines, .EDL edit decision lists, word-timed .SRT/.VTT captions, and Studio Handoff Packs so editors jump straight to clean takes without scrubbing dead air.',
  },
  {
    question: 'Can a producer or co-host control the teleprompter remotely?',
    answer:
      'Yes. Enable LAN Director Mode or Browser Remote on your Mac and open the local Wi-Fi URL from any iPad, iPhone, or producer’s browser to adjust pacing, jump pages, or edit lines live with zero cloud accounts.',
  },
  {
    question: 'Does it work with physical teleprompters like the Elgato Prompter?',
    answer:
      'Yes. Dante supports external display output with horizontal and vertical mirror modes, making it work seamlessly on the Elgato Prompter and standard beam-splitter glass rigs alongside OBS WebSocket v5 automation.',
  },
]

export interface ComparisonSpec {
  slug: string
  competitor: string
  cardTitle: string
  cardSummary: string
  bgClass: string
  headline: string
  lede: string
  rows: { feature: string; dante: string; other: string }[]
}

export const COMPARISONS: ComparisonSpec[] = [
  {
    slug: 'elgato',
    competitor: 'Elgato Camera Hub',
    cardTitle: 'Dante vs Elgato Camera Hub',
    cardSummary: 'Hardware-tied companion utility, or a native macOS + iOS studio teleprompter.',
    bgClass: 'bg-vs-elgato',
    headline: 'A native studio alternative to Elgato Camera Hub',
    lede: 'Love your Elgato Prompter display, but want streaming offline AI voice tracking, Smart Retake, MacBook notch support, and NLE exports? Dante drives external prompter glass and works anywhere without hardware lock-in.',
    rows: [
      { feature: 'Price', dante: '$0 Free (Mac + iOS)', other: 'Requires Elgato hardware' },
      { feature: 'Voice Tracking Engine', dante: 'Streaming Smith–Waterman + offline GGUF AI models', other: 'Basic voice sync (hardware-gated)' },
      { feature: 'MacBook Notch Overlay', dante: 'Native notch & floating glass (screen-share hidden)', other: 'Not built for MacBook notch' },
      { feature: 'iPhone & iPad Camera App', dante: 'Native presenter-only capture + LAN remote', other: 'No standalone iOS camera teleprompter' },
      { feature: 'NLE Exports (.FCPXML / .SRT)', dante: 'Built-in Take Summary + .FCPXML / .EDL / .SRT', other: 'Not included' },
      { feature: 'OBS WebSocket v5 Sync', dante: 'Native auto-record sync', other: 'Via Stream Deck plugin' },
    ],
  },
  {
    slug: 'teleprompter-com',
    competitor: 'Teleprompter.com',
    cardTitle: 'Dante vs Teleprompter.com',
    cardSummary: 'Recurring cloud subscription, or 100% free native Apple apps with offline AI.',
    bgClass: 'bg-vs-teleprompter',
    headline: 'Private, native speed without the monthly subscription',
    lede: 'Dante gives Mac, iPhone, and iPad creators resilient Smart Follow voice tracking, offline local speech models, and zero-account privacy — completely free.',
    rows: [
      { feature: 'Price', dante: '$0 Free forever', other: 'Recurring monthly/annual subscription' },
      { feature: 'MacBook Notch Integration', dante: 'Native macOS notch + hidden from screen shares', other: 'Web / standard window focused' },
      { feature: 'Offline AI Speech Models', dante: 'Local GGUF (Nemotron, Qwen3-ASR, Canary)', other: 'Cloud-dependent / basic scroll' },
      { feature: 'Account Requirement', dante: 'Zero accounts required', other: 'Account required for sync/features' },
      { feature: 'LAN Director Mode', dante: 'Built-in local Wi-Fi producer server', other: 'Cloud relay subscription' },
      { feature: 'Post-Production Exports', dante: '.FCPXML, .EDL, .SRT, .VTT & Handoff Packs', other: 'Basic caption/video export' },
    ],
  },
  {
    slug: 'promptsmart',
    competitor: 'PromptSmart Pro',
    cardTitle: 'Dante vs PromptSmart Pro',
    cardSummary: 'Legacy subscription teleprompter, or modern Apple Silicon studio workflow.',
    bgClass: 'bg-vs-promptsmart',
    headline: 'Built for modern YouTube, OBS, and NLE creators',
    lede: 'Keep rock-solid voice tracking and gain MacBook notch invisibility, Smart Retake clean-pass detection, OBS WebSocket v5 sync, and instant Final Cut & Resolve timeline exports.',
    rows: [
      { feature: 'Price', dante: '$0 Free (Mac + iOS + iPadOS)', other: 'Paid subscription tiers' },
      { feature: 'Smart Retake Detection', dante: 'Automatic rewind & clean-pass logging', other: 'Manual scroll back on stumbles' },
      { feature: 'Offline Neural ASR on Mac', dante: 'Optional local GGUF models on Apple Silicon', other: 'Proprietary VoiceTrack only' },
      { feature: 'OBS & Stream Deck Workflow', dante: 'Native OBS WebSocket v5 + dante:// deep links', other: 'No native OBS sync' },
      { feature: 'NLE Timeline Exports', dante: '.FCPXML + .EDL + .SRT + .VTT', other: 'Not included' },
      { feature: 'Apple Notarized macOS App', dante: 'Universal arm64 + x86_64 native SwiftUI', other: 'iOS-first desktop wrapper' },
    ],
  },
]

export interface ChangelogRelease {
  version: string
  date: string
  title: string
  highlights: string[]
}

export const CHANGELOG_RELEASES: ChangelogRelease[] = [
  {
    version: '1.6.1',
    date: 'November 27, 2026',
    title: 'Signed, Apple Notarized Universal Release',
    highlights: [
      'Developer ID signed, Apple notarized, and stapled universal macOS .dmg verified via Gatekeeper (spctl --assess).',
      'Full Pro Studio Suite parity across macOS 15+ (Apple Silicon & Intel) and iOS 26+.',
      'Hardened release signing verification tests and automated notarization checks.',
    ],
  },
  {
    version: '1.6.0',
    date: 'November 27, 2026',
    title: 'Pro Studio Suite (Phases 1–5)',
    highlights: [
      'Smart Retake detection with automatic sentence rewind and clean-pass timeline logging.',
      'Take Summary & NLE export suite (.FCPXML, .EDL, .SRT, .VTT, and Studio Handoff Packs).',
      'OBS WebSocket v5 recording sync, LAN Director browser mode, and Creator Format Presets.',
    ],
  },
  {
    version: '1.2.0',
    date: 'November 27, 2026',
    title: 'On-Device Local AI Speech Models & iOS Capture',
    highlights: [
      'Optional 100% offline local GGUF models on Mac (Nemotron 3.5 Streaming, Qwen3-ASR 1.7B, Canary 180M Flash).',
      'Presenter-only camera capture on iPhone and iPad saving clean video without teleprompter overlay.',
    ],
  },
]
