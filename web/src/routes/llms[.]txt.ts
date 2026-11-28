import { createFileRoute } from '@tanstack/react-router'
import { SITE } from '../data/site'

export const Route = createFileRoute('/llms.txt')({
  server: {
    handlers: {
      GET: async () => {
        const body = `# ${SITE.name}
> ${SITE.description}

- Website: ${SITE.origin}
- Pricing: 100% Free ($0) across macOS, iPhone, and iPad — zero watermarks, zero accounts, zero paywalls.
- Platforms: macOS 15+ (Universal Apple Silicon & Intel, Developer ID signed & Apple notarized), iOS/iPadOS 26+.
- Core Features: MacBook notch & floating teleprompter (hidden from screen shares), Smart Follow streaming Smith-Waterman alignment, Smart Retake rewind, 100% offline local GGUF AI speech models on Mac, presenter-only iPhone/iPad camera recording, OBS WebSocket v5 sync, LAN Director Mode, and .FCPXML / .EDL / .SRT / .VTT / Studio Handoff Pack exports.
- Creator Guide: ${SITE.origin}/docs
- Privacy Policy: ${SITE.origin}/privacy
- Support: ${SITE.origin}/support (${SITE.supportEmail})
- Releases: ${SITE.releasesUrl}
`
        return new Response(body, {
          headers: {
            'Content-Type': 'text/plain; charset=utf-8',
            'Cache-Control': 'public, max-age=3600',
          },
        })
      },
    },
  },
})
