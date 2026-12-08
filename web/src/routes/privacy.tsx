import { breadcrumbScript } from '../data/seo'
import { createFileRoute } from '@tanstack/react-router'
import { BandFrame } from '../components/layout/BandFrame'
import { SITE } from '../data/site'

export const PRIVACY_DESCRIPTION =
  'How Dante for Creators by Playbook Interactive Media LLC handles scripts, microphone audio, Apple Speech, local Hugging Face models, Photos saving, optional direct HTTPS article imports, and local-network modes.'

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

export function PrivacyPage() {
  return (
    <>
      <BandFrame variant="plain">
        <div className="subpage-hero">
          <p className="eyebrow">Privacy Policy · Last updated December 4, 2026</p>
          <h1>Your scripts stay on your hardware.</h1>
          <p className="lede">
            {SITE.name} by {SITE.company} is designed to operate without user
            accounts, developer analytics servers, or cloud audio storage.
          </p>
        </div>
      </BandFrame>

      <BandFrame>
        <div className="pad prose is-left">
          <h2>1. Summary</h2>
          <ul>
            <li>
              <strong>No accounts required:</strong> You never create an account
              or sign in to developer servers to use Dante.
            </li>
            <li>
              <strong>No third-party tracking SDKs:</strong> Dante contains zero
              advertising SDKs, behavioral trackers, or telemetry beacons.
            </li>
            <li>
              <strong>Local-first storage:</strong> Scripts, presets, and take
              summaries are stored locally on your device. Dante does not send
              them to {SITE.company}.
            </li>
          </ul>

          <h2>2. Microphone Audio &amp; Speech Recognition</h2>
          <p>
            Dante accesses your microphone only while Smart Follow speech
            tracking, dictation, or camera recording is active:
          </p>
          <ul>
            <li>
              <strong>Local GGUF AI Models (macOS):</strong> When you opt in to
              download a local model (such as Parakeet 0.6B, Nemotron 3.5
              Streaming, Qwen3-ASR 1.7B, or Canary 180M Flash) from Hugging
              Face, Hugging Face receives standard HTTPS request metadata (such as your IP address)
              during the file download. Once stored locally, speech recognition
              runs offline on your Mac and audio is not uploaded.
            </li>
            <li>
              <strong>Apple Speech Framework:</strong> When Apple Speech is
              selected, speech recognition is handled by Apple. Depending on
              your device, language, and OS version, Apple may process audio
              on-device or on Apple’s servers under Apple’s privacy policy. Use
              an offline model if audio must never leave your Mac.
            </li>
          </ul>

          <h2>3. On-Device Speech Synthesis &amp; Rehearsal Data (macOS, iPhone &amp; iPad)</h2>
          <p>
            Dante supports optional 100% on-device neural speech synthesis
            (FluidAudio Kokoro Core ML) alongside built-in Apple System Speech
            fallback for table-read playback, rehearsal practice, and local
            voiceover creation:
          </p>
          <ul>
            <li>
              <strong>Curated stock voices only:</strong> Dante ships curated
              Apache-2.0 stock voices only and never performs voice cloning or
              uploads your script text or audio to external synthesis servers.
            </li>
            <li>
              <strong>Pinned on-demand model downloads:</strong> Optional Kokoro
              Core ML model packs are downloaded on demand over HTTPS from
              pinned public Hugging Face commits, verified via SHA-256, stored
              inside <code>Application Support/Dante for Creators/SynthesisModels/</code>,
              excluded from automatic system and device backups, and run strictly
              offline once installed.
            </li>
            <li>
              <strong>Local-only rehearsal &amp; delivery profiles:</strong>{' '}
              Rehearsal sessions, generated audio caches, and delivery profiles
              remain strictly on your device (never mixed into published video
              exports) and can be cleared separately or purged completely at any
              time via{' '}
              <strong>
                Settings → Voice → Speech Synthesis → Delete All Speech Synthesis &amp; Rehearsal Data
              </strong>.
            </li>
            <li>
              <strong>Isolated spoken producer cues:</strong> Optional private
              spoken producer cues over Director Console are disabled by default,
              require a 6-digit pairing PIN and isolated wired headphone output,
              and never leave your local network.
            </li>
          </ul>

          <h2>4. Camera &amp; Photos Library</h2>
          <p>
            <strong>macOS (optional Framing Preview):</strong> Dante for
            Creators on Mac requests Camera permission only if you explicitly
            open the Framing Preview (built-in Mac camera, USB webcam, or iPhone
            Continuity Camera). Live frames are rendered strictly in memory on
            your Mac to help you check eye-line and composition — video is never
            recorded, saved to disk, analyzed in the cloud, or transmitted, and
            the camera session is released immediately when you hide the preview
            or dismiss the prompter.
          </p>
          <p>
            <strong>iPhone &amp; iPad (coming soon):</strong> The iPhone and
            iPad app is not on the App Store yet. When it ships, Dante on iPhone
            and iPad requests Camera, Microphone, and Photos add-only write
            permission solely to record presenter-only videos and save finished
            clips directly to your Photos library. If you open the in-app
            saved-recordings gallery to preview, trim, or delete Dante-created
            takes, iOS may request read/write Photos access scoped to managing
            those clips. Dante never indexes or uploads your Photos library to{' '}
            {SITE.company}.
          </p>

          <h2>5. Local-Network Modes (Browser Monitor, Director Console &amp; OBS)</h2>
          <p>
            Browser Monitor, Director Console, and OBS WebSocket v5 operate
            strictly over your local area network (Wi-Fi / localhost) without
            traversing external relay servers. Because local-network browser
            traffic on your LAN is not end-to-end encrypted by default, only
            enable Browser Monitor or Director Console on trusted private Wi-Fi
            networks.
          </p>

          <h2>6. Background Hotkeys, Clickers &amp; Foot Pedals (macOS)</h2>
          <p>
            To keep presenter clickers, USB/Bluetooth foot pedals (
            <code>F13</code>–<code>F19</code>), and studio hotkeys responsive
            while OBS, Keynote, Zoom, or Loom is the active app, macOS requires
            optional <strong>Accessibility</strong> or{' '}
            <strong>Input Monitoring</strong> permission:
          </p>
          <ul>
            <li>
              <strong>Session-scoped monitoring:</strong> Global key monitoring
              activates only while a teleprompter session is actively open and
              stops immediately when the overlay is dismissed or the app quits.
            </li>
            <li>
              <strong>Zero keystroke inspection or logging:</strong> Dante
              inspects only virtual hardware key codes and modifier flags
              against your configured studio bindings; it never reads typed
              characters, never records or logs keystrokes, and never transmits
              input events.
            </li>
            <li>
              <strong>Secure input &amp; typing safety:</strong> macOS Secure
              Event Input (such as password fields) is strictly respected, and
              typing inside foreground text fields suppresses non-pedal keys
              automatically.
            </li>
            <li>
              <strong>Graceful fallback:</strong> Without this permission, Dante
              falls back cleanly to local in-app hotkeys and background game
              controllers.
            </li>
          </ul>

          <h2>7. Software Updates (Direct macOS Builds)</h2>
          <p>
            Dante for Mac is distributed as a direct download (it is not on the
            Mac App Store). Direct-download builds periodically check{' '}
            <code>https://creators.usedante.app/appcast.xml</code> to download
            Ed25519-signed and Apple-notarized updates automatically in the
            background. System profiling is disabled: Dante does not transmit
            hardware specifications, CPU details, locale profiles, or personal
            telemetry during update checks. When a signed update archive is
            downloaded from GitHub Releases, GitHub receives standard HTTPS
            connection metadata (such as your IP address) under GitHub’s privacy
            statement. You can disable automatic checks or automatic background
            downloads at any time in{' '}
            <strong>Settings → General → About &amp; Reset → Software updates</strong>.
          </p>

          <h2>8. Optional Article &amp; Newsletter URL Imports</h2>
          <p>
            When you explicitly choose <strong>Import from URL…</strong> and
            enter a public <code>https://</code> webpage (such as a blog post,
            press release, or newsletter archive), your device connects directly
            to that publisher using an ephemeral, cookieless HTTPS session:
          </p>
          <ul>
            <li>
              <strong>No developer proxy or relay:</strong> Dante never routes
              URLs or fetched webpage content through {SITE.company} servers.
              The destination website receives a standard direct HTTPS request
              from your device (including your IP address) under that
              publisher’s privacy policy.
            </li>
            <li>
              <strong>Cookieless &amp; script-free parsing:</strong> Fetches
              never store cookies, browser cache, or credentials, never execute
              page JavaScript, and block private or local-network addresses
              automatically.
            </li>
            <li>
              <strong>No URL persistence:</strong> Article extraction runs
              strictly on-device; only the clean Script text you choose to
              import is saved locally, and the source URL is discarded when the
              import sheet closes.
            </li>
          </ul>

          <h2>9. Optional Google Gemini AI Features (BYOK &amp; Hosted Proxy)</h2>
          <p>
            Dante’s AI studio capabilities (Script Copilot, Thumbnail Studio
            Pro, Anti-Clickbait Titles, Post-Shoot Publish Pack, and optional
            multimodal Copyright &amp; Brand Audits) are{' '}
            <strong>disabled by default</strong>. Until you explicitly turn on{' '}
            <strong>Settings → Connections → AI Assistant (Gemini)</strong>,
            Dante makes zero AI network requests.
          </p>
          <ul>
            <li>
              <strong>Bring Your Own Key (BYOK):</strong> Your Gemini API key is
              stored exclusively in your device’s Apple Keychain (
              <code>kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly</code> —
              never synced across devices) and sent directly from your device to
              Google’s <code>generativelanguage.googleapis.com</code> over HTTPS
              under Google’s Gemini API terms.
            </li>
            <li>
              <strong>Optional Hosted Backend Proxy:</strong> If you opt into
              Dante’s hosted proxy (<code>/api/v1/ai/*</code>), requests are
              forwarded over HTTPS to Google Gemini without storing your
              scripts, prompts, transcripts, or generated thumbnails on{' '}
              {SITE.company} servers.
            </li>
            <li>
              <strong>Explicit Visual Upload Opt-In:</strong> Reference photos
              and thumbnails are included in multimodal AI requests only when
              you explicitly enable <strong>Allow Visual Uploads</strong>.
            </li>
            <li>
              <strong>On-Device Studio Tools:</strong> Platform format
              conversion (AVFoundation + Apple Vision auto-reframe), Brand Kit
              storage, deterministic Copyright/Brand preflight rules, and
              Publish Bundle exports run strictly on-device without transmitting
              API keys or credentials.
            </li>
          </ul>

          <h2>10. Contact</h2>
          <p>
            Questions about privacy or data handling? Email{' '}
            <a href={`mailto:${SITE.supportEmail}`}>{SITE.supportEmail}</a>.
          </p>
        </div>
      </BandFrame>
    </>
  )
}
