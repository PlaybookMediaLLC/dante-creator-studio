import { breadcrumbScript } from '../data/seo'
import { createFileRoute } from '@tanstack/react-router'
import { BandFrame } from '../components/layout/BandFrame'
import { SITE } from '../data/site'

export const PRIVACY_DESCRIPTION =
  'How Dante for Creators by Playbook Interactive Media LLC handles scripts, microphone audio, Apple Speech, local Hugging Face models, Photos saving, and local-network modes.'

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
          <p className="eyebrow">Privacy Policy · Last updated November 29, 2026</p>
          <h1>Your scripts stay on your hardware.</h1>
          <p className="lede">
            {SITE.name} by {SITE.company} is designed to operate without user
            accounts, developer analytics servers, or cloud audio storage.
          </p>
        </div>
      </BandFrame>

      <BandFrame>
        <div className="pad prose">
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

          <h2>3. Camera &amp; Photos Library (iPhone &amp; iPad, coming soon)</h2>
          <p>
            The iPhone and iPad app is not on the App Store yet. When it ships,
            Dante on iPhone and iPad requests Camera, Microphone, and Photos
            add-only write permission solely to record presenter-only videos and
            save finished clips directly to your Photos library. If you open the
            in-app saved-recordings gallery to preview, trim, or delete
            Dante-created takes, iOS may request read/write Photos access scoped
            to managing those clips. Dante never indexes or uploads your Photos
            library to {SITE.company}.
          </p>

          <h2>4. Local-Network Modes (Remote Connection, Director Mode &amp; OBS)</h2>
          <p>
            Remote Connection, Director Mode, and OBS WebSocket v5 operate
            strictly over your local area network (Wi-Fi / localhost) without
            traversing external relay servers. Because local-network browser
            traffic on your LAN is not end-to-end encrypted by default, only
            enable Remote Connection or Director Mode on trusted private Wi-Fi
            networks.
          </p>

          <h2>5. Software Updates (Direct macOS Builds)</h2>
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
            <strong>Settings → About &amp; Reset → Software updates</strong>.
          </p>

          <h2>6. Contact</h2>
          <p>
            Questions about privacy or data handling? Email{' '}
            <a href={`mailto:${SITE.supportEmail}`}>{SITE.supportEmail}</a>.
          </p>
        </div>
      </BandFrame>
    </>
  )
}
