# [1.20.0](https://github.com/PlaybookMediaLLC/dante-creator-studio/compare/v1.19.0...v1.20.0) (2026-12-05)


### Bug Fixes

* **updates:** check for updates automatically on launch and surface floating update card ([#154](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/154)) ([94aa132](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/94aa132ffcb20b87374cd3eaf76d3410366c77cd))


### Features

* **pre-production:** attached title & thumbnail scratchpad per script ([#44](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/44)) ([#150](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/150)) ([2132ca9](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/2132ca9245f6b59adea364c46f433497e40d6efe))

# [1.19.0](https://github.com/PlaybookMediaLLC/dante-creator-studio/compare/v1.18.0...v1.19.0) (2026-12-05)


### Features

* **import:** URL / Article / Newsletter → Script Importer ([#40](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/40)) ([#149](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/149)) ([93b139c](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/93b139ceea3effd07d14cf767160781585dad76b))
* **rehearse:** Audio Table-Read Rehearsal with Target-WPM Offline Neural Playback ([#45](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/45)) ([#153](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/153)) ([8d81e55](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/8d81e559fc782130fd4fa03855b743ce56a0ef5d)), closes [#146](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/146) [#expect](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/expect)

# [1.18.0](https://github.com/PlaybookMediaLLC/dante-creator-studio/compare/v1.17.0...v1.18.0) (2026-12-04)


### Features

* **macos:** inline Continuity Camera & webcam framing preview ([#56](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/56)) ([#152](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/152)) ([e4467e8](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/e4467e8e46e502f8e9d0fa3a29ea9e3e518da320))

# [1.17.0](https://github.com/PlaybookMediaLLC/dante-creator-studio/compare/v1.16.0...v1.17.0) (2026-12-04)


### Features

* **export:** exact-spelling Premiere / WhisperX word-aligned JSON transcript export ([#59](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/59)) ([#151](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/151)) ([97bc8e4](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/97bc8e4f30bcc98c88919cc80b58dba33b63cace))

# [1.16.0](https://github.com/PlaybookMediaLLC/dante-creator-studio/compare/v1.15.0...v1.16.0) (2026-12-04)


### Features

* **studio:** macOS 4-stage Studio UX, WCAG AA contrast, hardened LAN servers, iOS/iPadOS parity, and Creator Guide refresh ([#147](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/147)) ([e829bae](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/e829bae10a2572fd792362507ac924383fab528e)), closes [#146](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/146)

# [1.15.0](https://github.com/PlaybookMediaLLC/dante-creator-studio/compare/v1.14.0...v1.15.0) (2026-12-03)


### Features

* **web:** apply polish.css v2 design system across Dante web app ([#148](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/148)) ([a0206bc](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/a0206bcdd2d9cdbcf74137ab538a9fcbd13625b9))

# [1.14.0](https://github.com/PlaybookMediaLLC/dante-creator-studio/compare/v1.13.0...v1.14.0) (2026-12-02)


### Bug Fixes

* **audio:** make AVAudioEngine lazy and guard TCC/HAL under XCTest in SpeechRecognizer and DictationManager ([#142](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/142)) ([f8dc7c9](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/f8dc7c9fd697c92d8a0ad57595092a1237232706))
* **ci:** Swift 6 presenter deinit, 10k-word alias DEBUG budget, and iOS simulator test hardening ([#143](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/143)) ([f801fe2](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/f801fe2b16a3ee491c0617899ab99efa7fabd34b))
* **ios,synthesis:** fix PromptUITextView SIGSEGV on iOS 26 and harden disk-space query fallback ([#144](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/144)) ([158d0a7](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/158d0a75f8244ac71e1a103eb0c8b465ab71007e))
* **ios:** route all UITextView subclasses through makeTextKit1() and sync page-clamp test ([#145](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/145)) ([adb48f5](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/adb48f5a7705fdccac59b99d8ba273254dac8932))
* **library:** keep variantGroupIndex and localFileSync active script in sync across mutations ([#138](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/138)) ([f9caad3](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/f9caad36b1621ec5f4445bd980ccc60f719175c6))
* **pacing:** fix Swift 6 extension isolation, accessibilityValue Text wrapper, and test fixtures ([#133](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/133)) ([4db48e4](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/4db48e4505aeeb501dfbb6fb1c1cfd278dc5073b))
* **review:** resolve all P0/P1/P2 findings from independent engineering review ([#41](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/41)) ([8f07d89](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/8f07d897c7d311a95dc819c76f128b03c0d96061))
* **sync:** remove invalid nonisolated modifier from actor LocalFileWatchHandle ([#140](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/140)) ([d41176a](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/d41176a1d920106885e253e6cf428af4416267c0))


### Features

* A/B Hook Variants (Hook A–E) with Sequential Shoot Mode and Automatic NLE Markers ([#127](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/127)) ([044b8ee](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/044b8eeb020293d4587c9f178b0a6222f586bccb)), closes [#32](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/32) [#32](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/32) [#32](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/32)
* custom pronunciation & phonetic dictionary ([#39](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/39)) ([#131](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/131)) ([b79dd35](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/b79dd3545829ac12363a39c82c5c2d3a01f90cd2))
* **editor:** support caret-only section jumps and IME/documentIdentity safety in performFocus ([#41](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/41)) ([42991a9](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/42991a916a49d597e24b8376bd1ee326f03cb3ac))
* **export:** instant Auto-Rough-Cut timeline export (.FCPXML / .EDL) ([#130](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/130)) ([5cdb83d](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/5cdb83d77fb9a5ffc61776b7c81970c42c82d5ad)), closes [Auto-Rou#Cut](https://github.com/Auto-Rou/issues/Cut) [#35](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/35) [rou#cut](https://github.com/rou/issues/cut) [rou#cut](https://github.com/rou/issues/cut) [rou#cut](https://github.com/rou/issues/cut) [rou#cut](https://github.com/rou/issues/cut)
* **ios:** wire SectionRuntimeBudgetBar into RootView inline and expanded editors ([#41](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/41)) ([675881e](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/675881e66cf58fa9d172b5bce793aee53cb4b1bf))
* **macos:** wire SectionRuntimeBudgetBar into ContentView editor with jump-to-section ([#41](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/41)) ([e128c61](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/e128c617350f611d53a72215537d63505965ac54))
* **metrics:** add SectionDurationBreakdown, O(N) scanner, cache, and bar layout solver ([#41](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/41)) ([dbb3fe5](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/dbb3fe5b6326b39f7ca95b83cb29a5e4782ebec3))
* **pacing:** 30-second personal WPM calibration test (Issue [#38](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/38)) ([#129](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/129)) ([fae50bc](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/fae50bc6c7fa8e9033bcc51649dadc4e546e7e99))
* **pre-production:** Multi-Language Dubbing & Translation Script Pairs ([#43](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/43)) ([#136](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/136)) ([aac1601](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/aac1601ccfe9561b5611379f1378bfbb79342d3d))
* **rough-cut:** custom Settings UI sliders (macOS/iOS), NLE golden interoperability suite & web roadmap sync ([#135](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/135)) ([367024f](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/367024f4c0bf02a7a32d5a95c957b8021c77d3dc)), closes [rou#cut](https://github.com/rou/issues/cut) [rou#cut](https://github.com/rou/issues/cut) [Auto-Rou#Cut](https://github.com/Auto-Rou/issues/Cut) [Auto-Rou#Cut](https://github.com/Auto-Rou/issues/Cut) [rou#cut](https://github.com/rou/issues/cut)
* **snippets:** slash-command reusable Studio Snippets & locked sponsor blocks ([#30](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/30)) ([#132](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/132)) ([02b566c](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/02b566c64c832361704264fca50d0862c583cfe0))
* **sync:** add # Heading multi-page split, iOS NSFilePresenter bridge, and conflict diff sheet ([#42](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/42)) ([#141](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/141)) ([c9526ef](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/c9526ef5e934058299b52e2d58102cfc6952b452))
* **sync:** two-way local Markdown & plain-text file sync ([#42](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/42)) ([#137](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/137)) ([6adb2dc](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/6adb2dc33e445300c4f8f2f895c257ad647eaa16))
* **ui:** add shared SectionRuntimeBudgetBar view with Canvas bar, hatch cues, and accessibility ([#41](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/41)) ([6ea49ae](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/6ea49ae240d915144de7682253c50b32b80ab54c))
* **updates:** bottom-right floating update card with changes & changelog dropdown ([#134](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/134)) ([12250af](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/12250af533f6007ea3af043d9a6d99ea45478116))

# [1.13.0](https://github.com/PlaybookMediaLLC/dante-creator-studio/compare/v1.12.0...v1.13.0) (2026-12-02)


### Bug Fixes

* clear Smart Text Fit HUD bar above Talking Points header in BrowserServer ([2d5e7b3](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/2d5e7b376d13cc0ecb29a53cae2b5abfc2cdbb87))
* conform TakeTranscriptRecord types to Hashable and guard Talking Points/inline-edit overlays ([f9b5be9](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/f9b5be9ca0dd87f9432a20abcdcd0a7efe28c054))
* **editor:** correct AppKit/UIKit NSLayoutManager and NSTrackingArea API names ([692cbc6](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/692cbc662b702c035e710a0d55d97154470f2473))
* **ios:** replace AVVideoCompositionCoreAnimationTool with CoreImage + CoreText AVVideoCompositing ([d8873a2](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/d8873a29a09c879f352f63b72db920b747e1409e))
* **macos-release:** omit BUILD_LIBRARY_FOR_DISTRIBUTION on app archives and eliminate headless CoreAudio HAL hangs in XCTest ([#124](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/124)) ([3061968](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/3061968dbffcedf735d9f75a9da9cd616348cc65))
* **macos-tests:** skip ContentView under XCTest, make AVSpeechSynthesizer lazy, and replace brittle OBS yield hops with waitUntil ([#125](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/125)) ([eed92e3](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/eed92e3b7245c736f1f1fe33fe9026d97b0cc9bf))
* **phase-a:** address independent merge-audit findings (OBS state sync, PIN lockout, frame cap, privacy) ([380d825](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/380d82530728fe181b85966ca6fdebd334512e3a))
* **phase-a:** release liveASRLease under requestLock in DictationManager.deinit ([7d0253f](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/7d0253fa2dcb7212662b3c4493a1b1d4da2d9133))
* **phase-a:** unwrap optional SpeechResourceLease in DictationManager and guard CI memory-pressure double-fulfill in DanteSynthesisKitTests ([7e51671](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/7e516718e6e087555d43ed497a3e640c520767a0))
* **phase-b:** eliminate try! and [@unchecked](https://github.com/unchecked) Sendable to satisfy [#121](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/121) static safety guardrails ([8708446](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/870844649f4ba49837bcfa90f0b8322ea70c28b0))
* **phase-b:** fix iOS UIKit non-mutating playback highlight overlays and Swift 6 nonisolated TeardownHandles ([52cdcd3](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/52cdcd3916fea7d1e9fda8ef4005a3ed1e376c4e))
* **phase-b:** monotonic addPage timestamp & flush debounced save in PhaseBiOSTests ([b590f8d](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/b590f8d035a5d26ddabbbdfdcf23013278a3f86f))
* **phase-b:** resolve all independent review defects across TableRead, Planner, Rehearsal, DeliveryProfile, iOS AppModel, and editors ([9d997ff](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/9d997ff6bcdbbe130c0fc97bfb691829792e7012))
* **phase-b:** resolve remaining Swift compile/test signatures and empty bracket cue handling ([481a014](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/481a014adbd29ff3391ae3d437f5f4c41b964f0f))
* **phase-b:** resolve Wave 3 merge-audit findings across PromptTextProcessor, PhaseBiOSTests, and editors ([c410b88](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/c410b885e22e7d7541c3b02203fdc9775699c365))
* **phase-b:** stop Table Read in macOS openRambleSheet and rebind Rehearse shortcut to Option-Command-R ([0b93d02](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/0b93d02d8b7fc137b534c4265004adf2cbc34fb6))
* **phase-b:** use OSAllocatedUnfairLock(uncheckedState:) for non-Sendable TeardownState ([0483904](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/048390402519cc91111625437a64860335d34cb2))
* **phase-c:** address merge-audit findings (TakeExportFormat nonisolated, LAN sync fields, CSV/VTT test alignment) ([efbabb7](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/efbabb7fdc639a45b18b06dd97314dd79bb1cc3b))
* **phase-c:** eliminate try! and [@unchecked](https://github.com/unchecked) Sendable to satisfy [#121](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/121) static safety guardrails ([14d04f2](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/14d04f25bd2d24cd5dcd95f6714d76dcd918f0dc))
* **phase-c:** guard macOS openRambleSheet against active Voiceover Studio sheet ([29e339d](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/29e339d3b6f794667cfd00c012c2bc4f7262c6e8))
* **phase-c:** resolve Wave 3 merge-audit sync parity and FCPXML timebase chapter deduplication ([a93b98c](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/a93b98ce34832a411f248941a78f55e65db8ac16))
* **phase-c:** use OSAllocatedUnfairLock(uncheckedState:) for non-Sendable ObserverBox ([e51876b](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/e51876b4fce01108e48307ac9dc0b99ee1322942))
* **pillar-06-phase-b:** mark TeardownState nonisolated for iOS Swift 6 & guard expectation over-fulfill flake ([284c3a1](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/284c3a137712ae2d4d45a0f3b8a455e7d22b48c5))
* **pillar-06-phase-b:** migrate PhaseBiOSTests to Swift Testing struct for Xcode 26 Swift 6 compatibility ([20c71d4](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/20c71d4c3e8609b0c7f0160a1bef88c39b819c34))
* **pillar-06-phase-c:** collapse batchFolderName slug hyphens & migrate PhaseCiOSTests to Swift Testing struct ([6372423](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/63724232e5982a3206a5d89554ace6241ff93546))
* **pillar-06-phase-c:** fix Swift 6 isolation, exhaustive provider switch, #expect macro & Annex 2 test taper ([862ff23](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/862ff23b2c3174216b23b6aa657efec511f9468b)), closes [#expect](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/expect)
* **pillar-06-phase-c:** resolve all 4-reviewer P0/P1 DSP, ZIP64, Swift 6, NLE & App Store findings ([27c1839](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/27c1839089714b7cf6ddbced85140efede34b119))
* **pillar-06-phase-d:** fail-closed hardware check, harden matrix/Package@swift-6.2 audit, fix citations & add negative tests ([d9a8f76](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/d9a8f7674ef2daab5cb4a69398a2dd99f8c7d209))
* remove ExportSessionBox [@unchecked](https://github.com/unchecked) Sendable in MultiTakeVideoComposer for Swift 6 guardrails ([e81387c](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/e81387ceb6202d005890fa5dd8c9a90e5538f830))
* **speakability:** address independent 5-role review findings for Issue [#29](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/29) ([4522ae8](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/4522ae80c897d097de9cef6cce406fff042f71e5)), closes [hi#contrast](https://github.com/hi/issues/contrast)
* split NotchOverlayView and FloatingOverlayView modifier chains for Swift type-checker ([ae8499e](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/ae8499e032b033da4d4a54230d81af6ec7dff805))
* **swiftui:** split ContentView and RootView modifier chains for fast type-checking ([7edcb8d](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/7edcb8d35769d4e753ced1f4b470fbd8c8fe4422))
* **synthesis:** resolve all Phase A P0/P1/P2 independent review & Xcode 26 findings ([3c51d98](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/3c51d98240b30eeb09c2f5cfe1a3f26cc3077d4c))
* **synthesis:** resolve FluidAudio API signatures, Swift 6 Sendable locks, OBS auto-start & SpeechRecognizer gates ([bd693b2](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/bd693b21f68b1c82ed1463e0fc7615578d0d412e))
* **synthesis:** restore AVSpeechSynthesizerDelegate conformance on AppleSpeechEngine ([1288555](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/128855599820726eedd6be2e56ed547c989a5ec5))
* **synthesis:** unwrap optional synthesizer before ObjectIdentifier in AppleSpeechEngine delegate ([#126](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/126)) ([03f13af](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/03f13af9e48f765a08fed9e60cff1d4fe5a52d96))
* **web:** replace banned iCloud term in privacy.tsx with system and device backups ([825830b](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/825830b23fc756c9f9cd363f07899abc5c876e1b))


### Features

* add Live Speakability Linter & One-Click Spoken-Line Formatter ([#29](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/29)) ([f81de00](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/f81de004de907d9568cbece7efece9304653d467))
* add Smart Text Fit adaptive teleprompter compression & expansion ([#117](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/117)) ([ac2b0c4](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/ac2b0c4a918ef32414bacc70decbc68edd47ceda))
* **ci:** add Pillar 06 Phase 0 audio-beat evidence, bundle compliance gate, and macos-26 PR CI ([f136187](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/f136187eb706094f8ad7efa131ae8b15cd19ee36))
* creator script ergonomics — Markdown/DOCX/RTF/PPTX/Keynote import, project folders, vocal emphasis & eye-line guide ([#109](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/109)) ([4554a2f](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/4554a2fc0f5e71a78e89cfcfbb179bdbc4bdce1c)), closes [#25](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/25) [#107](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/107) [#117](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/117)
* **guardrails:** add static safety, query perf, speed budgets, E2E & CI guardrails ([#121](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/121)) ([1a5d4f4](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/1a5d4f48275d3e622f6e99cd567dbad7ebdd096a))
* **ios:** Pro camera & audio rig controls (4K/60fps, AE/AF lock, mic picker, 9:16 safe zones) ([#26](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/26)) ([#113](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/113)) ([d4a1c82](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/d4a1c826ee8a58d143528a4bb1a90a411e109ba9)), closes [hi#zoom](https://github.com/hi/issues/zoom)
* **macos:** persistent take history & two-way OBS Record sync ([#110](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/110)) ([be3846f](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/be3846fffc36108394db56bdfed2330ad700cad3)), closes [#22](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/22)
* **phase-c:** implement Pillar 06 Voiceover Studio, Mastering DSP, Multi-Speaker Rehearsal, Multilingual Rollout, Batch Queue/ZIP64, and FCPXML v1.10 NLE Export ([#100](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/100), [#102](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/102), [#103](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/103), [#104](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/104), [#105](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/105)) ([5f98542](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/5f98542befa25b0ab4c9b8dcfc50adedaba1b989))
* **pillar-06-phase-d:** add 5-domain FluidAudio benchmark matrix, ADR-002 & Pillar 06 wiki ([#106](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/106)) ([81c8c35](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/81c8c3574168eb4fc395eaa53fb2e1df2234d1a7))
* **pre-production:** voice-first Ramble to Teleprompter Script engine ([#28](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/28)) ([#120](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/120)) ([6eae866](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/6eae866ed19051258ef9640acc7a1bf948ea4505))
* solo mid-take quick edit, talking points mode & multi-take assembly with burned-in captions ([#27](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/27)) ([e3521c5](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/e3521c5cf252bbbefc3720b8068d9bedcd4e536d))
* **synthesis:** Pillar 06 Phase A — DanteSynthesisKit, verified packs & [#101](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/101)a audio isolation ([5c8c43e](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/5c8c43ecf67ad2715e652f76fd220a6e01cd1550)), closes [#101a](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/101a)
* **synthesis:** Pillar 06 Phase B — Table Read, Pronunciations, Rehearsal Studio & Delivery Intelligence ([#96](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/96), [#97](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/97), [#98](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/98), [#101](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/101)b, [#99](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/99)) ([54aea21](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/54aea212f00c0a740ca24a1fcb25ff408ac2b619)), closes [#101b](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/101b)


### Performance Improvements

* **prompt-matcher:** cache pair similarities and flatten DP buffers for 10k-word real-time latency ([3aca926](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/3aca926966e980e0217aca3192b25de3d9999a4f))
* **prompt-matcher:** optimize Smith-Waterman DP & pair caching for 10k-word CI guardrail ([e6ec48f](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/e6ec48f411445d8412353c0a9cba5644a8d5adb0))
* **speakability:** precompute static lookup tables and fix test fixtures ([520f07a](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/520f07ae4946bfbebd95637668adab2ce63c1846))

# [1.12.0](https://github.com/PlaybookMediaLLC/dante-creator-studio/compare/v1.11.0...v1.12.0) (2026-11-30)


### Features

* global macOS hotkeys/clickers/foot-pedals & 3-2-1 pre-roll countdown ([#23](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/23)) ([#107](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/107)) ([e4691c3](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/e4691c35ba05eceeb4c64a0bc20577511f1c522b)), closes [#111](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/111)

# [1.11.0](https://github.com/PlaybookMediaLLC/dante-creator-studio/compare/v1.10.0...v1.11.0) (2026-11-30)


### Features

* iOS Studio Remote script browser & session launcher + real-time CloudKit/Bonjour sync ([#24](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/24)) ([#111](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/111)) ([24f7258](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/24f72584128a72d1a4e85cff710f6d735d38381b))

# [1.10.0](https://github.com/PlaybookMediaLLC/dante-creator-studio/compare/v1.9.4...v1.10.0) (2026-11-30)


### Bug Fixes

* **tooling:** match /docs eyebrow selector in docs_site_verification.json ([719b0d8](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/719b0d826645f4e58e4aa453ced3d3e30f462601))
* **web,app:** polish download modal, redirect legacy docs, fix in-app links ([07c0fd9](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/07c0fd962d12558f1575486947640f2091d7f162))
* **web,tooling:** address PR2 independent review findings ([766ca7f](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/766ca7fdd66bbd880bdb707a86f787a9d9030b30))
* **web:** address independent review findings ([3fe2f58](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/3fe2f584772fd1eed669b4741a099ad1aec53c0e))
* **web:** address PR3 independent review findings ([966ce4e](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/966ce4e86a08c9c59b438eb5c5804157991bcd32))
* **web:** address PR4 dark-mode contrast and ThemeToggle review findings ([246576c](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/246576c2993800baba694b7153559503b57563d2))
* **web:** make public site content match the shipping apps ([4a904f5](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/4a904f57ef3cbe48180d02daa9c1947a6dec3f7f))


### Features

* **web:** design tokens, dark mode, and System/Light/Dark theme toggle ([3146684](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/3146684c2313cba2f571fed60c6fe23c8fe68796))
* **web:** real macOS hero screenshots, a11y fixes, and SEO metadata ([75946ee](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/75946ee9e771d5c1414ae1bcddbc87946aca1508)), closes [#all-features-list](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/all-features-list)


### Performance Improvements

* **web:** preload Inter Latin, drop italic font, split demos.css, resize icons, add route/guard tests ([ae558fc](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/ae558fc888f366282d42471d42077b87cbc7516e))

## [1.9.4](https://github.com/PlaybookMediaLLC/dante-creator-studio/compare/v1.9.3...v1.9.4) (2026-11-28)


### Bug Fixes

* **web:** restore appcast proxy after repository rename ([cd61c0f](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/cd61c0f0f6740c28106e059687d4be5c4228c4ae))

## [1.9.3](https://github.com/PlaybookMediaLLC/dante-creator-studio/compare/v1.9.2...v1.9.3) (2026-11-28)


### Bug Fixes

* **dictation:** preserve speech, corrections, and document ownership ([#90](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/90)) ([887ad84](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/887ad848ddb810259877422ec44bc365299fa6ca))
* **release:** accept renamed repository in appcast URLs ([#91](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/91)) ([5e4e265](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/5e4e265df9b6d12c4a98c4c15a77fdc9e64f5832))

## [1.9.2](https://github.com/PlaybookMediaLLC/textream/compare/v1.9.1...v1.9.2) (2026-11-28)


### Bug Fixes

* **settings:** make Live Preview opt-in and add teleprompter & editor text size controls ([#74](https://github.com/PlaybookMediaLLC/textream/issues/74)) ([11a3ca3](https://github.com/PlaybookMediaLLC/textream/commit/11a3ca32592cc421ab010e3a785e8142a6ae22a4))

## [1.9.1](https://github.com/PlaybookMediaLLC/textream/compare/v1.9.0...v1.9.1) (2026-11-28)


### Bug Fixes

* **updates:** align public key with provisioned signing key ([1ba3eff](https://github.com/PlaybookMediaLLC/textream/commit/1ba3eff2f0393e26cafb75808c24586e5a87432f))
* **updates:** provision Sparkle Ed25519 public key in Info.plist ([#73](https://github.com/PlaybookMediaLLC/textream/issues/73)) ([e48e85b](https://github.com/PlaybookMediaLLC/textream/commit/e48e85bd80209920de9359df5ee9fb1a0d2b3357))

# [1.9.0](https://github.com/PlaybookMediaLLC/textream/compare/v1.8.0...v1.9.0) (2026-11-28)


### Features

* **updates:** add EdDSA-signed Sparkle 2 auto-downloading updates for Direct macOS builds ([#72](https://github.com/PlaybookMediaLLC/textream/issues/72)) ([c5a1583](https://github.com/PlaybookMediaLLC/textream/commit/c5a1583d1c7b7cf64beba65f60da67d100fef68f))

# [1.8.0](https://github.com/PlaybookMediaLLC/textream/compare/v1.7.0...v1.8.0) (2026-11-28)


### Features

* **web:** build TanStack Start + Vite + Cloudflare Workers public site (creators.usedante.app) ([#71](https://github.com/PlaybookMediaLLC/textream/issues/71)) ([aa9abb1](https://github.com/PlaybookMediaLLC/textream/commit/aa9abb13ad1e44c434811b8fc4291a7f52349692))

# [1.7.0](https://github.com/PlaybookMediaLLC/textream/compare/v1.6.1...v1.7.0) (2026-11-28)


### Features

* **macos:** modernize Settings into full-workspace studio layout ([#21](https://github.com/PlaybookMediaLLC/textream/issues/21)) ([6aabc55](https://github.com/PlaybookMediaLLC/textream/commit/6aabc551b983d19461bad7a4326fe8faf083ca1d))

## [1.6.1](https://github.com/PlaybookMediaLLC/textream/compare/v1.6.0...v1.6.1) (2026-11-27)


### Bug Fixes

* **release:** deep-sign universal frameworks and add Developer ID notarization pipeline ([#18](https://github.com/PlaybookMediaLLC/textream/issues/18)) ([a383bbb](https://github.com/PlaybookMediaLLC/textream/commit/a383bbba2ae7b213d1377520d9e26cec85222134))
* **release:** require notarized macOS downloads ([ddbf8e4](https://github.com/PlaybookMediaLLC/textream/commit/ddbf8e46f6eae497a97c71eb876ad96c9f05dc41))

# [1.6.0](https://github.com/PlaybookMediaLLC/textream/compare/v1.5.0...v1.6.0) (2026-11-27)


### Bug Fixes

* **ios:** use DantePalette.statusDanger token in StudioRemoteView ([#16](https://github.com/PlaybookMediaLLC/textream/issues/16)) ([b780d58](https://github.com/PlaybookMediaLLC/textream/commit/b780d58461a9dce57eecf8792648824270962d01))


### Features

* **studio:** add hands-free hardware controls, OBS WebSocket v5 sync, and native iOS Studio Remote ([#15](https://github.com/PlaybookMediaLLC/textream/issues/15)) ([120dc72](https://github.com/PlaybookMediaLLC/textream/commit/120dc721f8bad3ae9fdfef1e0c954942d6be13bc))

# [1.5.0](https://github.com/PlaybookMediaLLC/textream/compare/v1.4.0...v1.5.0) (2026-11-27)


### Features

* **sync:** add iCloud CloudKit script synchronization across macOS and iOS ([#14](https://github.com/PlaybookMediaLLC/textream/issues/14)) ([68b00ec](https://github.com/PlaybookMediaLLC/textream/commit/68b00ec6c13966b977c3e8b6245407a23b112754))

# [1.4.0](https://github.com/PlaybookMediaLLC/textream/compare/v1.3.0...v1.4.0) (2026-11-27)


### Features

* **export:** add instant SRT/VTT captions and Final Cut/Resolve/Premiere NLE marker export ([#13](https://github.com/PlaybookMediaLLC/textream/issues/13)) ([120e988](https://github.com/PlaybookMediaLLC/textream/commit/120e988f88026dd77c1eb9115c0367ca3b2fa99f))
* **pacing:** add live pacing coach WPM gauge and post-take summary analytics ([#12](https://github.com/PlaybookMediaLLC/textream/issues/12)) ([2b10644](https://github.com/PlaybookMediaLLC/textream/commit/2b10644dc82cb93c3080ad514795089a6b7243c0))

# [1.3.0](https://github.com/PlaybookMediaLLC/textream/compare/v1.2.0...v1.3.0) (2026-11-27)


### Features

* **retake:** add smart retake recovery and sentence rewind ([#11](https://github.com/PlaybookMediaLLC/textream/issues/11)) ([bdd59da](https://github.com/PlaybookMediaLLC/textream/commit/bdd59da7f3b9ef95929787a27aaf438371061178))

# [1.2.0](https://github.com/PlaybookMediaLLC/textream/compare/v1.1.0...v1.2.0) (2026-11-27)


### Features

* **ui:** studio redesign for snapped-to-notch and floating teleprompter overlays ([#10](https://github.com/PlaybookMediaLLC/textream/issues/10)) ([c655151](https://github.com/PlaybookMediaLLC/textream/commit/c655151754fe4da4a4ebd5f811ba7faf387ea748))

# [1.1.0](https://github.com/PlaybookMediaLLC/textream/compare/v1.0.0...v1.1.0) (2026-11-27)


### Bug Fixes

* **ui:** simplify ContentView body for Xcode 16 type-checker and deflake iOS classic timer test ([ec985fa](https://github.com/PlaybookMediaLLC/textream/commit/ec985fa121c22e602548a05bcadd6734b5dc6da2))


### Features

* **ui:** minimalist studio workspace with Dark & Light mode across macOS and iOS ([c41234b](https://github.com/PlaybookMediaLLC/textream/commit/c41234b7424f50e9b69507124eb23b6703ba0f9b)), closes [#3B5FEF](https://github.com/PlaybookMediaLLC/textream/issues/3B5FEF) [#456AF6](https://github.com/PlaybookMediaLLC/textream/issues/456AF6)

# 1.0.0 (2026-11-27)


### Bug Fixes

* add session token auth and connection limit to DirectorServer ([3b8eabc](https://github.com/PlaybookMediaLLC/textream/commit/3b8eabcc89d93e55f17b5898830a8ad290c17795))
* always show page sidebar and read current page on play ([248f232](https://github.com/PlaybookMediaLLC/textream/commit/248f23236ba33f997835a222d7ed7d6cfc15833b))
* broadcast only to authenticated connections after merge conflict resolution ([53bc99b](https://github.com/PlaybookMediaLLC/textream/commit/53bc99b6c6a89070777fff26e3b3eff936564ddb))
* **ci:** update git push command in release workflow ([4ad542b](https://github.com/PlaybookMediaLLC/textream/commit/4ad542bcfffe502524b162645d2d9d70960931d9))
* downmix multi-channel audio to mono for SFSpeechRecognizer ([fcaa54c](https://github.com/PlaybookMediaLLC/textream/commit/fcaa54c4cbff9f7940dcec7c83c1f116e55c590f))
* enforce connection limit, offload broadcast to background queue, add state-change debounce to prevent DoS (CWE-400) ([a1551f7](https://github.com/PlaybookMediaLLC/textream/commit/a1551f7a89920f3babe2bf83d88f6dc6c42efb41))
* generate auditable Homebrew cask URLs ([1ec7a78](https://github.com/PlaybookMediaLLC/textream/commit/1ec7a78efbb1baade9815fabb0e6fc3cb51aaa20))
* harden jump anchor and retry paths against lifecycle races ([de4e891](https://github.com/PlaybookMediaLLC/textream/commit/de4e891bedf15246cd8dc17a39ff16be145933ef))
* **ios:** keep speech progress out of unread cue-adjacent text ([3ffebf2](https://github.com/PlaybookMediaLLC/textream/commit/3ffebf2feae162de90d43ef0d52c8aa817b0a0ec))
* **ios:** preserve Hangul prompt reading units ([bfc3f55](https://github.com/PlaybookMediaLLC/textream/commit/bfc3f550548750ea991f76e08dd0882cafbc73ff))
* keep mouse-follow overlays within screen bounds ([75822e2](https://github.com/PlaybookMediaLLC/textream/commit/75822e239d31558aa7a43e26503988c0720feb00))
* keep recognition alive across jumps so tracking resumes instantly ([79bbc47](https://github.com/PlaybookMediaLLC/textream/commit/79bbc47d6d92b55241686744b1a338c590120800))
* **macos:** preserve Korean prompt spacing and cue boundaries ([59dba31](https://github.com/PlaybookMediaLLC/textream/commit/59dba3113f96e6c983c1d73400638a25e153d5ab))
* make PPTX import sandbox-safe ([befbdbb](https://github.com/PlaybookMediaLLC/textream/commit/befbdbbf710ceb889aa0d52261b9a4c92aadd64d))
* **notchoverlaycontroller:** fix cursor tracking and status bar item handling ([360fc09](https://github.com/PlaybookMediaLLC/textream/commit/360fc096dbe4931ea6d537e34adf2bb788af8573))
* responsive word highlighting and microphone-only voice-activated mode ([b83e18e](https://github.com/PlaybookMediaLLC/textream/commit/b83e18e0a941fdf09e4d6ca6e3533f649b8a079c))
* retry when the speech recognizer is transiently unavailable ([5f4f94f](https://github.com/PlaybookMediaLLC/textream/commit/5f4f94f2a48878899213aa33a03ce8719bc2e560))
* RTL text rendering for Arabic, Hebrew, and other right-to-left scripts ([#63](https://github.com/PlaybookMediaLLC/textream/issues/63)) ([ce11831](https://github.com/PlaybookMediaLLC/textream/commit/ce1183100f78926fd611a0d10af92e3fc256c9c4))
* start playback from selected page and install key monitor in pinned mode ([a399fc3](https://github.com/PlaybookMediaLLC/textream/commit/a399fc33298d367428491647b2159a9c7e243aa6))
* support macOS 15.0 ([#78](https://github.com/PlaybookMediaLLC/textream/issues/78)) ([37d323a](https://github.com/PlaybookMediaLLC/textream/commit/37d323abc350a9faa35f54b2e4e69e3037008ac2))
* **Textream:** Fix speech recognition state reset logic in MarqueeTextView and NotchOverlayController ([f6e14b9](https://github.com/PlaybookMediaLLC/textream/commit/f6e14b9801adaf112ffad1224fd295f2d7c29f61))
* **ui:** Fix conditional rendering issue for pill component ([83cc159](https://github.com/PlaybookMediaLLC/textream/commit/83cc159c8c12ce053d011bfc71485953f02e1e6c))
* voice tracking highlight and mic stall bugs in word tracking mode ([29b203e](https://github.com/PlaybookMediaLLC/textream/commit/29b203e941acc65a872b18d6ca760a3bb4fc340f))


### Features

* add cue color and brightness settings for annotation text ([6f481f9](https://github.com/PlaybookMediaLLC/textream/commit/6f481f953e2323227650ac37d259037af0999358))
* add language detection and resilient microphone handling ([5c9331b](https://github.com/PlaybookMediaLLC/textream/commit/5c9331b983ebd268e17dcf920fc4596966ed300e))
* **api:** Add Director Mode API documentation ([96f14e4](https://github.com/PlaybookMediaLLC/textream/commit/96f14e4b4693d816e6d05da5ce45f2aef2b0cca7))
* **browser:** add BrowserServer.swift for handling browser state and server functionality ([d9215ab](https://github.com/PlaybookMediaLLC/textream/commit/d9215aba55ab0481601fe9b8bfe3e5125a41b9b8))
* **contentview:** add dictation functionality and recording controls ([902ede9](https://github.com/PlaybookMediaLLC/textream/commit/902ede97c64640085ab33bc93513d7d4c0105ee3))
* **ContentView:** Add tracking of caret position for dictation and text editor ([97f7464](https://github.com/PlaybookMediaLLC/textream/commit/97f7464bc0ac7d2b9bcb70acdaa0b0e77505caa8))
* **director:** add remote director mode functionality ([50cd3d7](https://github.com/PlaybookMediaLLC/textream/commit/50cd3d78e44e43b64a3ca9f3971db020f029f4ac))
* **docs:** add new features to index.html ([03ea871](https://github.com/PlaybookMediaLLC/textream/commit/03ea8714b2ea8c401eba90378024ce936a4e5d51))
* **docs:** add video preview to README ([d6b5f5a](https://github.com/PlaybookMediaLLC/textream/commit/d6b5f5aaacddef29baa89f9a4c1bce5669cb2b51))
* **external display:** add ExternalDisplayController for managing external display functionality ([444a9e1](https://github.com/PlaybookMediaLLC/textream/commit/444a9e17cd4080436130330d0cc243a5ce7441a2))
* **NotchOverlayController:** add sharingType property to panel ([af5a88a](https://github.com/PlaybookMediaLLC/textream/commit/af5a88a7ded600bce6e136aca536fccbc32cd279))
* **notchsettings:** add showElapsedTime setting to NotchSettings class ([098a903](https://github.com/PlaybookMediaLLC/textream/commit/098a90356cfe012977c824fd92cd9f62d4a343e0))
* **overlay:** make floating window resizable ([9ad2ada](https://github.com/PlaybookMediaLLC/textream/commit/9ad2ada794413ec7e0e987e695514515fe882bc4))
* prepare Dante for Creators v1.0 for Universal App Store release ([9f71054](https://github.com/PlaybookMediaLLC/textream/commit/9f710543512bc1e79132267ce4d19774a66d64ba))
* **release:** add semantic-release and downloadable macOS/iOS CI build artifacts ([6225093](https://github.com/PlaybookMediaLLC/textream/commit/6225093edfa5fd510964c0a9472de9bea3396f28))
* **settings:** add option to hide overlay from screen shares ([5e23f45](https://github.com/PlaybookMediaLLC/textream/commit/5e23f457043298c2c345a98df6d54cb0db03f6ff))
* **Textream:** Add auto update checker feature for version tracking ([08868cf](https://github.com/PlaybookMediaLLC/textream/commit/08868cfd38055204bef338994bd72502bfb0229b))
* **Textream:** Add DirectorServer for managing director-client communication ([d4f4e03](https://github.com/PlaybookMediaLLC/textream/commit/d4f4e0349812880b6d1b22108526e38478ac9d71))
* **Textream:** Add remote connection feature for viewing teleprompter on any device ([259a741](https://github.com/PlaybookMediaLLC/textream/commit/259a74197960940ff9ac290160c96d4290c88cd0))
* **Textream:** Add support for PowerPoint notes import and .textream file saving ([479dab6](https://github.com/PlaybookMediaLLC/textream/commit/479dab6880c60875c9f55c3f518fbd22a560eb72))
