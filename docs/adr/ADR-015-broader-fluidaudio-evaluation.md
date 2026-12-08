# ADR-015: Broader FluidAudio Module Evaluation & Measured Platform Expansion

- **Status:** Accepted (Phase D `#106` — Governance & Evaluation Record; renumbered from ADR-002 to eliminate numbering collision; **Zero Production Replacements**)
- **Date:** 2026-11-30
- **Epic / Issues:** `#93`, `#106` (extends [ADR-014](./ADR-014-fluidaudio-kokoro-tts.md))
- **Owner:** Playbook Interactive Media LLC
- **Pinned Fork Reference:** `PlaybookMediaLLC/FluidAudio`, branch `dante-clean-tts`, SHA `a522d9ad9a4f2222a7a9a172873840e122c5d6e8`
- **Reproducible Evaluation Spec:** [`benchmarks/speech-synthesis/fixtures/evaluation_matrix.json`](../../benchmarks/speech-synthesis/fixtures/evaluation_matrix.json) (`cd benchmarks/speech-synthesis && go run run.go -check evaluate`)

---

## 1. Context & Governance Rule

With Phases A–C of Pillar 06 (`#94`–`#105`) shipping on-device neural speech synthesis (Kokoro v3 + explicit Apple Speech fallback), synchronized Table Read, pronunciation controls, Rehearsal Studio, audio-informed runtime budgeting, Voiceover Studio, multi-speaker rehearsal, license-gated multilingual narration, batch queues, and NLE handoff, `FluidAudio` exposes additional modules beyond Kokoro TTS:

1. **ASR:** `Parakeet` and `NemotronTranscribeLite`
2. **VAD:** `VadManager`
3. **Diarization:** `Sortformer`, `LS-EEND`, and offline diarizers
4. **Enhancement / AEC:** `Enhancement/LocalVQE`
5. **Alternative TTS Backends & SwiftPM 6.2 Traits:** Kokoro `.v3` (folded vs. base) vs. `.legacy`, `PocketTTS` / `PocketTtsSmall` / `Paradee-8M`, and `Package@swift-6.2.swift` package traits (strictly excluding `LuxTTS` cloning and GPL-3.0 `LuxTtsG2pResources`).

**Hard Governance Invariant (`#106`):**  
This ADR records independent **Retain / Extend / Replace** decisions for all five domains based on current architectural evidence, license hygiene, App Store constraints, and benchmark harness requirements. **Issue `#106` performs ZERO production replacements.** Any future production swap requires its own dedicated, independently reviewed implementation issue, passing the full `benchmarks/speech-tracking` (37/37 Layer A + 108/108 Layer B) and hardware soak regression gates.

---

## 2. Executive Decision Summary (5 Domains)

| # | Domain | Current Production Stack | Evaluated FluidAudio Candidates | Decision | Production Change in `#106`? |
| :---: | :--- | :--- | :--- | :---: | :---: |
| **1** | **ASR (Smart Follow)** | `TranscribeCpp` (`LocalSpeechEngine`) + Apple Speech (`SpeechRecognizer` / `SpeechFollower`) | `Parakeet`, `NemotronTranscribeLite` | **Retain** | **None** |
| **2** | **VAD & Quiet Gaps** | `VoiceActivityDetector` (RMS + hangover) + `RecognitionRestartPolicy` (quiet-gap restart) | `VadManager` | **Retain** | **None** |
| **3** | **Diarization** | `SpeakerScriptParser` raw-line-start role tags (`#46` / `#102`) | `Sortformer`, `LS-EEND`, `OfflineDiarizer` | **Extend** *(Deferred Opt-In Post-Take)* | **None** |
| **4** | **Enhancement / AEC** | `AudioInputGate` + `AudioRoutingCoordinator` (`.turnBasedRehearsal` + `.dataPlayedBack` tail drain + secondary-device routing) | `Enhancement/LocalVQE` | **Retain** *(Experimental `#101b` Study)* | **None** |
| **5** | **TTS Backends & SPM 6.2 Traits** | `FluidAudioSpeechEngine` (Kokoro v3 `.enV3GPU` / `.enV3CPUBase`) + `AppleSpeechEngine` fallback | Kokoro `.v3` folded vs. base, `.legacy`, `PocketTTS` / `PocketTtsSmall` / `Paradee-8M`, SwiftPM 6.2 traits *(strictly rejecting `LuxTTS`)* | **Retain** *(Lightweight & Trait Benchmark Track)* | **None** |

---

## 3. Domain-by-Domain Evaluation & Promotion Gates

### Domain 1 — Automatic Speech Recognition (ASR): **RETAIN**
- **Current Production Baseline:** `TranscribeCpp` (`LocalSpeechEngine`, supporting Nemotron 3.5 Streaming, Qwen3-ASR 1.7B, Parakeet, and Canary 180M Flash via GGUF on macOS Apple Silicon) + Apple Speech on macOS/iOS, driving Dante's streaming Smith–Waterman `PromptMatcher`. Verified on every PR via `benchmarks/speech-tracking` (**57 real & synthetic fixtures**, 37/37 Layer A + 108/108 Layer B gates).
- **Rationale for Retain:**
  - `TranscribeCpp` is already production-hardened, Universal-safe, SHA-256 verified, and tightly integrated with `Smart Retake` and RAM-headroom advisories.
  - Replacing or duplicating ASR engines inside `DanteSynthesisKit` today would double Core ML / ANE memory pressure during capture and risk destabilizing live Smart Follow latency without proven WER or retake-recovery gains.
- **Reproducible Evaluation Protocol:** Benchmark FluidAudio `Parakeet` and `NemotronTranscribeLite` on Apple Silicon hardware across the 14 required accent/retake/noise fixtures in `benchmarks/speech-tracking/fixtures/` (`baseline-us`, `accent-au/gb/in/l1-*`, `repeated-reread`, `skips`, `pauses`, `paraphrase-adlib`, `noise-babble-10`, `noise-hvac-5`, `technical-hints`), measuring WER, cursor accuracy, skip/re-read recovery latency, cold/warm load time, peak RSS, CPU/GPU/ANE utilization, thermal state, and 4K `AVCaptureSession` compatibility.
- **Promotion Gate:** Requires zero regressions across all 145 speech-tracking assertions + measurable improvement on L2-accent or noisy-room latency + dedicated implementation PR.

### Domain 2 — Voice Activity Detection (VAD): **RETAIN**
- **Current Production Baseline:** Deterministic `VoiceActivityDetector` (RMS thresholding + hangover on macOS and iOS) paired with `RecognitionRestartPolicy` (quiet-gap restart), with zero extra neural runtime memory footprint and zero iOS `AVAudioSession` mutation during active camera capture.
- **Rationale for Retain:**
  - Deterministic RMS + `AudioInputGate` costs `< 0.1%` CPU and `0 MB` extra model RAM, keeping capture rock-solid on iPhones and Intel/Apple Silicon Macs.
  - Neural VAD (`VadManager`) may reduce false triggers under heavy babble or TV background noise (`noise-babble-5`, `noise-tv-5`, `noise-hvac-5`), but requires measured proof that added onset latency and ANE contention never delay live teleprompter scroll starts.
- **Promotion Gate:** `< 2%` CPU overhead, zero regression on `pauses` + noise fixtures, and strict proof of non-interference with iOS `CaptureController` recording.

### Domain 3 — Diarization: **EXTEND (Deferred Opt-In Post-Take Only)**
- **Current Production Baseline:** Scripted `HOST:` / `GUEST:` / `INTERVIEWER:` raw-line-start role parsing (`SpeakerScriptParser`, `#46` / `#102`), which requires zero audio inference and works identically on macOS and iOS.
- **Rationale for Extend (Deferred):**
  - Multi-host podcast and interview creators recording unscripted Q&A takes (`#102`) benefit from automatic **post-take** speaker-turn segmentation (`Speaker A` / `Speaker B`) for `.srt`/WebVTT `<v>` cues and FCPXML markers.
  - Real-time live diarization during filming adds unacceptable ANE/RAM risk; post-take opt-in offline execution (`Sortformer` / `LS-EEND` / `OfflineDiarizer`) cleanly extends `#102` and `#105` without touching live capture.
- **Privacy Invariant:** Strictly anonymous turn-boundary segmentation (`Speaker 1`, `Speaker 2`) — **zero** biometric voiceprint storage, zero cross-take identity recognition, 100% on-device.
- **Promotion Gate:** DER `< 12%` on 2-host podcast fixtures, offline RTF `< 0.25` on Apple Silicon, privacy sign-off, and dedicated opt-in implementation issue.

### Domain 4 — Audio Enhancement & Acoustic Echo Cancellation (AEC): **RETAIN (Experimental `#101b` Study)**
- **Current Production Baseline:** Strict fail-closed `AudioInputGate` + `AudioRoutingCoordinator` (`.turnBasedRehearsal`, dynamic `.dataPlayedBack` acoustic tail drain, secondary physical device routing on macOS, 3-state OBS desktop-audio check, and route-change/interruption emergency halts).
- **Rationale for Retain:**
  - Turn-based gating is provably immune to far-end synthesis bleed into ASR and never alters the creator's raw recorded microphone audio.
  - `Enhancement/LocalVQE` with far-end reference is worth evaluating strictly as an **experimental research track** to determine whether simultaneous headset shadowing (`#101b`, currently feature-flagged OFF) can achieve `0%` false ASR triggers from synthetic reference playback.
- **Safety Invariant:** Raw microphone audio tracks MUST remain bit-identical and untouched; `LocalVQE` may only ever feed an auxiliary ASR analysis tap, never replace fail-closed `AudioInputGate` or OBS guards.
- **Promotion Gate:** `0%` false Smart Follow cursor advances across a 100-pass physical hardware loopback test, `>= 20 dB` ERLE without double-talk WER degradation, and dedicated `#101b` review.

### Domain 5 — TTS Backends & SwiftPM 6.2 Traits: **RETAIN (Lightweight Backend & Trait Benchmark Track)**
- **Current Production Baseline:** `FluidAudioSpeechEngine` (pinned Kokoro v3 `.enV3GPU` ~425 MB on Apple Silicon `>= 12 GB` RAM / `.enV3CPUBase` ~149 MB on macOS 27+ or memory-constrained Apple Silicon) + `AppleSpeechEngine` explicit fallback (Intel Macs, iOS Simulator, non-allowlisted iOS hardware, OS regression windows).
- **Explicit Rejections:**
  - **`LuxTTS` (Voice Cloning) & `LuxTtsG2pResources` (GPL-3.0):** **Permanently Rejected.** Excluded from `PlaybookMediaLLC/FluidAudio` (`Package.swift` + `Package@swift-6.2.swift`) and blocked in CI by `scripts/verify_bundle_compliance.py` and `scripts/verify_synthesis_catalog_sync.py`.
- **Rationale for Retain + Benchmark Track:**
  - Kokoro v3 delivers broadcast-grade 24 kHz Apache-2.0 stock voices with deterministic phoneme/token timings (`DanteTimingProvenance.providerTokenDurations`).
  - Evaluating smaller permissive backends (`PocketTTS`, `PocketTtsSmall`, `Paradee-8M`) and Kokoro `.v3` folded vs. base variants establishes objective data for future low-RAM iPhone graduation (`< 100 MB` pack footprint).
  - **SwiftPM 6.2 package traits** are **already checked in** via `Textream/Vendor/DanteSynthesisKit/Package@swift-6.2.swift` (pinning `a522d9ad9a4f2222a7a9a172873840e122c5d6e8` with `traits: ["TTS", "NemoTextProcessing"]`); this benchmark track measures `.app`/`.ipa` binary-size deltas between Swift 6.0 and Swift 6.2 trait builds and evaluates further trait narrowing before retiring the `Package.swift` fallback.
- **Hardware Graduation Thresholds (Inherited from ADR-001):** `100/100` crash-free soak, `RTF < 1.0`, cold `TTFA < 1500 ms`, warm `TTFA < 350 ms`, peak RSS delta `<= 450 MB`, sustained thermal `< .serious`, and `100%` permissive license verification.

---

## 4. Consequences

1. **Production Stability Preserved:** `TranscribeCpp`, `VoiceActivityDetector`, `RecognitionRestartPolicy`, `PromptMatcher`, `AudioInputGate`, `FluidAudioSpeechEngine` (Kokoro v3), and `AppleSpeechEngine` remain untouched by `#106`.
2. **Reproducible CI Verification:** `benchmarks/speech-synthesis/run.go` validates `evaluation_matrix.json` via `go run run.go -check micro` / `go run run.go -check evaluate` (exercised in `python-tests` CI on code/benchmark/test PRs), verifying all 5 domains, `Package.swift` and `Package@swift-6.2.swift` pin parity, license exclusions, and speech-tracking fixture integrity.
3. **Clear Upgrade Path:** Future issues targeting ASR, VAD, post-take diarization, `#101b` AEC, lightweight TTS packs, or SwiftPM 6.2 trait trimming now have unambiguous numerical exit criteria instead of ad-hoc experiments.
