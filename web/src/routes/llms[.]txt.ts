import { createFileRoute } from '@tanstack/react-router'
import { ROADMAP_ITEMS, SITE } from '../data/site'

export const Route = createFileRoute('/llms.txt')({
  server: {
    handlers: {
      GET: async () => {
        const roadmap = ROADMAP_ITEMS.map((item) => item.title).join('; ')
        const body = `# ${SITE.name}
> ${SITE.description}

- Website: ${SITE.origin}
- Pricing: Free ($0) — no watermarks, no accounts, no subscription.
- Availability: macOS 15+ via direct download from GitHub Releases (Universal Apple Silicon & Intel, Developer ID signed & Apple notarized). Not on the Mac App Store. The iPhone & iPad app (iOS/iPadOS 26+) is coming soon and is not on the App Store yet.
- Core features (macOS): MacBook notch & floating teleprompter hidden from screen shares; Smart Follow streaming Smith–Waterman voice alignment; Smart Retake; optional offline speech models (Nemotron 3.5 Streaming, Qwen3-ASR 1.7B, Canary 180M Flash, Parakeet 0.6B; models over 300 MB need Apple Silicon) or Apple Speech; creator presets; PowerPoint (.pptx) & Keynote (.key) speaker-notes import; Take Summary with Final Cut Pro .fcpxml, DaVinci Resolve .edl and Premiere Pro .csv markers plus .srt/.vtt captions; OBS WebSocket v5 recording sync; Browser Monitor & Director Console over local Wi-Fi.
- Coming later (not shipping yet): ${roadmap}.
- Creator Guide: ${SITE.origin}/docs
- Privacy Policy: ${SITE.origin}/privacy
- Support: ${SITE.origin}/support (${SITE.supportEmail})
- Releases: ${SITE.releasesUrl}
`
        return new Response(body, {
          headers: {
            'Content-Type': 'text/plain; charset=utf-8',
            'Cache-Control': 'public, max-age=3600',
            'X-Content-Type-Options': 'nosniff',
          },
        })
      },
    },
  },
})
