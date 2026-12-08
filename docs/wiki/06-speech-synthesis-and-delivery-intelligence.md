# Pillar 06 — On-Device Speech Synthesis, Rehearsal Studio & Delivery Intelligence

[← Pillar 05: Distribution, Platform Expansion & Monetization](./05-distribution-platform-expansion-monetization.md) · [Deep Wiki Index](./README.md) · [ADR-014](../adr/ADR-014-fluidaudio-kokoro-tts.md) · [ADR-015](../adr/ADR-015-broader-fluidaudio-evaluation.md)

---

## 1. Strategic Context & Product Thesis

> **Core Thesis:** A teleprompter already knows the creator's **intended script** and **live spoken performance**. Adding **100% on-device neural speech synthesis** closes the entire spoken-performance loop—**Plan → Hear → Rehearse → Shoot → Master → Hand Off**—while preserving Dante's non-negotiable guarantees: zero cloud audio upload, zero subscriptions required for core local workflows, zero copyleft contamination, and strict recording priority.

Before Pillar 06, creators had to read scripts silently, guess runtimes from coarse WPM multipliers, discover awkward phrasing only *after* setting up lights and cameras, and rely on cloud TTS websites for scratch tracks, B-roll voiceovers, and audio descriptions. Pillar 06 turns Dante for Creators into a complete **Local-First Audio & Delivery Studio** across macOS, iOS, and iPadOS:

- **Hear Before You Shoot (`#45`, `#96`, `#97`):** Synchronized **Audio Table Read** (`⌥⌘L` Play/Pause, `⇧⌥⌘L` Stop) with target-WPM pace calibration (`90–240 WPM`), 100% offline Apple on-device neural voices (`.premium > .enhanced > default`) plus optional local Kokoro upgrade on Apple Silicon, live word-level highlighting across Rehearse & Write, markup stripping (`[stage cues]`, `**bold**`, `# Headings`, plus active Hook Variant), and a dedicated **Pronunciation Dictionary** (`⇧⌘P`) catches clunky phrasing, brand/acronym pitfalls (`DaVinci Resolve`, `Node.js`, `Kubernetes`), and pacing bottlenecks in seconds.
- **Rehearse Without Camera Friction (`#98`, `#99`, `#102`):** Turn-based **Rehearsal Studio** (`⇧⌘R`) and **Multi-Speaker / Interview Q&A Simulation** let creators practice solo lines or co-host banter with objective, non-normative delivery metrics and statistically sound **Personal Delivery Profiles** (log-pace Student-*t* and split-conformal 80% prediction intervals).
- **Produce & Hand Off Studio-Grade Audio (`#100`, `#103`, `#104`, `#105`):** **Voiceover Studio** (`⌥⌘V`), **Batch Synthesis Queues**, **ZIP64 Export**, and **Audio-First NLE Handoff** generate BS.1770-4 mastered 48 kHz `.wav` and priming-compensated `.m4a` tracks, per-speaker stems, `[AD:]` Audio Description tracks, CJK/RTL-safe `.srt`/`.vtt` captions, shot lists, `.transcript.json`, and DTD-valid FCPXML v1.10 timelines.

---

## 2. End-to-End Creator Journeys

| Persona | Workflow Today (Without Pillar 06) | Workflow With Pillar 06 (100% On-Device) | Issues & Pillars |
| :--- | :--- | :--- | :--- |
| **Solo YouTuber / Tech Reviewer** | Guesses script length (`150 WPM`), mispronounces brand terms on camera, re-shoots 4 takes, and cuts B-roll blind. | Runs **Table Read (`⌥⌘L`)** at the script's target WPM in **Rehearse (`⌘2`)** or the compact **Write (`⌘1`)** dock, fixes tech pronunciations (`⇧⌘P`), checks **Audio-Informed Runtime Bar** & personal 80% forecast, rehearses tricky intro (`⇧⌘R`), then shoots with `#78` **Timed Scroll**. | `#45`, `#96`, `#97`, `#98`, `#99`, `#78`, Pillar 01 |
| **Podcast Co-Host / Interview Guest** | Practices alone against silent blanks or begs a friend to read questions off a doc. | Imports prepared Markdown/JSON questions or writes `HOST:` / `GUEST:` script, assigns curated stock voices, practices in **Practice-My-Lines** or **Q&A Simulation** with strict `AudioInputGate` isolation. | `#46`, `#98`, `#102` |
| **Audio-First Tutorial & Demo Creator** | Uploads script to a cloud AI voice service, downloads compressed MP3, manually fixes 44 ms AAC drift, and rebuilds markers in FCP/Resolve. | Renders segmented offline voiceover in **Voiceover Studio (`⌥⌘V`)** (reusing unchanged sentence blobs on edit), masters to `-16 LUFS` / `-1.0 dBTP`, and drops lossless 48 kHz `.wav` + DTD-valid `.fcpxml` + B-roll shot list straight into Final Cut Pro or DaVinci Resolve. | `#33`, `#35`, `#36`, `#59`, `#100`, `#105`, Pillar 02 |
| **Multilingual & Accessible Creator** | Manually strips spaces from broken CJK captions and has no clean Audio Description workflow. | Assigns per-script locale (`script.localeIdentifier ?? globalSpeechLocale`), exports CJK 2-column / Korean-spaced / RTL bidi-isolated captions, and generates dedicated `[AD:]` stems on FCPXML lane `-2`. | `#43`, `#63`, `#103`, `#105` |
| **High-Volume Batch Creator / Agency** | Renders scripts one by one with manual renaming and fragile filenames. | Builds one unified **`ScriptQueue`** to shoot (`#31`), queue crash-safe offline batch synthesis (`#104`), package >4 GiB outputs via streaming **ZIP64**, or review scripts hands-free. | `#31`, `#40`, `#66`, `#104`, Pillar 03 |

---

## 3. Three-Tier Architecture & Dependency Graph

Pillar 06 preserves strict separation between Dante's pure-Foundation shared core, its leaf Core ML synthesis package, and app-layer coordinators so `benchmarks/speech-tracking` remains lightweight and macOS/iOS App Store builds never double-link frameworks.

```mermaid
flowchart TB
    subgraph T1["Tier 1 · Textream/Shared/ (Pure Foundation · Zero Audio/ML Imports)"]
        SL["ScriptLibrary + DanteScript\n(localeIdentifier · folderID · speakerVoiceAssignments)"]
        SQ["ScriptQueue + ScriptQueuePersistence"]
        SC["StageCueMetadata + StageCueParser\n(.insertSilence vs .overlaySpan vs .nonTimed)"]
        PD["PronunciationDictionary (#97)"]
        SP["SpeakerScriptParser (HOST/GUEST/[AD:])"]
        AM["AudioInformedScriptMetrics + SpeakabilityAnalyzer"]
        DP["DeliveryProfile (Log-Pace Student-t / Conformal 80% PI)"]
        TS["TimedScrollSchedule (#78)"]
        TE["TakeExporters (VideoTimebase · FCPXML v1.10 · DF EDL · CSV · CJK/RTL SRT/VTT · TranscriptJSON)"]
    end

    subgraph T2["Tier 2 · Textream/Vendor/DanteSynthesisKit/ (SwiftPM Leaf · App Targets Only)"]
        ENG["SpeechSynthesisEngine Protocol\n(FluidAudioSpeechEngine · AppleSpeechEngine)"]
        FA["PlaybookMediaLLC/FluidAudio\n(dante-clean-tts · Zero GPL LuxTTS · offlineOnly)"]
        CAP["SpeechSynthesisCapabilityRegistry + SpeechVoiceCatalog\n(28 Curated Apache-2.0 Stock Voices · Zero Cloning)"]
        ARB["SpeechResourceArbiter + AudioInputGate"]
        CAT["SynthesisModelCatalog + SynthesisStorageController + SynthesisModelManager"]
        DSP["VoiceoverDSP (Continuous SRC · BS.1770-4 LUFS · Annex 2 4x True-Peak · WAV/RF64 · M4A)"]
        ZIP["Zip64ArchiveWriter (Streaming 64 KB · APPNOTE §4.3.9.2)"]
    end

    subgraph T3["Tier 3 · Textream/SharedSynthesis/ (Cross-Platform macOS + iOS App Layer)"]
        RT["AudioRoutingCoordinator + AudioRoutePolicy + RecordingCueScheduler (#101a)"]
        PL["SpeechSynthesisPlanner (#97)"]
        TR["NarrationTimeline + NarrationAudioPlayer + TableReadController (#96)"]
        RH["RehearsalCoordinator + RehearsalMetricsAnalyzer + RehearsalSessionStore (#98)"]
        MS["MultiSpeakerRehearsalEngine + FreeformSpeechTranscriber (#102)"]
        VO["NarrationAssetStore (Mark-and-Sweep GC) + VoiceoverExporter + VoiceoverStudioView (#100/#105)"]
        LC["LocalizedNarrationCoordinator (#103)"]
        BQ["SynthesisJobQueue + ListeningPlaylistController (#104)"]
    end

    FA --> ENG
    ENG --> TR
    ENG --> VO
    CAT --> ENG
    CAP --> ENG
    ARB --> RT
    ARB --> BQ
    DSP --> VO
    ZIP --> VO
    ZIP --> BQ
    SC --> PL
    PD --> PL
    PL --> TR
    PL --> VO
    SL --> AM
    SL --> LC
    LC --> TR
    LC --> VO
    DP --> TS
    SP --> MS
    SP --> VO
    TE --> VO
    RT --> TR
    RT --> RH
    RT --> MS
    RT --> BQ
```

### Issue & Pillar Cross-Reference Map

- **Pillar 06 Epic & Child Issues:** `#93` (Epic), `#94` (Engine & Capability Policy), `#95` (Offline Model Packs & Storage), `#96` (Table Read & Highlight Sync), `#97` (Pronunciation Dictionary & Planner), `#98` (Rehearsal Studio), `#99` (Audio-Informed Runtime & Delivery Profile), `#100` (Voiceover Studio & Mastering), `#101` (Audio Routing Safety & Producer Cues), `#102` (Multi-Speaker & Interview Q&A), `#103` (Multilingual Narration & CJK/RTL Captions), `#104` (Batch Queue, ZIP64 & Listening Playlists), `#105` (Audio-First NLE Handoff & Audio Descriptions), `#106` (Broader FluidAudio Evaluation, ADR-002 & Pillar 06 Wiki).
- **Extended Engineering Backlog Issues:** `#29` (Speakability), `#31` (Batch Shoot Queue), `#32` (Hook Variants), `#33` (NLE Markers), `#35` (Shot List), `#36` (Editor Handoff Pack), `#38` (WPM Calibration), `#39` (ASR Aliases), `#40` (Article Import), `#41` (Section Runtime Bar), `#43` (Locale Variants), `#45` (Audio Monitoring), `#46` (Speaker Roles), `#53` (Stage Cue Countdown), `#54` (Opt-In Delivery Telemetry), `#59` (`.transcript.json`), `#63` (Translated Subtitles), `#66` (Audio Export & Chapters), `#67` (Post-Take Pacing Audit), `#78` (Timed Scroll), `#86` (Accessibility).
- **Cross-Pillar Synergies:** Feeds **Pillar 01** (linked studio capture + voiceover tracks), **Pillar 02** (FCPXML v1.10 / Resolve / Premiere native ingestion), **Pillar 03** (team role voiceovers & review), **Pillar 04** (pacing + personal delivery curve overlays), and **Pillar 05** (Pro/Studio value ladder & accessibility differentiation).

---

## 4. Pinned Hardware, OS, Model & Language Matrix

Every row below explicitly marks its real engineering maturity status:
- **Implemented:** Code, unit tests, and CI verification shipped in Phases 0–D.
- **Validated:** Verified end-to-end on target physical Apple hardware soak (`100/100` passes, RTF/TTFA/RSS measured).
- **Proposed / Gated:** Explicitly disabled or blocked pending legal clearance, physical-device soak graduation, or a dedicated future issue.

### 4.1 Platform & Runtime Support Matrix

| Platform / Hardware | Build Target | Kokoro v3 Core ML Runtime | Default Fallback | Status |
| :--- | :--- | :--- | :--- | :---: |
| **macOS 15.0–26.x Apple Silicon (`arm64`)** *(excl. 26.4–26.5 BNNS crash window)* | Universal (`Textream` / `TextreamAppStore`) | Opt-in `en-v3-gpu` (~425 MB, `.aneTailGpu`, `foldedGenerator: false`); `.enV3CPUBase` (~149 MB) if `< 12 GB` RAM + large local ASR | Explicit `AppleSpeechEngine` when pack absent or OS-gated | **Implemented** *(Hardware soak graduation tracked via `go run run.go -check hardware`; fails closed until physical soak runner executes)* |
| **macOS 27.0+ Apple Silicon (`arm64`)** | Universal (`Textream` / `TextreamAppStore`) | Opt-in `en-v3-cpu-base` (~149 MB, `.aneTailCpu`) | Explicit `AppleSpeechEngine` | **Implemented** *(Pending OS 27 physical soak)* |
| **macOS 26.4–26.5 (libBNNS regression window)** | Universal | **Blocked (Fail-Closed)** | Explicit `AppleSpeechEngine` | **Implemented** |
| **macOS Intel (`x86_64`)** | Universal (`Textream`) | **Disabled** (Apple Silicon ANE only) | Explicit `AppleSpeechEngine` | **Implemented & CI-Compiled** |
| **iOS / iPadOS 26.0+ (`>= 6 GB` RAM, allowlisted hardware)** | `TextreamiOS` | Opt-in `en-v3-cpu-base` (~149 MB) once device model graduates 100-pass physical soak | Explicit `AppleSpeechEngine` | **Proposed / Gated** *(Fail-closed allowlist implemented; physical device soak required before enabling models)* |
| **iOS `< 6 GB` RAM, iOS 26.4–26.6 ANE window, iOS Simulator** | `TextreamiOS` | **Blocked (Fail-Closed)** | Explicit `AppleSpeechEngine` | **Implemented & CI-Verified** |

### 4.2 Language & Lexicon Rollout Matrix (`#103`)

| Wave | Locale(s) | Kokoro Pack Status | Disclosure / Routing Policy | Status |
| :---: | :--- | :--- | :--- | :---: |
| **Wave 1** | `en-US` (and `en-GB` timbre) | Curated 28 Apache-2.0 stock voices (`af_*`/`am_*`/`bf_*`/`bm_*`); `en-GB` voices honestly disclosed as British timbre + `en-US` G2P | Active default; per-script `localeIdentifier` never mutates global setting | **Implemented** |
| **Wave 2** | `es-ES` (Castilian), `fr-FR` | **Legally Gated OFF** (`gatedLegalClearance`) until espeak-ng GPL-3.0 / Wiktionary CC-BY-SA lexicons are replaced or cleared | Routes explicitly to `AppleSpeechEngine`; regional `es-419`/`es-MX` never silently substituted with Castilian | **Proposed / Gated** |
| **Wave 3** | `ja-JP`, `zh-CN` | **Hardware & Notice Gated OFF** (`gatedHardwareSoak`) pending NINJAL BSD-3 attribution, native listening audit, and physical soak | Code-switching guard splits Hanzi/Japanese vs. Latin ASCII spans; CJK 2-column & Korean-spaced captions already active | **Proposed / Gated** *(Parser & caption rules Implemented; Kokoro packs Gated)* |
| **Other Locales** | All other BCP-47 locales (e.g., `de-DE`, `ko-KR`, `ar-SA`, `est-EE`) | Exact primary subtag check → `fallbackToAppleSpeech` | Explicit `AppleSpeechEngine` fallback + RTL bidi isolate & Korean spacing support | **Implemented** |

---

## 5. Local-First Available vs. Future Cloud / Analytics Boundary

Dante's core value proposition is **zero cloud lock-in and zero unconsented network transmission**.

| Capability Area | Local-First On-Device (Available in Pillar 06) | Future Opt-In Cloud / Analytics Boundary (Pillars 03 & 04) |
| :--- | :--- | :--- |
| **Speech Synthesis & Model Packs** | 100% offline inference after explicit user-initiated pack download (SHA-256 verified, `offlineOnly: true`, excluded from iCloud Backup). | Never uploads user scripts or synthesized voice audio to third-party TTS clouds. |
| **Pronunciation Dictionary & Script Metadata** | Local JSON persistence for `PronunciationDictionary`; `ScriptSyncEngine` syncs `DanteScript` metadata (`folderID`, `localeIdentifier`, `speakerVoiceAssignments`) via local storage or Apple CloudKit private DB in App Store builds. | Team-shared glossaries and brand pronunciation packs in **Dante Studio Cloud** (Pillar 03, explicit team workspace opt-in). |
| **Rehearsal & Personal Delivery Profile** | Strictly local under `Application Support/Dante for Creators/Rehearsals/` with per-session & bulk delete, cascade-deleted with script. | Optional opt-in correlation against creator's own YouTube retention curves in **Pillar 04** (never shared cross-user). |
| **Voiceover Mastering & NLE Handoff** | Local `Accelerate/vDSP` BS.1770-4 mastering, WAV/RF64/M4A, ZIP64, captions, and FCPXML v1.10 directly to local disk. | Direct Frame.io / Studio Cloud review links in **Pillar 03** (explicit publish action only). |
| **Telemetry & App Privacy Label** | **Data Not Collected** (zero analytics SDKs, zero tracking, zero accounts). | Any future diagnostic or retention integration must remain strictly opt-in and update `PrivacyInfo.xcprivacy` transparently. |

---

## 6. Release Gates: Offline, Audio Safety, Licensing & Accessibility

Every release shipping Pillar 06 capabilities must pass four hard automated and manual gates:

1. **Copyleft & Voice-Cloning Hygiene Gate:**
   - `scripts/verify_bundle_compliance.py` and `scripts/verify_synthesis_catalog_sync.py` run on every CI build and release archive, failing closed if any `LuxTtsG2pResources`, `LuxTTS`, `espeak`, or GPL/AGPL/LGPL/CC-BY-SA artifact enters any `.app` or `.ipa` bundle.
   - Zero voice-cloning APIs or custom-speaker-embedding weights; strictly curated Apache-2.0 stock voices with mandatory synthetic provenance manifests (`manifest.json` + `.transcript.json`).
2. **Offline Determinism & Sandbox Storage Gate:**
   - All Kokoro downloads are explicitly user-triggered, SHA-256 verified before atomic staging swap, stored under `Application Support/Dante for Creators/SynthesisModels/` (`isExcludedFromBackup = true`, iOS `.completeFileProtectionUntilFirstUserAuthentication`), and executed with `offlineOnly: true`.
   - `UIBackgroundModes: [audio]` remains **undeclared** on iOS until audible lock-screen playlist playback UI is surfaced to users (App Store Guideline 2.5.4); batch synthesis NEVER plays silent audio or runs unattended background ANE inference.
3. **Fail-Closed Audio Isolation Gate (`#101a` / `#101b`):**
   - `SpeechResourceArbiter` preempts and proactively unloads synthesis whenever camera recording or live ASR starts.
   - `AudioInputGate` stays atomically closed during counterpart/reference playback and across dynamic `.dataPlayedBack` hardware acoustic tail drain.
   - Live private cues remain disabled by default, require secondary physical routing + 3-state OBS desktop-audio safety on macOS, and halt immediately on route change, headphone disconnect, or app backgrounding.
   - Raw human recorded audio tracks remain strictly immutable; synthetic tracks in FCPXML (`lane="-1"`, `dialogue.synthetic-final`) and Audio Descriptions (`lane="-2"`, `dialogue.audio-description`) require explicit opt-in (`userApprovedSyntheticNLETrack = false` by default).
4. **Accessibility & Inclusive Design Gate (`#86`, `#45`):**
   - Full VoiceOver and keyboard-only operability across Table Read (`⌥⌘L` Play/Pause, `⇧⌥⌘L` Stop), Pronunciations (`⇧⌘P`), Rehearsal Studio (`⇧⌘R`), and Voiceover Studio (`⌥⌘V`) without relying on visual waveforms; VoiceOver announcements post only after playback halts so speech never talks over neural playback.
   - Minimum 44×44 pt touch targets, `ViewThatFits` Dynamic Type reflow, `accessibilityReduceMotion` guards, non-italic stage-cue pills compatible with `OpenDyslexic3-Regular.ttf`, non-color underline emphasis alongside highlight fills, and WCAG AA speaker palettes (`>= 6.5:1` contrast across Light/Dark/Increased Contrast).

---

## 7. Privacy-Preserving On-Device Measurement Plan

To measure whether Pillar 06 genuinely improves creator workflows **without** compromising Dante's **App Privacy: Data Not Collected** label:

- **100% On-Device Opt-In Counters & Diagnostics:** Any longitudinal metrics—including **time from script to usable take**, **time spent rehearsing vs. recording**, **pronunciation corrections**, **audio generation real-time factor (RTF)**, **segment cache hit rate**, **export success rate**, **personal delivery forecast MAE / MAPE / empirical 80% prediction-interval coverage**, and **retake count per script**—are computed and stored **strictly on the user's device**, inspectable and deletable with one click in Settings.
- **No Silent Telemetry Uploads:** Zero background analytics beacons, zero third-party SDKs, and zero account requirements. Optional future bug reports or benchmark shares require explicit user export of a sanitized JSON summary.
- **Statistical & Causal Discipline (Confounder Caveats):**
  - Observed reductions in retakes or changes in WPM are **correlational workflow indicators**, not causal proof of audience retention or video quality—topic difficulty, camera comfort, lighting/rig changes, and script edits all confound performance across takes.
  - Coaching UI strictly uses neutral, non-normative framing (`Recognized Script Match`, `Pace Shift / Slower Segment`, `Dynamic Range (dB)`), explicitly warning that ASR errors on technical/accented words do not indicate speaker error and that synthetic stock voices are timing references rather than vocal-quality standards.

---

## 8. Deep Feature Catalog — Pillar 06 Capabilities (Phases A–D)

| # | Capability | Surface / Module | Maturity Status |
| :---: | :--- | :--- | :---: |
| **1** | **Three-Tier `DanteSynthesisKit` Architecture & `SpeechSynthesisEngine` Protocol** | `DanteSynthesisKit/Core/SpeechSynthesisTypes.swift` | **Implemented** (`#94`) |
| **2** | **Fail-Closed `SpeechSynthesisCapabilityRegistry` & OS/RAM Route Profiles** | `DanteSynthesisKit/Core/SpeechSynthesisCapabilityRegistry.swift` | **Implemented** (`#94`) |
| **3** | **Pinned Clean `FluidAudioSpeechEngine` (`offlineOnly: true`, Zero GPL)** | `DanteSynthesisKit/Core/FluidAudioSpeechEngine.swift` | **Implemented** (`#94`) |
| **4** | **First-Class `AppleSpeechEngine` Offline Neural Fallback & Voice Ranking** | `DanteSynthesisKit/Core/AppleSpeechEngine.swift`, `SpeechVoiceCatalog.swift` (`.premium > .enhanced > default`, excluding Personal/Novelty/Eloquence; native `AVSpeechSynthesisMarker` PCM capture) | **Implemented** (`#94`, `#45`) |
| **5** | **Curated 28-Voice Apache-2.0 `SpeechVoiceCatalog` (Zero Cloning)** | `DanteSynthesisKit/Core/SpeechVoiceCatalog.swift` | **Implemented** (`#94`) |
| **6** | **SHA-256 Verified `SynthesisModelCatalog` & Atomic `SynthesisModelManager`** | `DanteSynthesisKit/Models/SynthesisModelManager.swift`, `SynthesisPackManifest.swift`, `SynthesisStorageController.swift` | **Implemented** (`#95`) |
| **7** | **`SpeechResourceArbiter` Priority Leasing & Memory/Thermal Watchdogs** | `DanteSynthesisKit/Core/SpeechResourceArbiter.swift` | **Implemented** (`#94`/`#101`) |
| **8** | **Atomic `AudioInputGate` & Dynamic `.dataPlayedBack` Tail Drain** | `DanteSynthesisKit/Audio/AudioInputGate.swift`, `AudioRoutingCoordinator.swift` | **Implemented** (`#101a`) |
| **9** | **Secondary-Device Cue Routing & 3-State OBS Desktop-Audio Safety** | `AudioRoutePolicy.swift`, `RecordingCueScheduler.swift` | **Implemented** (`#101a`) |
| **10** | **Authenticated 6-Digit PIN LAN Producer Cues (Zero `dante://` Injection)** | `DirectorServer.swift` | **Implemented** (`#101a`) |
| **11** | **Target-WPM Audio Table-Read Rehearsal (`⌥⌘L`, `90–240 WPM`), 3-Tier Alignment & Sliding-Window Streaming (`<= 24 MB`)** | `SpeechRateCalibration`, `TableReadAlignmentBuilder.swift`, `TableReadController.swift`, `TableReadState.swift`, `TableReadEngineResolver.swift`, `NarrationTimeline.swift`, `NarrationAudioPlayer.swift`, `TableReadStudioPanel.swift`, `TableReadTransportBar.swift`, `TableReadScriptPreviewView.swift`, `HighlightingTextEditor.swift` (macOS), `BracketHighlightingTextEditor.swift` (iOS) | **Implemented** (`#45`, `#96`) |
| **12** | **Structured Stage Cue Semantics (`.insertSilence` vs `.overlaySpan` vs `.nonTimed`)** | `StageCueMetadata.swift` | **Implemented** (`#97`) |
| **13** | **Pre-G2P `SpeechSynthesisPlanner` (Cue/Bold/ATX-Heading Stripping, Active Hook `pageIndex = -1`, Strict Misaki IPA Validation)** | `SpeechSynthesisPlanner.swift` | **Implemented** (`#97`, `#45`) |
| **14** | **Per-Script `PronunciationDictionary` & Speakability Quick-Fix (`⇧⌘P`)** | `PronunciationDictionary.swift`, `PronunciationEditorSheet.swift` | **Implemented** (`#97`) |
| **15** | **Turn-Based Rehearsal Studio (`⇧⌘R`) & Isolated `RehearsalSessionStore`** | `RehearsalCoordinator.swift`, `RehearsalStudioView.swift` | **Implemented** (`#98`) |
| **16** | **Objective Non-Normative Delivery Metrics & One-Tap ASR Aliasing** | `RehearsalMetricsAnalyzer.swift` | **Implemented** (`#98`) |
| **17** | **Audio-Informed Runtime Budgeting & CJK Character-Per-Minute Scoring** | `AudioInformedScriptMetrics.swift`, `ScriptLibrary.swift` | **Implemented** (`#99`) |
| **18** | **Personal `DeliveryProfile` (Log-Pace Student-*t* & Conformal 80% PI)** | `DeliveryProfile.swift` | **Implemented** (`#99`) |
| **19** | **Piecewise-Linear `TimedScrollSchedule` (`#78`) Holding on Silence Cues** | `TimedScrollSchedule.swift` | **Implemented** (`#99`) |
| **20** | **Crash-Safe `NarrationAssetStore` (Mark-and-Sweep GC & Model Pinning)** | `NarrationAssetStore.swift` | **Implemented** (`#100`) |
| **21** | **Pure-Swift `vDSP` Continuous SRC, BS.1770-4 LUFS & Annex 2 4× True-Peak Limiter** | `DanteSynthesisKit/DSP/VoiceoverDSP.swift` | **Implemented** (`#100`) |
| **22** | **Lossless 24-bit WAV/RF64 & Priming-Compensated M4A + Chapter Markers** | `DanteSynthesisKit/DSP/VoiceoverDSP.swift` | **Implemented** (`#100`) |
| **23** | **Accessible Voiceover Studio (`⌥⌘V`) with Single-Sentence Blob Reuse** | `VoiceoverStudioView.swift`, `VoiceoverExporter.swift` | **Implemented** (`#100`) |
| **24** | **Multi-Speaker Table Reads, Podcast Practice & Interview Q&A Simulation** | `SpeakerScriptParser.swift`, `MultiSpeakerRehearsalEngine.swift`, `FreeformSpeechTranscriber.swift` | **Implemented** (`#102`) |
| **25** | **License- & Hardware-Gated `LocalizedNarrationCoordinator` & Code-Switching Guard** | `LocalizedNarrationCoordinator.swift` | **Implemented (Wave 1) / Gated (Waves 2–3)** (`#103`) |
| **26** | **CJK 2-Column, Korean-Spaced & RTL Bidi-Isolated Caption Wrapping** | `TakeExporters.swift` (`CaptionWrapPolicy`) | **Implemented** (`#103`) |
| **27** | **Unified `ScriptQueue`, Crash-Safe `SynthesisJobQueue` & Streaming `Zip64ArchiveWriter`** | `ScriptQueue.swift`, `SynthesisJobQueue.swift`, `DanteSynthesisKit/DSP/Zip64ArchiveWriter.swift` | **Implemented** (`#104`) |
| **28** | **Accessible `ListeningPlaylistController` with Resume Cursor & Capture Teardown** | `ListeningPlaylistController.swift` | **Implemented** *(iOS background audio mode deferred until UI surfaces)* (`#104`) |
| **29** | **Rational `VideoTimebase`, DTD-Valid FCPXML v1.10 (`lane -1`/`-2`), DF EDL & `[AD:]` Stems** | `TakeExporters.swift`, `VoiceoverExporter.swift` | **Implemented** (`#105`) |
| **30** | **5-Domain FluidAudio Benchmark Suite (`benchmarks/speech-synthesis/`) & ADR-015** | `benchmarks/speech-synthesis/run.go`, `docs/adr/ADR-015-broader-fluidaudio-evaluation.md` | **Implemented** (`#106`) |
