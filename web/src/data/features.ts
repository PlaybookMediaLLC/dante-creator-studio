export interface FeatureCategory {
  title: string
  items: string[]
}

/**
 * Every item must map to shipping code in the macOS app. Planned work belongs in
 * ROADMAP_ITEMS (src/data/site.ts), never here.
 */
export const ALL_FEATURE_CATEGORIES: FeatureCategory[] = [
  {
    title: 'Prompter & Notch',
    items: [
      'MacBook notch-snapped overlay',
      'Translucent floating window',
      'External display with mirror mode for glass rigs',
      'Excluded from screen sharing by default',
      'Auto next page with a countdown',
      'Adjustable width, text size & opacity',
      'OpenDyslexic font & right-to-left scripts',
      'Keyboard, clicker & foot-pedal control',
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
      'Offline Parakeet 0.6B English model',
      'Apple Speech engine for instant setup',
      'Real-time WPM pacing feedback',
    ],
  },
  {
    title: 'Scripts & Presets',
    items: [
      'Multi-page Creator Script Library',
      'Live read-time & WPM estimate',
      'YouTube Studio preset',
      'Shorts / Reels / TikTok preset',
      'Podcast & Keynote presets',
      'Free-form [bracket] stage cues',
      'PowerPoint & Keynote speaker-notes import',
      'Portable .dante script files',
    ],
  },
  {
    title: 'Take Export & Studio',
    items: [
      'Post-take Take Summary',
      'Final Cut Pro .fcpxml markers',
      'DaVinci Resolve .edl markers',
      'Premiere Pro .csv markers',
      'Clean-pass .srt & .vtt captions',
      'Retake, page & stage-cue markers',
      'OBS WebSocket v5 recording sync',
      'Browser Monitor & Director Console',
    ],
  },
]

export const TOTAL_FEATURE_COUNT = ALL_FEATURE_CATEGORIES.reduce(
  (sum, group) => sum + group.items.length,
  0,
)

export interface FormatPreset {
  id: string
  label: string
  /** Mirrors CreatorPreset.targetWPM in Textream/Shared/CreatorPreset.swift. */
  targetWpm: number
  duration: string
  placement: string
  behaviors: string
  description: string
}

/** Kept in lock-step with Textream/Shared/CreatorPreset.swift (enforced by tests). */
export const CREATOR_PRESETS: FormatPreset[] = [
  {
    id: 'youtube',
    label: 'YouTube',
    targetWpm: 150,
    duration: 'Open-ended',
    placement: 'Near camera',
    behaviors: 'Large type · Screen awake',
    description:
      'Natural eye contact, 150 WPM pacing, and large readable type for studio camera rigs.',
  },
  {
    id: 'shorts',
    label: 'Shorts',
    targetWpm: 165,
    duration: '60 s target',
    placement: 'Near camera',
    behaviors: 'Large type · Bright cues',
    description:
      'Tight 60-second pacing, near-camera framing, and high-contrast stage cues for vertical video.',
  },
  {
    id: 'podcast',
    label: 'Podcast',
    targetWpm: 140,
    duration: 'Open-ended',
    placement: 'Standard',
    behaviors: 'Paragraph dividers · Timer',
    description:
      'Ad-lib resilient Smart Follow with paragraph dividers and an elapsed session timer.',
  },
  {
    id: 'keynote',
    label: 'Keynote',
    targetWpm: 135,
    duration: 'Open-ended',
    placement: 'Below the notch',
    behaviors: 'Auto next page · Dividers',
    description:
      'Pinned below the notch, hidden from screen share, screen kept awake, and automatic next page.',
  },
]

export interface FaqItem {
  question: string
  answer: string
}

export const FAQ_ITEMS: FaqItem[] = [
  {
    question: 'Is Dante for Creators really free?',
    answer:
      'Yes. Dante for Mac is free with no watermarks, no time limits, no accounts, and no subscription. Smart Follow, offline speech models, and every export format are included.',
  },
  {
    question: 'Is there an iPhone or iPad app?',
    answer:
      'It is coming soon. The iPhone and iPad app (iOS and iPadOS 26 or later) is not on the App Store yet. Today, any phone or tablet browser on your Wi-Fi can follow or control Dante on your Mac through Browser Monitor and Director Console.',
  },
  {
    question: 'Which Macs are supported, and where do I download it?',
    answer:
      'Dante for Mac is a direct download from GitHub Releases — a Developer ID signed, Apple-notarized Universal app for Apple Silicon and Intel Macs on macOS 15 Sequoia or later. It is not on the Mac App Store. Offline speech models larger than 300 MB need Apple Silicon; Intel Macs can use Apple Speech or the lightweight models.',
  },
  {
    question: 'Does my voice audio or script ever leave my Mac?',
    answer:
      'With an offline speech model, microphone audio and scripts stay on your Mac. With the Apple Speech engine, Apple may process audio on-device or on its servers depending on your Mac, language, and macOS version. Dante has no backend servers collecting scripts, takes, or recordings.',
  },
  {
    question: 'Will viewers see the teleprompter when I screen-share or record in OBS?',
    answer:
      'No. Dante hides its overlay window from screen capture by default, so Zoom, OBS, Loom, and macOS screen recordings show your desktop without the teleprompter. Capture drivers and HDMI hardware vary, so make a quick test recording before going live.',
  },
  {
    question: 'What happens if I pause, ad-lib, or stumble over a sentence?',
    answer:
      'Smart Follow runs a streaming Smith–Waterman alignment engine that waits when you pause or improvise and picks up again when you rejoin the script. If you restart a sentence, Smart Retake detects the re-read, jumps back, and logs a retake marker.',
  },
  {
    question: 'How does Dante connect with Final Cut Pro, DaVinci Resolve, and Premiere Pro?',
    answer:
      'After a take, the Take Summary exports marker files — .fcpxml for Final Cut Pro, .edl for DaVinci Resolve, and .csv for Premiere Pro — plus clean-pass .srt and .vtt captions. Markers cover retakes, good-take starts, page breaks, and your [bracket] stage cues.',
  },
  {
    question: 'Can I import PowerPoint or Keynote speaker notes?',
    answer:
      'Yes. Drop a PowerPoint (.pptx) or Apple Keynote (.key) file directly onto the editor and each slide’s presenter notes becomes a page. For Google Slides, export to .pptx first.',
  },
  {
    question: 'Can a producer or co-host control the teleprompter remotely?',
    answer:
      'Yes. Turn on Browser Monitor or Director Console in Settings → Connections, then open the local address or scan the QR code from any phone, tablet, or laptop browser on the same Wi-Fi. Director Console lets a producer push and live-edit script text. No cloud accounts are involved.',
  },
  {
    question: 'Does it work with physical teleprompters like the Elgato Prompter?',
    answer:
      'Yes. Dante can drive an external display with a mirrored image for beam-splitter glass rigs such as the Elgato Prompter.',
  },
]
