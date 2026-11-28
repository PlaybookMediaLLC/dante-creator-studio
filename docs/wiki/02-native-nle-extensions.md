# Pillar 02 — Native NLE Extensions (Final Cut Pro, DaVinci Resolve & Premiere Pro)

[← Pillar 01: macOS Studio Recorder](./01-native-macos-studio-recorder.md) · [Deep Wiki Index](./README.md) · [Next: Pillar 03 — Studio Cloud →](./03-studio-cloud-and-remote-producer.md)

---

## 1. Strategic Context & Why This Matters

File-based exports (`.FCPXML`, `.EDL`, `.SRT`, `.CSV`) are essential table stakes, but they still ask the creator or editor to leave their NLE, hunt through `~/Downloads`, import XML/captions, manually match clip paths, and drag markers onto a timeline.

**Native NLE plugins turn Dante into a permanent fixture inside the editor's workspace.** Once an editor gets used to clicking **"Pull Latest Dante Take"** inside DaVinci Resolve, Final Cut Pro, or Premiere Pro—and watching a pre-cut A-roll timeline, synced captions, color-coded B-roll spans, and lower-third graphics materialize on the playhead—switching away from Dante feels unthinkable.

---

## 2. Unified Local Bridge Architecture (`DanteNLEBridge`)

Rather than duplicating rough-cut or caption logic in Swift, Lua, Python, and JavaScript, **Dante macOS acts as the single authoritative local data server** via a lightweight localhost bridge (`127.0.0.1:7580` + App Group shared JSON store).

```mermaid
flowchart LR
    subgraph DanteMac["Dante for Creators (macOS)"]
        STORE["Persistent Take Store\n(TakeTranscriptRecord + Media URIs)"]
        RC["RoughCutBuilder\n(Silence + Retake Solver)"]
        BR["DanteNLEBridge\n• Localhost REST/WS (127.0.0.1:7580)\n• Token-authenticated\n• App Group Shared Store (for FCP Sandbox)"]
        STORE --> RC --> BR
    end

    subgraph NLEs["Native Editor Extensions"]
        FCP["Final Cut Pro\nWorkflow Extension (SwiftUI)\nBundled in Dante.app/Contents/PlugIns"]
        RES["DaVinci Resolve\nCompanion Script / Workflow Plugin\n(Python3 Resolve Scripting API)"]
        PPRO["Adobe Premiere Pro\nUXP Panel Plugin\n(TypeScript + Premiere UXP DOM)"]
    end

    BR <-->|"App Group + Pasteboard / FCPXML Drop"| FCP
    BR <-->|"Localhost JSON API"| RES
    BR <-->|"Localhost JSON API"| PPRO
```

### 2.1 Shared Bridge API Contract (`v1`)

| Endpoint | Method | Payload / Purpose |
| :--- | :--- | :--- |
| `/v1/status` | `GET` | Dante version, active script, live recording state, available takes count. |
| `/v1/takes` | `GET` | List of recent persisted takes (`id`, `scriptTitle`, `recordedAt`, `duration`, `wpm`, `retakeCount`, `linkedMediaPath`). |
| `/v1/takes/:id/rough-cut` | `POST` | Computes clean-pass `[ClipSegment]` given `{ minSilenceSec, prePadMs, postPadMs, keepRetakesDisabled }`. |
| `/v1/takes/:id/captions` | `GET` | Returns formatted `.srt` / `.vtt` or structured word-level cue array (`?maxCharsPerLine=42`). |
| `/v1/takes/:id/markers` | `GET` | Returns typed markers (`goodTakeStart`, `retake`, `pageBreak`, `broll`, `screen`, `title`, `manual`, `roomTone`). |
| `/v1/takes/:id/fcpxml` | `POST` | Generates a ready-to-import `.FCPXML` v1.10 payload with optional media file URI & rough-cut cuts applied. |

**Security Model:**
- Binds strictly to loopback (`127.0.0.1` / `::1`)—never exposed to LAN.
- Requires a per-install bearer token stored in `~/Library/Application Support/Dante for Creators/bridge-token` (`0600` permissions) or shared App Group container (`group.com.playbookinteractivemediallc.app`) so unauthorized browser tabs cannot query scripts (CORS disabled / explicit origin allowlist).

---

## 3. Deep Technical Design per NLE

### 3.1 Final Cut Pro — Native Workflow Extension (macOS App Extension)
- **Packaging:** Built directly as an Xcode App Extension target (`DanteFCPExtension.appex`, `com.apple.FinalCut.WorkflowExtension`) embedded inside `Dante.app/Contents/PlugIns/`—so **both Mac App Store and Direct DMG users get it automatically with zero extra install!**
- **Technology:** Native SwiftUI panel via Apple's `ProExtensionHost` framework sharing `DantePalette`, `TakeExporters`, and `RoughCutBuilder` directly from `Textream/Shared/`.
- **Workflow:**
  1. Creator opens **Window → Extensions → Dante Studio** inside Final Cut Pro.
  2. Picks a recent take from the shared App Group take store.
  3. Toggles options (`Auto-Cut Retakes & Silences`, `Include B-Roll Span Markers`, `Attach Captions (iTT/SRT)`, `Add Lower-Third Titles`).
  4. Clicks **Send to Event / Drag to Timeline** — invokes `host.timeline.sendFCPXML(...)` (or drag-and-drop `com.apple.finalcutpro.xml` pasteboard item) directly into the active FCP Library!
- **Why this wins:** Final Cut Pro is huge among Mac-native YouTubers and Apple creators; shipping a zero-install native SwiftUI Workflow Extension bundled inside `Dante.app` is a massive App Store differentiator.

### 3.2 DaVinci Resolve — Native Python Scripting / Workflow Integration
- **Packaging:** Installed cleanly via a 1-click **"Install DaVinci Resolve Integration"** button in Dante Settings → Integrations (copies signed plugin bundle into `/Library/Application Support/Blackmagic Design/DaVinci Resolve/Workflow Integration Plugins/DanteStudio/` or `Fusion/Scripts/Utility/DanteStudio.py`).
- **Technology:** Resolve's official `DaVinciResolveScript` Python API (`resolve.GetProjectManager().GetCurrentProject()`).
- **Capabilities:**
  1. Queries `/v1/takes` from `DanteNLEBridge`.
  2. Matches or imports the raw media clip into the active Media Pool bin (`mediaPool.ImportMedia([...])`).
  3. Builds a **pre-cut timeline** directly via `mediaPool.CreateTimelineFromClips(...)` / `AppendToTimeline([{ mediaPoolItem, startFrame, endFrame }])` using `RoughCutBuilder`'s clean-pass ranges!
  4. Stamps **color-coded Resolve timeline markers** via `timeline.AddMarker(frameId, color, name, note, duration)`:
     - `Green` → Good Take Start
     - `Red` → Retake / Stumble
     - `Cyan` → `[B-ROLL]` Span (`duration` = spoken span length!)
     - `Purple` → `[SCREEN]` Recording Cue
     - `Blue` → Chapter / Page Break
     - `Yellow` → Manual Studio Marker
  5. Imports clean-pass `.SRT` directly onto Subtitle Track `ST1` (`mediaPool.ImportMedia([srtPath])`).

### 3.3 Adobe Premiere Pro — Modern UXP Panel Plugin
- **Packaging:** Distributed via Adobe Creative Cloud Marketplace (`.ccx`) AND downloadable directly from Dante Settings.
- **Technology:** Adobe's modern **UXP (Unified Extensibility Platform)** in TypeScript + React/Web Components (replacing deprecated CEP), communicating with `127.0.0.1:7580`.
- **Capabilities:**
  1. Displays Dante's take list, WPM/retake summary, and rough-cut time-saved badge right inside a dockable Premiere panel.
  2. **Sync to Active Sequence:** Inspects the currently selected clip/sequence in Premiere, applies the creator's rough-cut razor/ripple edits via Premiere UXP Sequence APIs (or imports generated `.EDL`/`.XML` sequence cleanly).
  3. **Inject Markers & Captions:** Calls `sequence.markers.createMarker(seconds)` with typed Premiere marker colors (`Green`, `Red`, `Cyan`, `Rose`, `Blue`) and imports clean `.SRT` captions onto the active caption track.
  4. **Lower-Third Injection:** Places `.mogrt` / Essential Graphics text templates at `[TITLE:]` and `[STAT:]` timestamps.

---

## 4. Handling Media Relinking & Frame-Rate Accuracy

The #1 bug in NLE plugins is **off-by-one-frame drift** on drop-frame NTSC framerates (`23.976`, `29.97`, `59.94 fps`).
- **Rule:** All internal Dante timestamps stay in double-precision monotonic seconds (`TimeInterval`), and conversion to NLE rational frames (`CMTime` / `FCPXML` rational strings like `1001/24000s` or `100/3000s`) happens inside a single rigorously tested shared converter (`TimecodeRational.swift`) supporting `23.976`, `24`, `25`, `29.97 DF/NDF`, `30`, `50`, `59.94`, and `60 fps`.
- **Auto-Sync Offset:** If the user recorded externally (not via OBS sync or Dante Mac Recorder), the NLE plugin exposes a **1-Click Align to Playhead** button—park the NLE playhead on the first spoken word (or Digital Sync Slate beep), click **Anchor Here**, and every cut, marker, and caption snaps to frame perfection.

---

## 5. Phased Rollout & Success Metrics

| Phase | Deliverable | Effort |
| :--- | :--- | :--- |
| **Phase 2A** | `DanteNLEBridge` local API + `TimecodeRational` + Persistent macOS Take Store (`#22`) | 1–2 weeks |
| **Phase 2B** | **DaVinci Resolve** Python Workflow Integration (huge YouTube creator overlap; fastest API to ship!) | 1–2 weeks |
| **Phase 2C** | **Final Cut Pro** native SwiftUI Workflow Extension bundled inside `Dante.app` | 2 weeks |
| **Phase 2D** | **Adobe Premiere Pro** UXP Panel + Creative Cloud Marketplace listing | 2–3 weeks |

### Key Metrics
- **Plugin Install → First Timeline Import Conversion:** `> 60%` within 7 days.
- **Time Saved per 10-Min Video (Self-Reported / Measured Rough Cut Delta):** `45–120 minutes` saved per video.
- **Retention Lift:** Creators using a native NLE plugin should show `> 2.5×` 90-day retention vs. teleprompter-only users.

---

## 6. Deep Feature Catalog — 30 Features for Native NLE Extensions

### 1. Zero-Export "Pull Latest Dante Take" One-Click Import
- **Description:** Queries `DanteNLEBridge` (`127.0.0.1:7580`) directly from inside Final Cut Pro, DaVinci Resolve, or Premiere Pro to pull the most recent completed take straight onto the active timeline.
- **User Journey:** Creator finishes filming on Mac → switches straight into DaVinci Resolve → clicks **Pull Latest Take** in the Dante panel → timeline populates with clean cuts, captions, and markers in 2 seconds.

### 2. Native Final Cut Pro SwiftUI Workflow Extension
- **Description:** Ships bundled inside `Dante.app/Contents/PlugIns/` (`com.apple.FinalCut.WorkflowExtension`) with zero separate installer, displaying takes, pacing stats, and drag-to-timeline FCPXML items natively in FCP.
- **User Journey:** Final Cut Pro user opens **Window → Extensions → Dante Studio** → browses takes by script → drags Take 2 directly into their FCP Event browser.

### 3. Native DaVinci Resolve Workflow Integration Panel
- **Description:** Installs a native Resolve Workflow Integration panel built on the `DaVinciResolveScript` API that creates timelines, appends clean-pass clip slices, stamps colored markers, and loads subtitles automatically.
- **User Journey:** Resolve editor opens **Workspace → Workflow Integrations → Dante Studio** → selects the filmed raw clip in the Media Pool → clicks **Build Rough Cut** → Resolve constructs the entire clean A-roll timeline live.

### 4. Modern Adobe Premiere Pro UXP Panel Plugin
- **Description:** Dockable TypeScript UXP panel distributed via Creative Cloud Marketplace that injects rough cuts, typed markers, caption tracks, and Essential Graphics lower-thirds directly into Premiere sequences.
- **User Journey:** Premiere editor docks the Dante panel beside the Program Monitor → selects their A-roll sequence → clicks **Apply Dante Rough Cut & Markers** → sequence updates non-destructively in seconds.

### 5. Playhead-Anchored 1-Click Sync ("Anchor to First Word")
- **Description:** Lets editors park their NLE playhead on the first spoken word or sync-slate beep and click **Anchor Here**, recalculating every cut, caption, and marker to exact frame alignment.
- **User Journey:** Editor imports footage from a Sony FX3 that started recording 8.4 seconds before Dante → parks playhead on the slate clap → clicks **Anchor Playhead** → all 140 subtitle cues and 12 B-roll markers snap to exact frame sync.

### 6. Non-Destructive Disabled-Clip Retake Lanes
- **Description:** Places discarded Smart Retake attempts on an upper disabled video lane (`V2`, muted/disabled) instead of deleting them, letting editors toggle an alternate vocal delivery back on with one keystroke.
- **User Journey:** Editor reviews the auto-rough-cut in Final Cut Pro → wonders if Take 1 of sentence 6 had better energy → presses `V` to re-enable the disabled Take 1 clip sitting directly above the cut.

### 7. Color-Coded NLE Marker Taxonomy Mapping
- **Description:** Automatically translates Dante's typed markers (`Good Take`, `Retake`, `B-Roll`, `Screen`, `Chapter`, `Sponsor`, `Room Tone`, `Manual`) into each NLE's native color palette and filterable marker keywords.
- **User Journey:** Editor opens Resolve's Marker Index → filters by **Cyan (`B-Roll`)** → jumps straight to all 9 B-roll insertion timestamps without reading a separate Google Doc.

### 8. B-Roll Duration Span Markers (Not Just Point Markers)
- **Description:** Calculates the exact spoken duration of every `[B-ROLL: ...]` sentence/paragraph and stamps **range/duration markers** in FCP, Resolve, and Premiere showing exactly how long each cutaway should last.
- **User Journey:** Editor sees a 6.4-second Cyan span marker labeled `B-ROLL: Close-up of lens` on the timeline → drops a 6.4-second clip directly into the marked span with zero guessing.

### 9. Automatic Subtitle Track Injection (`ST1` / iTT / Premiere Captions)
- **Description:** Imports Dante's clean-pass captions directly onto the NLE's native subtitle track (`ST1` in Resolve, Caption Role in FCP, Graphics Caption Track in Premiere) with configurable max characters per line.
- **User Journey:** Editor checks **Include Clean Captions (38 chars/line)** in the Dante plugin → Resolve creates Subtitle Track `ST1` pre-populated with 100% accurately spelled captions matching the rough cut.

### 10. Automatic Lower-Third & Callout Title Generator Injection
- **Description:** Converts `[TITLE: Name — Role]` and `[STAT: 3.4× Faster]` script cues into positioned native NLE Title / Fusion Title / `.mogrt` Essential Graphics clips at the exact spoken frame.
- **User Journey:** Creator scripts `[STAT: 92% Faster Rough Cuts]` → editor runs the Dante NLE plugin → a styled text graphic clip automatically lands on Track `V3` right as the creator says *"92% faster"*.

### 11. Interactive Script-to-Timeline Bidirectional Scrubber
- **Description:** Displays the spoken script right inside the NLE extension panel; clicking any word in the script jumps the NLE playhead directly to that exact frame!
- **User Journey:** Editor wants to re-check the sponsor transition → searches `"NordVPN"` inside the Dante panel → clicks the word → Resolve's playhead teleports straight to `04:18:12`.

### 12. Drop-Frame & Rational Frame-Rate Precision Engine
- **Description:** Automatically detects the active NLE timeline's exact frame rate (`23.976`, `24`, `25`, `29.97 DF/NDF`, `30`, `50`, `59.94`, `60 fps`) and converts all cuts and captions via exact rational math with zero drift.
- **User Journey:** Broadcast editor works in a `29.97 Drop-Frame` Premiere sequence → Dante plugin reads sequence settings automatically → captions stay frame-locked even at minute 58.

### 13. Live Rough-Cut Tightness Preview Inside the NLE Panel
- **Description:** Exposes silence-cut threshold (`0.6s – 2.5s`) and breath-padding sliders (`80ms – 250ms`) directly inside the NLE panel so editors tune pacing style (snappy Shorts vs. relaxed Podcast) before generating cuts.
- **User Journey:** Editor switches preset from **YouTube Natural (`1.3s` silence / `160ms` pad)** to **Shorts Rapid (`0.6s` silence / `80ms` pad)** → regenerates a punchy jump-cut sequence in one click.

### 14. Auto-Generated Chapter Markers for YouTube & Podcast Export
- **Description:** Stamps native Chapter Markers (`FCP Chapter Marker`, `Premiere Chapter Marker`, `Resolve Blue Marker`) at every `# Section Heading` adjusted automatically for rough-cut timecode compression.
- **User Journey:** Editor builds rough cut in Final Cut Pro → exports master video → copies exact rough-cut-adjusted YouTube chapter timestamps directly from the Dante plugin panel.

### 15. One-Click Multi-Cam Angle Marker Sync
- **Description:** Maps `[CAM B]` / `[CLOSE-UP]` script cues or live switcher events onto NLE Multicam Clip angle cuts automatically.
- **User Journey:** Two-camera YouTube creator writes `[CAM B]` on punchlines → editor applies Dante's plugin to their Resolve Multicam timeline → Cam B angle cuts appear automatically at every marked beat.

### 16. Automatic Audio Clip Gain & Room-Tone Clip Binning
- **Description:** Isolates the captured `5s Room Tone` marker (`#57`) into a labeled subclip inside the NLE Media Pool so the sound editor can drag it under jump cuts or sample it for Voice Isolation / iZotope RX.
- **User Journey:** Editor opens Resolve's `Dante Assets` bin → immediately finds `RoomTone_05s` already subclipped and ready for noise profiling.

### 17. A/B Hook Variant Compound Clips / Timelines
- **Description:** Imports filmed `Hook A`, `Hook B`, and `Hook C` variants (`#32`) as stacked compound clips or 3 selectable sequence variants sharing the exact same rough-cut main body.
- **User Journey:** Editor finishes color grading the main video → duplicates the sequence with Hook A, Hook B, and Hook C swapped cleanly at the head in 10 seconds for YouTube A/B testing.

### 18. Automatic Vertical Shorts Sub-Timelines Inside the Same Project
- **Description:** Creates dedicated `1080×1920` vertical sub-timelines in Resolve/FCP/Premiere for every flagged `Drop Marker` highlight clip (`#58`) alongside the main 16:9 timeline.
- **User Journey:** After pulling the main 16:9 YouTube rough cut, editor clicks **Generate 3 Vertical Clips** → Resolve spawns `Short_01`, `Short_02`, and `Short_03` timelines pre-cut and pre-captioned.

### 19. Live Recording Monitor Inside the NLE ("Studio Control Booth")
- **Description:** Shows a live read-only status strip inside the NLE panel whenever Dante macOS is actively filming on the same machine or LAN, automatically popping up **"New Take Ready to Pull"** the second recording stops.
- **User Journey:** Producer/editor sits in the control booth with Resolve open → talent finishes Take 4 in the studio → panel chimes **"Take 4 Ready (3:18 · 154 WPM)"** → editor starts cutting 5 seconds later.

### 20. Auto-Link Media by Filename, Creation Timestamp, or Audio Slate
- **Description:** Intelligently pairs a Dante take with raw camera clips already imported into the NLE Media Pool using matching creation time (`±30s`), OBS output filename, or sync-slate audio peak detection.
- **User Journey:** Editor dumps an SD card into Premiere's `A-Roll` bin → opens Dante panel → plugin highlights **"Matched `C0042.MP4` (99% confidence via timestamp)"** → editor clicks Confirm.

### 21. Custom NLE Preset Profiles per Client / Channel
- **Description:** Saves per-client NLE import settings (marker color map, caption font/template, silence aggressiveness, target tracks `V1/V2/A1`, lower-third `.mogrt` path) so agency editors switch clients in one click.
- **User Journey:** Agency editor switches from **Client A (Minimal Tech)** to **Client B (Fast Shorts)** in the Dante panel → Resolve automatically applies Client B's caption style, track layout, and tighter silence threshold.

### 22. Interactive Retake & Stumble Review List
- **Description:** Lists every Smart Retake event with before/after transcript preview inside the NLE panel so editors can verify each automated cut in 30 seconds instead of watching the full timeline.
- **User Journey:** Editor opens the **6 Retakes Cut** checklist → clicks each item to jump the playhead 2 seconds before the splice → confirms all 6 cuts sound natural in under a minute.

### 23. Script-Driven Keyword Tagging & Smart Bin Organization
- **Description:** Automatically tags imported clips and subclips in FCP/Resolve with script keywords (`Hook`, `Sponsor`, `Tutorial`, `CTA`, script folder name) so Smart Collections organize footage automatically.
- **User Journey:** Editor searches `Sponsor` in Final Cut Pro's Smart Collections → every sponsor segment across 12 episodes appears instantly for agency compliance review.

### 24. Safe Rollback / Undo Snapshot Before Applying Cuts
- **Description:** Automatically duplicates the active sequence as `<Sequence>_PreDante_Backup` before applying destructive razor/ripple edits in Premiere or Resolve.
- **User Journey:** Editor experiments with aggressive `0.5s` silence trimming → decides they prefer the original pacing → reverts cleanly to the auto-saved backup sequence in one click.

### 25. Offline JSON / Handoff Pack Loader for Remote Freelance Editors
- **Description:** Lets remote freelance editors who do *not* have Dante running locally load a received `Shoot-Pack.zip` or Studio Cloud URL directly into the Resolve/Premiere/FCP plugin!
- **User Journey:** YouTuber sends `Shoot-Pack.zip` via Slack to their editor in another country → editor drops the `.zip` into the Dante Resolve plugin → gets the exact same 1-click rough cut, markers, and captions.

### 26. Spoken Word Search Across All Project Takes
- **Description:** Indexes every word across every Dante take in the current project so editors can search any phrase (*"where did they mention battery life?"*) and jump straight to the exact clip and frame.
- **User Journey:** Editor needs a 5-second soundbite about battery life from a 3-hour shoot → types `"battery"` in the Dante NLE panel → clicks the top match → playhead lands on the exact sentence across 18 clips.

### 27. Filler-Word Highlight & Optional Auto-Cut Markers
- **Description:** Surfaces `um`, `uh`, and `like` detections (`#54`) as filterable orange markers inside the NLE panel with a toggle to either flag them for review or auto-cut cleanly isolated fillers.
- **User Journey:** Podcast video editor toggles **Flag Filler Words** → reviews 11 orange markers in Premiere → trims the 7 awkward `"um"` pauses in 40 seconds while keeping the natural ones.

### 28. Round-Trip Export of Final Edited Captions Back to Dante
- **Description:** After the editor trims or rearranges scenes in the NLE, pulls the final sequence caption timings back into Dante to refresh YouTube Chapters (`#37`) and Multi-Language `.SRT` translations (`#63`).
- **User Journey:** Editor cuts a 2-minute section out of the middle of a Resolve timeline → clicks **Sync Final Timings to Dante** → YouTube Chapters and Spanish/French `.SRT` files update to match the final edited master!

### 29. Localhost Security Token & One-Click Bridge Pairing
- **Description:** Uses the shared App Group container for the bundled Final Cut Pro Workflow Extension, and a one-time 6-digit localhost pairing handshake (persisted inside the plugin's own sandbox storage) for DaVinci Resolve and Adobe Premiere Pro UXP so untrusted browser tabs can never access the bridge.
- **User Journey:** Editor launches Premiere or Resolve for the first time → enters the 6-digit pairing code shown in Dante Settings → plugin stores its scoped token and shows `● Connected to Dante Studio` automatically on every future launch.

### 30. Diagnostic Health Check & Self-Updating Plugin Installer
- **Description:** Built-in Diagnostics view inside Dante Settings → NLE Integrations verifying installed plugin versions, NLE compatibility, Scripting API permissions, and offering 1-click updates whenever Dante updates.
- **User Journey:** Creator upgrades to DaVinci Resolve 20 → opens Dante Settings → sees `Resolve Plugin Update Available (v2.2)` → clicks **Update** → plugin refreshes cleanly in 3 seconds.
