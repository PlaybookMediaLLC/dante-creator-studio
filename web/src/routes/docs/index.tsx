import { createFileRoute, Link } from '@tanstack/react-router'
import { BandFrame } from '../../components/layout/BandFrame'
import { FinalCtaBand } from '../../components/sections/FinalCtaBand'
import { SITE } from '../../data/site'

export const Route = createFileRoute('/docs/')({
  head: () => ({
    meta: [
      { title: `Creator Guide & Documentation — ${SITE.name}` },
      {
        name: 'description',
        content:
          'Complete Creator Guide for Dante for Creators on macOS, iPhone, and iPad: Smart Follow, offline local AI models, OBS WebSocket v5, LAN Director Mode, and NLE exports.',
      },
    ],
    links: [{ rel: 'canonical', href: `${SITE.origin}/docs` }],
  }),
  component: DocsPage,
})

function DocsPage() {
  return (
    <>
      <BandFrame variant="plain">
        <div className="subpage-hero">
          <p className="eyebrow">Creator Guide · macOS, iPhone &amp; iPad</p>
          <h1>Everything you need to run a calm studio shoot.</h1>
          <p className="lede">
            Setup guides for Smart Follow voice tracking, 100% offline local AI
            speech models, OBS WebSocket v5 automation, LAN Director Mode, and
            one-click NLE exports.
          </p>
        </div>
      </BandFrame>

      <BandFrame>
        <div className="pad prose">
          <h2 id="quick-start">1. Quick Start on Mac</h2>
          <p>
            Download the signed and Apple-notarized universal <code>.dmg</code>{' '}
            and drag <strong>Dante</strong> into your <code>/Applications</code>{' '}
            folder. On first launch, macOS asks for Microphone and Speech
            Recognition permissions so Smart Follow can track your voice locally.
          </p>
          <ul>
            <li>
              <strong>Notch Mode:</strong> Pins your script directly beneath the
              MacBook camera lens for natural eye contact.
            </li>
            <li>
              <strong>Floating Glass Mode:</strong> Position a translucent
              overlay anywhere over Keynote, Figma, or Xcode.
            </li>
            <li>
              <strong>External Mirror Mode:</strong> Send horizontally flipped
              output to an Elgato Prompter or physical beam-splitter hood.
            </li>
          </ul>

          <h2 id="smart-follow">2. Smart Follow &amp; Smart Retake</h2>
          <p>
            Dante aligns spoken words against your script using a streaming
            Smith–Waterman engine. If you pause for emphasis or ad-lib a tangent,
            the overlay waits smoothly until you return to the script. If you
            stumble and restart a sentence, <strong>Smart Retake</strong>{' '}
            detects the repeat, rewinds the highlight, and logs the clean pass
            for post-production export.
          </p>

          <h2 id="local-ai">3. 100% Offline Local AI Models (macOS)</h2>
          <p>
            Open <strong>Settings → Speech Engine</strong> on Mac to download
            benchmarked local GGUF speech models — including{' '}
            <strong>Nemotron 3.5 Streaming</strong>,{' '}
            <strong>Qwen3-ASR 1.7B</strong>, and{' '}
            <strong>Canary 180M Flash</strong>. Models are downloaded once from
            Hugging Face and executed entirely on-device on Apple Silicon with
            zero cloud audio uploads.
          </p>

          <h2 id="presets">4. Creator Presets &amp; Script Cues</h2>
          <p>
            Organize multi-page scripts inside the Creator Library and apply
            one-tap presets for <strong>YouTube Studio</strong>,{' '}
            <strong>Shorts / Reels</strong>, <strong>Podcast</strong>, or{' '}
            <strong>Keynote</strong>. Drop inline tags like{' '}
            <code>[B-ROLL: desk closeup]</code>, <code>[PAUSE]</code>, or{' '}
            <code>[CTA]</code> to surface visual director cues and automatic NLE
            timeline markers.
          </p>

          <h2 id="lan-remote">5. LAN Remote, Director Mode &amp; OBS WebSocket v5</h2>
          <p>
            Enable <strong>LAN Director Mode</strong> in Studio Integrations to
            serve a live control panel on your local Wi-Fi network. Producers on
            any browser — or creators using Dante on iPhone/iPad — can adjust
            pacing, jump pages, and tweak lines in real time without cloud
            accounts. Connect <strong>OBS WebSocket v5</strong> on port{' '}
            <code>4455</code> to start and stop OBS recordings automatically
            with your teleprompter countdown.
          </p>

          <h2 id="exports">6. Take Summary &amp; NLE Exports</h2>
          <p>
            When a take wraps, <strong>Studio Take Summary</strong> calculates
            clean-pass duration, average WPM, and retake counts, and exports:
          </p>
          <ul>
            <li>
              <code>.FCPXML</code> — rough-cut markers and clean ranges for
              Final Cut Pro and DaVinci Resolve.
            </li>
            <li>
              <code>.EDL</code> — standard edit decision lists for Premiere Pro
              and Resolve.
            </li>
            <li>
              <code>.SRT</code> &amp; <code>.VTT</code> — word-timed captions
              aligned to your clean pass.
            </li>
            <li>
              <strong>Studio Handoff Pack</strong> — bundled script, markers,
              and captions ready for an editor.
            </li>
          </ul>

          <div className="cta" style={{ marginTop: 32 }}>
            <Link className="btn light" to="/support">
              Troubleshooting &amp; Support
            </Link>
            <a
              className="btn light"
              href={SITE.wikiUrl}
              target="_blank"
              rel="noreferrer"
            >
              Read the Strategic Deep Wiki
            </a>
          </div>
        </div>
      </BandFrame>

      <FinalCtaBand />
    </>
  )
}
