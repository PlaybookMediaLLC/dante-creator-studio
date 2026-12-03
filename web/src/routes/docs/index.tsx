import { breadcrumbScript } from '../../data/seo'
import { createFileRoute, Link } from '@tanstack/react-router'
import { BandFrame } from '../../components/layout/BandFrame'
import { FinalCtaBand } from '../../components/sections/FinalCtaBand'
import { CREATOR_PRESETS } from '../../data/features'
import { SITE } from '../../data/site'

export const Route = createFileRoute('/docs/')({
  head: () => ({
    meta: [
      { title: `Creator Guide & Documentation — ${SITE.name}` },
      {
        name: 'description',
        content:
          'Creator Guide for Dante for Creators on macOS: Smart Follow, offline speech models, creator presets, PowerPoint import, Remote Connection and Director Mode, OBS WebSocket v5, and marker exports.',
      },
      { property: 'og:title', content: `Creator Guide & Documentation — ${SITE.name}` },
      {
        property: 'og:description',
        content:
          'How to set up Dante for Mac: Smart Follow, offline speech models, presets, Remote Connection, OBS, and marker exports.',
      },
      { property: 'og:url', content: `${SITE.origin}/docs` },
    ],
    links: [{ rel: 'canonical', href: `${SITE.origin}/docs` }],
    scripts: [breadcrumbScript([{ name: 'Home', path: '/' }, { name: 'Creator Guide', path: '/docs' }])],
  }),
  component: DocsPage,
})

function DocsPage() {
  return (
    <>
      <BandFrame variant="plain">
        <div className="subpage-hero">
          <p className="eyebrow">Creator Guide · macOS</p>
          <h1>Everything you need to run a calm studio shoot.</h1>
          <p className="lede">
            Setup guides for Smart Follow voice tracking, offline speech models,
            creator presets, remote control over local Wi-Fi, OBS automation, and
            marker exports for your editor.
          </p>
        </div>
      </BandFrame>

      <BandFrame>
        <div className="pad prose is-left">
          <h2 id="quick-start">1. Quick Start on Mac</h2>
          <p>
            Download the signed and Apple-notarized universal <code>.dmg</code>{' '}
            from GitHub Releases and drag <strong>Dante</strong> into your{' '}
            <code>/Applications</code> folder. Dante for Mac is a direct
            download — it is not on the Mac App Store, and direct builds update
            themselves with signed in-app updates. The first time you use Smart
            Follow, macOS asks for Microphone and Speech Recognition access.
          </p>
          <ul>
            <li>
              <strong>Notch mode:</strong> pins your script directly beneath the
              MacBook camera for natural eye contact.
            </li>
            <li>
              <strong>Floating mode:</strong> place a translucent overlay anywhere
              on screen, over Keynote, a browser, or your editor.
            </li>
          </ul>

          <h2 id="external-display">2. External Display &amp; Glass Rigs</h2>
          <p>
            In <strong>Settings → External Display</strong>, send the prompter to a
            second screen. Choose <strong>Mirror</strong> for beam-splitter glass
            rigs such as the Elgato Prompter — the image is flipped horizontally
            by default, and you can change the mirror axis. With Auto next page
            on, Dante counts down before moving to the next page.
          </p>

          <h2 id="smart-follow">3. Smart Follow &amp; Smart Retake</h2>
          <p>
            Dante aligns spoken words against your script using a streaming
            Smith–Waterman engine. If you pause for emphasis or ad-lib a tangent,
            the overlay waits until you return to the script. If you stumble and
            restart a sentence, <strong>Smart Retake</strong> detects the repeat,
            rewinds the highlight, and logs a retake marker for your editor.
          </p>

          <h2 id="local-ai">4. Offline Speech Models (macOS)</h2>
          <p>
            In <strong>Settings → Guidance</strong>, choose{' '}
            <strong>Apple Speech</strong> for instant setup or{' '}
            <strong>Local Model</strong> to transcribe entirely on your Mac. Manage
            downloads in <strong>Settings → Speech Models</strong>. Recommended
            models include <strong>Nemotron 3.5 Streaming</strong> (live
            streaming), <strong>Qwen3-ASR 1.7B</strong> (strong accents and many
            languages), <strong>Canary 180M Flash</strong> (lowest memory), and{' '}
            <strong>Parakeet 0.6B</strong> (fast live English). Models download
            once from Hugging Face, are checked against a pinned checksum, and then
            run offline.
          </p>
          <p>
            Models larger than 300 MB need Apple Silicon to keep up in real time.
            On Intel Macs, use Apple Speech or a lightweight model such as Canary
            180M Flash. With Apple Speech, Apple may process audio on-device or on
            its servers depending on your Mac and language.
          </p>

          <h2 id="presets">5. Creator Presets, Script Cues &amp; Imports</h2>
          <p>
            Organize multi-page scripts in the Creator Script Library and apply a
            preset in one click. Each preset sets a target speaking pace used by
            the read-time estimate and pacing feedback:
          </p>
          <ul>
            {CREATOR_PRESETS.map((preset) => (
              <li key={preset.id}>
                <strong>
                  {preset.label} ({preset.targetWpm} WPM):
                </strong>{' '}
                {preset.description}
              </li>
            ))}
          </ul>
          <p>
            Write stage directions in square brackets — for example{' '}
            <code>[slight smile]</code> or <code>[pause]</code>. Dante shows them
            as cues, skips them while tracking your voice, and includes them as
            markers in your exports.
          </p>
          <ul>
            <li>
              Drop a PowerPoint <code>.pptx</code> onto the editor to turn each
              slide’s presenter notes into a page. For Keynote or Google Slides,
              export to <code>.pptx</code> first.
            </li>
            <li>
              Save and share standalone scripts as <code>.dante</code> files with{' '}
              <strong>File → Save As…</strong>
            </li>
            <li>
              Launch Dante from automation tools with a{' '}
              <code>dante://</code> link, for example{' '}
              <code>dante://read?text=Hello%20Creators</code>.
            </li>
          </ul>

          <h2 id="lan-remote">6. Remote Connection &amp; Director Mode</h2>
          <p>
            Both modes are off by default. Turn on <strong>Settings → Remote</strong>{' '}
            to mirror your prompter to any phone, tablet, or TV browser on the same
            Wi-Fi, or <strong>Settings → Director</strong> so a producer can push
            and live-edit script text from their browser. Open the address shown in
            Settings or scan its QR code — no accounts or cloud relay. Traffic is
            not end-to-end encrypted on the local network, so use these modes only
            on trusted Wi-Fi.
          </p>

          <h2 id="obs">7. OBS Studio WebSocket v5</h2>
          <p>
            In <strong>Settings → OBS Studio</strong>, connect to OBS’s WebSocket
            server (default port <code>4455</code>). With auto-start and
            auto-stop turned on, Dante starts the prompter when OBS starts
            recording and closes it when OBS stops.
          </p>

          <h2 id="exports">8. Take Summary &amp; Exports</h2>
          <p>
            When a take wraps, the <strong>Take Summary</strong> shows duration,
            average WPM, and retakes. Copying the summary adds your target pace,
            words completed, and longest pause.
            Choose <strong>File → Export Last Take</strong> to save:
          </p>
          <ul>
            <li>
              <code>.fcpxml</code> — markers for Final Cut Pro.
            </li>
            <li>
              <code>.edl</code> — markers for DaVinci Resolve.
            </li>
            <li>
              <code>.csv</code> — markers for Premiere Pro.
            </li>
            <li>
              <code>.srt</code> &amp; <code>.vtt</code> — word-timed captions
              built from the clean pass, skipping retakes.
            </li>
          </ul>
          <p>
            Markers cover retakes, good-take starts, page breaks, and your bracket
            stage cues.
          </p>

          <div className="cta" style={{ marginTop: 28 }}>
            <Link className="btn btn-raised" to="/support">
              Troubleshooting &amp; Support
            </Link>
            <Link className="btn btn-raised" to="/ios">
              iPhone &amp; iPad (coming soon)
            </Link>
          </div>
        </div>
      </BandFrame>

      <FinalCtaBand />
    </>
  )
}
