import { breadcrumbScript } from '../../data/seo'
import { createFileRoute, Link } from '@tanstack/react-router'
import { BandFrame } from '../../components/layout/BandFrame'
import { FinalCtaBand } from '../../components/sections/FinalCtaBand'
import { CREATOR_PRESETS } from '../../data/features'
import { SITE } from '../../data/site'

const SHORTCUT_ROWS: ReadonlyArray<readonly [string, string, string]> = [
  ['⌘1 / ⌘2 / ⌘3 / ⌘4', 'Switch Studio Stage', 'Jump between Write, Rehearse, Film, and Review'],
  ['⌘↩', 'Start / Stop Prompter', 'Launch or end a live teleprompter session'],
  ['⌥⌘S', 'Toggle Sidebar', 'Show or hide the script library sidebar'],
  ['⌥⌘I', 'Toggle Inspector', 'Show or hide per-script presets, pace, hooks, and tags'],
  ['⌘0', 'Show Studio Window', 'Restore the main Studio window from the menu bar or Dock'],
  ['⌘/', 'Keyboard Shortcuts', 'Open the in-app shortcut cheat sheet'],
  ['⌘K', 'Search & Command Palette', 'Quick-compose, switch scripts, or run Studio commands'],
  ['⇧⌘U', 'Import from URL', 'Extract clean script text or Talking Points cards from a public HTTPS article'],
  ['⇧⌘R', 'Ramble to Script', 'Speak freely and structure a teleprompter draft'],
  ['⇧⌘F', 'Format for Teleprompter', 'Clean up pacing, spacing, and cue formatting'],
  ['⌘E', 'Inline Edit', 'Edit the current line while the prompter is active'],
  ['⌥⌘K', 'Toggle Framing Preview', 'Show or hide the live Continuity Camera / webcam framing preview'],
  ['⌥⌘L', 'Audio Table Read', 'Listen back to your script during rehearsal'],
  ['⇧⌘P', 'Pronunciation Dictionary', 'Add phonetic guides and custom speech aliases'],
  ['⌥⌘V', 'Voiceover Studio', 'Generate offline neural voiceover drafts'],
  ['⇧⌘T', 'Recent Takes', 'Jump straight to your take history and exports'],
]

export const Route = createFileRoute('/docs/')({
  head: () => ({
    meta: [
      { title: `Creator Guide & Documentation — ${SITE.name}` },
      {
        name: 'description',
        content:
          'Creator Guide for Dante for Creators on macOS: 4-stage studio workflow, Smart Follow, offline speech models, creator presets, document imports, Browser Monitor and Director Console, OBS WebSocket v5, keyboard shortcuts, and marker exports.',
      },
      { property: 'og:title', content: `Creator Guide & Documentation — ${SITE.name}` },
      {
        property: 'og:description',
        content:
          'How to set up Dante for Mac: 4-stage studio workflow, Smart Follow, offline speech models, presets, Browser Monitor, OBS, shortcuts, and marker exports.',
      },
      { property: 'og:url', content: `${SITE.origin}/docs` },
    ],
    links: [{ rel: 'canonical', href: `${SITE.origin}/docs` }],
    scripts: [breadcrumbScript([{ name: 'Home', path: '/' }, { name: 'Creator Guide', path: '/docs' }])],
  }),
  component: DocsPage,
})

export function DocsPage() {
  return (
    <>
      <BandFrame variant="plain">
        <div className="subpage-hero">
          <p className="eyebrow">Creator Guide · macOS</p>
          <h1>Everything you need to run a calm studio shoot.</h1>
          <p className="lede">
            Setup guides for onboarding, the 4-stage Studio workflow, Smart Follow
            voice tracking, offline speech models, keyboard shortcuts, local Wi-Fi
            monitoring, OBS automation, and marker exports.
          </p>
        </div>
      </BandFrame>

      <BandFrame>
        <div className="pad prose is-left">
          <h2 id="quick-start">1. Quick Start &amp; Onboarding on Mac</h2>
          <p>
            Download the signed and Apple-notarized universal <code>.dmg</code>{' '}
            from GitHub Releases and drag <strong>Dante</strong> into your{' '}
            <code>/Applications</code> folder. Direct builds update automatically
            with signed in-app updates via{' '}
            <strong>Settings → General → About &amp; Reset</strong>. On first
            launch, a 3-step onboarding walkthrough lets you choose a creator
            format preset, verify Microphone and Speech permissions (or pick
            Classic Auto-Scroll with zero mic access), and run a 10-second live
            Smart Follow preview before your first take.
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

          <h2 id="studio-workflow">2. The 4-Stage Studio Workflow</h2>
          <p>
            Dante organizes every production into four focused stages in the top
            stage bar, paired with a collapsible per-script{' '}
            <strong>Inspector</strong> (<code>⌥⌘I</code>) for presets, target
            WPM, projects, tags, and hook variants:
          </p>
          <ul>
            <li>
              <strong>Write (<code>⌘1</code>):</strong> draft multi-page scripts
              with live Speakability checks, <code>/</code> Studio Snippets,
              Ramble-to-Script (<code>⇧⌘R</code>), and instant undo for deleted
              pages. Deleted scripts remain recoverable in{' '}
              <strong>Recently Deleted</strong> for 30 days.
            </li>
            <li>
              <strong>Rehearse (<code>⌘2</code>):</strong> listen to an offline
              Audio Table Read (<code>⌥⌘L</code>), inspect hard-to-say phrases,
              manage your Pronunciation Dictionary (<code>⇧⌘P</code>), and run
              the 30-second Speaking Pace Calibration.
            </li>
            <li>
              <strong>Film (<code>⌘3</code>):</strong> verify your preflight
              rig, run an opt-in 15-second microphone check, open the opt-in{' '}
              <strong>Framing Preview</strong> (<code>⌥⌘K</code>) to verify
              your Mac camera, USB webcam, or iPhone Continuity Camera with
              Center Crosshair and Rule-of-Thirds guides, confirm whether the
              overlay is hidden from screen sharing, and launch with one primary{' '}
              <strong>Start Prompter</strong> action (<code>⌘↩</code>). You
              can also toggle Framing Preview during reading from any macOS
              overlay (or enable an automatic pre-roll framing check in{' '}
              <strong>Settings → Prompter → Overlay</strong>); the preview
              window stays excluded from screen sharing whenever{' '}
              <strong>Hide from screen sharing</strong> is on and releases the
              camera immediately when closed so OBS and Zoom never contend.
            </li>
            <li>
              <strong>Review (<code>⌘4</code>):</strong> inspect your Take
              Summary, browse Recent Takes, and export markers, captions,
              word-aligned JSON transcripts, and auto-rough-cut timelines.
            </li>
          </ul>

          <h2 id="external-display">3. External Display &amp; Glass Rigs</h2>
          <p>
            In <strong>Settings → Prompter → External Display</strong>, send the
            prompter to a second screen. Choose <strong>Mirror</strong> for
            beam-splitter glass rigs such as the Elgato Prompter — the image is
            flipped horizontally by default, and you can change the mirror axis.
            With Auto next page on, Dante counts down before moving to the next
            page. Configure Smart Text Fit, margins, eye-line guides, and fonts
            under <strong>Settings → Prompter</strong>.
          </p>

          <h2 id="smart-follow">4. Smart Follow &amp; Smart Retake</h2>
          <p>
            Dante aligns spoken words against your script using a streaming
            Smith–Waterman engine. If you pause for emphasis or ad-lib a tangent,
            the overlay waits until you return to the script. If you stumble and
            restart a sentence, <strong>Smart Retake</strong> detects the repeat,
            rewinds the highlight, and logs a retake marker for your editor. If a
            microphone disconnects mid-take, the overlay error banner offers a
            one-click switch to Classic Auto-Scroll without losing your line.
          </p>

          <h2 id="local-ai">5. Offline Speech Models &amp; Synthesis (macOS)</h2>
          <p>
            In <strong>Settings → Voice → Smart Follow</strong>, choose{' '}
            <strong>Apple Speech</strong> for instant setup or{' '}
            <strong>Local Model</strong> to transcribe entirely on your Mac. Manage
            downloads in <strong>Settings → Voice → Speech Models</strong>.
            Recommended models include <strong>Nemotron 3.5 Streaming</strong>{' '}
            (live streaming), <strong>Qwen3-ASR 1.7B</strong> (strong accents and
            many languages), <strong>Canary 180M Flash</strong> (lowest memory),
            and <strong>Parakeet 0.6B</strong> (fast live English). Models
            download once from Hugging Face, are checked against a pinned
            checksum, and then run offline.
          </p>
          <p>
            Models larger than 300 MB need Apple Silicon to keep up in real time.
            On Intel Macs, use Apple Speech or a lightweight model such as Canary
            180M Flash. For offline Audio Table Reads and Voiceover Studio drafts,
            manage verified Kokoro neural voice packs under{' '}
            <strong>Settings → Voice → Speech Synthesis</strong>.
          </p>

          <h2 id="presets">6. Creator Presets, Script Cues &amp; Imports</h2>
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
            <code>[slight smile]</code> or <code>[pause]</code> — and highlight
            vocal emphasis with <code>**bold**</code>. Dante skips bracket cues
            while tracking your voice and includes them as markers in your
            exports. You can also test multiple intros with{' '}
            <strong>Hook Variants</strong>, switch to{' '}
            <strong>Talking Points</strong> bullet cards, or link a local{' '}
            <code>.md</code> / <code>.txt</code> file for two-way editing.
          </p>
          <ul>
            <li>
              Drop or import Markdown (<code>.md</code>), Word (<code>.docx</code>),
              Rich Text (<code>.rtf</code>), Plain Text (<code>.txt</code>),
              PowerPoint (<code>.pptx</code>), or Keynote (<code>.key</code>)
              files directly onto the editor to turn headings or slide presenter
              notes into pages.
            </li>
            <li>
              Use <strong>Import from URL…</strong> (<code>⇧⌘U</code>,{' '}
              <strong>New Script ▾</strong>, <strong>Script Library → Import ▾</strong>,
              or by pasting an <code>https://</code> link into Quick Composer) to
              fetch public blog posts, press releases, and newsletters directly
              on-device without navigation, ad, or cookie-banner noise. Choose{' '}
              <strong>Clean Full Text</strong> (with optional heading-to-page
              splitting) or <strong>Talking Points</strong> bullet cue cards, or
              fall back to one-click manual paste for paywalled or JavaScript-only
              pages.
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

          <h2 id="lan-remote">7. Browser Monitor &amp; Director Console</h2>
          <p>
            Both modes are off by default. Turn on{' '}
            <strong>Settings → Connections → Browser Monitor</strong> to mirror
            your prompter to any phone, tablet, or TV browser on the same Wi-Fi,
            or <strong>Settings → Connections → Director Console</strong> so a
            producer can push live edits, adjust speed, drop markers, and control
            transport from their browser. Open the tokenized URL shown in Settings
            or scan its QR code — no accounts or cloud relay. Traffic is not
            end-to-end encrypted on the local network, so use these modes only on
            trusted private Wi-Fi.
          </p>

          <h2 id="obs">8. OBS Studio WebSocket v5</h2>
          <p>
            In <strong>Settings → Connections → OBS Studio</strong>, connect to
            OBS’s WebSocket server (default port <code>4455</code>). With
            auto-start and auto-stop turned on, Dante starts the prompter when OBS
            starts recording and closes it when OBS stops.
          </p>

          <h2 id="exports">9. Take Summary &amp; Exports</h2>
          <p>
            When a take wraps, the <strong>Review</strong> stage shows duration,
            average WPM, and retakes. Copying the summary adds your target pace,
            words completed, and longest pause. Choose{' '}
            <strong>File → Export Last Take</strong> (or export directly from{' '}
            <strong>Review</strong>) to save:
          </p>
          <ul>
            <li>
              <code>.fcpxml</code> — markers and optional auto-rough-cut silence
              pruning for Final Cut Pro.
            </li>
            <li>
              <code>.edl</code> — markers and rough-cut edits for DaVinci Resolve.
            </li>
            <li>
              <code>.csv</code> — markers for Premiere Pro.
            </li>
            <li>
              <code>.srt</code> &amp; <code>.vtt</code> — word-timed captions
              built from the clean pass, skipping retakes.
            </li>
            <li>
              <code>.json</code> — exact-spelling word-aligned transcripts
              (clean pass, full take, and Premiere Pro Static Transcript) using
              your script casing, punctuation, and Pronunciation Dictionary
              terms.
            </li>
          </ul>
          <p>
            Markers cover retakes, good-take starts, hook variants, page breaks,
            and your bracket stage cues.
          </p>

          <h2 id="gemini-ai">10. Optional AI Copilot, Thumbnail Studio Pro &amp; Publish Approval</h2>
          <p>
            All cloud AI features are <strong>off by default</strong>. Enable
            them in{' '}
            <strong>Settings → Connections → AI Assistant (Gemini)</strong>{' '}
            using either your own Gemini API key (stored device-only in Apple
            Keychain) or the optional zero-retention Hosted Backend Proxy:
          </p>
          <ul>
            <li>
              <strong>Write &amp; Rehearse AI Copilot:</strong> Rewrite for
              spoken cadence, trim to your target duration, generate A/B hook
              variants, add bracket stage cues, and suggest phonetic guides or
              pacing critiques — every edit supports genuine native Undo.
            </li>
            <li>
              <strong>Thumbnail Studio Pro &amp; Anti-Clickbait Titles:</strong>{' '}
              Upload up to 14 personal reference photos or Personas, compose
              non-destructive layers with Apple Vision subject cutouts and
              Text-Behind-Subject depth, evaluate thumbnails across 5 pillars
              with one-click fixes, and generate script-grounded platform
              titles.
            </li>
            <li>
              <strong>Post-Shoot Publish Pack (Review <code>⌘4</code>):</strong>{' '}
              Generate word-timed YouTube chapters (anchored at{' '}
              <code>00:00</code>), descriptions with verified script source
              links, timecode-locked multi-language <code>.srt</code> /{' '}
              <code>.vtt</code> captions, and platform social captions.
            </li>
            <li>
              <strong>Format Conversion, Audits &amp; Approval Dashboard:</strong>{' '}
              Convert takes on-device via AVFoundation + Apple Vision
              auto-reframe (16:9, 9:16 Shorts/Reels/TikTok, 4:5 LinkedIn,
              Podcast M4A), run offline or multimodal Copyright Preflight (with
              mandatory non-legal-advice disclaimer) and 4-pillar Brand
              Consistency audits, lock approved revisions with a SHA-256
              fingerprint, and export a complete Publish Bundle with a
              standalone <code>approval-summary.html</code> dossier.
            </li>
          </ul>

          <h2 id="shortcuts">11. Keyboard Shortcuts (macOS)</h2>
          <p>
            All studio shortcuts are available from the menu bar and via{' '}
            <strong>Help → Keyboard Shortcuts</strong> (<code>⌘/</code>). Configure
            presenter clickers, foot pedals, and global hotkeys in{' '}
            <strong>Settings → Shortcuts &amp; Hardware</strong>.
          </p>
          <div className="table-wrap">
            <table>
              <thead>
                <tr>
                  <th>Shortcut</th>
                  <th>Action</th>
                  <th>Details</th>
                </tr>
              </thead>
              <tbody>
                {SHORTCUT_ROWS.map(([keys, action, detail]) => (
                  <tr key={keys}>
                    <td>
                      <code>{keys}</code>
                    </td>
                    <td>{action}</td>
                    <td>{detail}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>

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
