# ADR-014: On-Device Neural Speech Synthesis via Pinned FluidAudio Kokoro v3

- **Status:** Accepted (Phase A Implemented; renumbered from ADR-001 to eliminate numbering collision)
- **Date:** 2026-11-29
- **Epic / Issues:** `#93`, `#94`, `#95`, `#101`
- **Owner:** Playbook Interactive Media LLC

## Context

Dante for Creators requires 100% on-device speech synthesis to power synchronized Table-Read playback (`#96`), pronunciation control (`#97`), Rehearsal Studio (`#98`), audio-informed runtime budgeting (`#99`), standalone Voiceover Studio (`#100`), multi-speaker rehearsal (`#102`), localized narration (`#103`), offline audio queues (`#104`), and NLE handoff (`#105`).

Key constraints:
1. **App Store & Copyleft Hygiene:** Zero GPL-3.0 assets (`LuxTtsG2pResources` / eSpeak-NG) may ever enter any `.app` or `.ipa` bundle.
2. **Universal macOS Compatibility:** macOS direct builds ship Universal (`arm64` + `x86_64`), while Core ML ANE Kokoro runs only on Apple Silicon (`arm64`). Intel Macs and non-allowlisted devices must have an explicit, first-class fallback (`AppleSpeechEngine`).
3. **Offline Determinism & Sandbox Integrity:** Model packs must be downloaded explicitly on demand, cryptographically verified via SHA-256, stored solely under `Application Support/Dante for Creators/SynthesisModels/` (excluded from iCloud Backup), and run with `offlineOnly: true` (zero hidden runtime network calls).
4. **Recording & Smart Follow Priority:** Live video/audio capture and Smart Follow ASR (`TranscribeCpp` / Apple Speech) always outrank TTS synthesis.

## Decision

1. **Minimal Audited Fork (`PlaybookMediaLLC/FluidAudio`, branch `dante-clean-tts`, pinned SHA `a522d9ad9a4f2222a7a9a172873840e122c5d6e8`):**
   - Excludes GPL-3.0 `LuxTtsG2pResources` from both `Package.swift` and `Package@swift-6.2.swift`.
   - Adds strict `offlineOnly: Bool` guards throughout `KokoroAneManager`, `KokoroAneModelStore`, `KokoroAneV3Assets`, and English G2P preparation so runtime synthesis fails closed instead of silently calling Hugging Face.
   - Adds `G2PModel.cleanup()`, `KokoroAneManager.vocabularyMap()`, `KokoroAneSynthesisResult.droppingLeadingSilence(...)`, and `KokoroAneV3AssetPins`.
2. **Three-Tier Module Boundary:**
   - **Tier 1 (`Textream/Shared/`):** Pure Foundation types (zero `FluidAudio` / `DanteSynthesisKit` imports), preserving macOS 14+ / Swift 5.9 compatibility for `benchmarks/speech-tracking`.
   - **Tier 2 (`Textream/Vendor/DanteSynthesisKit/`):** Local SwiftPM package exposing `SpeechSynthesisEngine`, `FluidAudioSpeechEngine`, `AppleSpeechEngine`, `SpeechSynthesisCapabilityRegistry`, `SpeechVoiceCatalog` (28 curated Apache-2.0 English `af_/am_/bf_/bm_` stock voices; zero voice cloning), `SpeechResourceArbiter`, `AudioInputGate`, `SynthesisModelCatalog`, `SynthesisStorageController`, and `SynthesisModelManager`. Linked strictly to app targets (`Textream`, `TextreamAppStore`, `TextreamiOS`) — never hosted test targets.
   - **Tier 3 (`Textream/SharedSynthesis/`):** App-layer audio routing (`AudioRoutePolicy`, `AudioRoutingCoordinator`, `RecordingCueScheduler`) and future rehearsal/voiceover/timeline coordinators.
3. **Explicit Route Profiles & Fail-Closed Capability Policy:**
   - macOS 15–26 (outside 26.4–26.5) Apple Silicon (`>= 12 GB` RAM): `.enV3GPU` (~425 MB download, ANE + Metal GPU tail, `foldedGenerator: false`, `vocoderPrecision: .automatic`).
   - macOS 27+ or `< 12 GB` RAM with large (`>= 400 MB`) local ASR model: `.enV3CPUBase` (~149 MB download, ANE + CPU base chain).
   - macOS 26.4–26.5 (libBNNS crash window), Intel (`x86_64`) Macs, iOS Simulator, iOS `< 6 GB` RAM, iOS 26.4–26.6 ANE regression window, and un-allowlisted iOS hardware: explicit `AppleSpeechEngine` fallback.
4. **Hardware Allowlist Graduation Criteria (Physical Soak Gate):**
   - A physical iPhone/iPad device class graduates to Kokoro `.enV3CPUBase` allowlist only after passing:
     - **100/100** consecutive crash-free synthesis soak passes on physical hardware.
     - **RTF < 1.0** (faster than real time) and warm TTFA `< 350 ms`.
     - Peak RSS within **<= 450 MB** delta under Jetsam watchdog (`DispatchSourceMemoryPressure` + `didReceiveMemoryWarning`).
     - Zero thermal runaway (sustained `< .serious` across 15-minute script render).

## Consequences

- Zero GPL-3.0 binaries or lexicons enter any build, verified automatically by `scripts/verify_bundle_compliance.py` and `scripts/verify_synthesis_catalog_sync.py`.
- Universal macOS (`arm64` + `x86_64`) archives build cleanly on Xcode 26 (`macos-26`).
- Offline synthesis guarantees zero network access once a pack is verified and compiled.
- Non-English Wave 2 (`es-ES`, `fr-FR`) and Wave 3 (`ja-JP`, `zh-CN`) packs remain explicitly gated on legal lexicon clearance and native pronunciation audits (`#103`).
