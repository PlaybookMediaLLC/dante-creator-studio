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
