# Implementation Plan: Attached Title & Thumbnail Scratchpad per Script (Issue #44)

> **Status:** Revised after **9-member Council Review** (Correctness, Failure Modes, API & Contract Compatibility, Security & Privacy, Performance & Storage, UX & Accessibility, Simplicity, Maintainability, Test Coverage). All **51 recommendations** (21 Blockers, 24 Majors, 6 Minors) are adjudicated in **Section 9** and integrated throughout this plan.
> **Target Issue:** [Issue #44 — `[Pre-Production] Attached Title & Thumbnail Scratchpad per Script`](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/44)
> **Codebase Baseline:** `PlaybookMediaLLC/dante-creator-studio` `master` @ `fae2b4d` (`v1.16.0`, post-`#146` 4-stage Studio UX, WCAG AA, & iOS/iPadOS parity)

---

## 1. Analysis

### Problem Statement
Audience retention drops sharply when a video's opening 15 seconds do not immediately pay off the click expectation established by its YouTube title and thumbnail. Today, `DanteScript` (`Textream/Shared/ScriptLibrary.swift`) stores script pages, tags, language variants (`#43`), and A/B opening hooks (`#32`), but provides no native way to pin working title candidates, a one-line **Core Viewer Promise**, or a thumbnail mockup image directly alongside the script. Creators juggle Notion, Figma, or Apple Notes while scripting—disconnecting packaging from the opening hook and pre-shoot review.

### Declared UI Primary Home (`AGENTS.md` §6.1 & `#146` Reconciliation)
Per `AGENTS.md` §6.1, every UI feature declares **one primary home**:
- **Primary Home — `Write (⌘1)` Collapsible Packaging Header:** Placed directly at the top of the script document canvas (`ContentView.editorCanvas` on macOS; `RootView.editorPanel` on iOS/iPadOS) immediately above `HookVariantsStripView` so the opening hook always sits directly underneath the click promise. Adds **zero new toolbar buttons** to `StudioStageBarView` or `editorHeaderBar`, and collapses cleanly into a shared single-row empty strip alongside `+ Add Hook Variant` when empty (zero vertical height regression on `840 × 540` compact macOS windows and portrait iPhone).
- **Secondary Mirrors (Read/Summary Only):**
  - **Script Inspector (`⌥⌘I`):** Compact `PackagingInspectorCard` inside `StudioInspectorView` (reconciling `docs/plans/issue-146.md` §7.2) showing the thumbnail (also a drop target), chosen working title, variant count, Core Viewer Promise, and a focus-safe `"Edit Packaging"` jump.
  - **Pre-Shoot Review (`Rehearse ⌘2` & `Film ⌘3`):** Subtle, read-only `PackagingReferenceBanner` shown **only when packaging has displayable content** inside `StudioRehearseStageView`, `StudioFilmStageView`, and iOS `rehearseStageView` / `filmPreflightStageView`.
- **Governance Sync:** Updates `AGENTS.md` §6.1 and `docs/plans/issue-146.md` §7.2 in the same PR so backlog governance matches the shipped primary home.

### Testable Acceptance Criteria
- **AC-1 (Multiple working title variants, Core Viewer Promise, and drag-and-drop thumbnail per script):**
  - Creators on macOS and iOS/iPadOS can add up to 10 working title variants per script, mark one as the chosen title (`selectedWorkingTitleIndex`), view YouTube 70-character truncation guidance (`74/70 · may truncate` with icon + WCAG AA warning ink), copy any title, promote any variant via `"Use as Script Title"`, and write a one-line **Core Viewer Promise** (capped at 280 characters / 1,024 UTF-8 bytes).
  - Creators can attach, replace, preview (16:9 lightbox `.sheet` with chosen title & promise over a high-contrast scrim), or remove a thumbnail reference image per script via:
    - **macOS:** Drag-and-drop (onto expanded drop zone, collapsed ribbon, Inspector card, or `editorCanvas` when dropping exclusively supported images on a library script), Finder file picker (`NSOpenPanel`), or explicit clipboard paste (`⌘V` / menu action).
    - **iOS / iPadOS:** `PhotosPicker` (`PhotosUI` — zero Photo Library permission prompt), Files picker (`.fileImporter`), iPad/iOS drag-and-drop (`.onDrop`), or SwiftUI `PasteButton` (zero iOS 16+ clipboard permission nag).
  - The chosen title, Core Viewer Promise, and mini 16:9 thumbnail appear subtly during drafting (collapsed ribbon + Inspector) and pre-shoot review (`Rehearse` and `Film` stages on both platforms).
- **AC-2 (One-click collapsible for distraction-free writing):**
  - One click/tap collapses or expands the Packaging Header, persisted per-device via `@AppStorage("dante.packagingHeaderExpanded")` (defaulting to `false` so fresh launches stay distraction-free, never resetting open on script switches, and never bumping `DanteScript.updatedAt` or triggering sync pushes).
  - When collapsed and populated, renders a quiet ~30pt single-line drafting ribbon (`[28×16 thumb] Chosen Title · Core Viewer Promise [▾]`) that still accepts thumbnail drops (auto-expanding on drop).
  - On compact macOS (`840 × 540`), the expanded card caps total height to `<= 190pt` (`<= 160pt` below `560pt` width / `620pt` height) with a scrollable title list (`maxHeight: 112pt`) so `HighlightingTextEditor` always retains `>= 180pt`. On iPhone portrait and `PromptFoldLayout`, `editorPanel` renders strictly a 1-row pill/ribbon and opens a `.sheet` (`.presentationDetents([.medium, .large])`) for full editing; iPad regular width supports height-capped inline expansion (`<= 220pt`).
- **AC-3 (Clean persistence alongside `DanteScript`, backward-compatible sync & safe cleanup):**
  - Lightweight metadata (`ScriptPackaging`) persists cleanly on `DanteScript` inside `scripts.json` (normalized to `nil` when empty for zero JSON bloat on unpackaged scripts); thumbnail binaries persist out-of-band as content-addressed sRGB JPEGs (`Library/Thumbnails/<sha256>.jpg`, EXIF/GPS/ICC stripped, `<= 1280px` longest edge, `<= 512 KB`, `0o700`/`0o600` POSIX atomic writes).
  - Legacy JSON without `packaging` decodes cleanly with `packaging == nil`. `canonicalTieBreakerKey` and `SyncedScriptFingerprint` remain **byte-for-byte identical** when `normalizedPackaging == nil` (zero CloudKit upgrade push storm), and packaged keys append `"\u{1E}pkg:..."` **strictly after** `hookVariants` so equal-timestamp v1.16 peers with hooks can never overwrite packaging.
  - Metadata syncs across both CloudKit (`DanteScriptRecord["packagingJSON"]`) and existing 1-RTT LAN Bonjour `syncScripts` (validated & byte-budgeted by `StudioRemotePayloadValidator`). Thumbnail image binaries sync across Apple devices via immutable, content-addressed `DanteThumbnailRecord` (`CKAsset`) in a dedicated **`DanteThumbnailsZone`** (zero cold-install asset storms, zero APNs 30s push budget overrun, zero re-upload on script text edits).
  - Soft-delete preserves packaging + thumbnail for Restore; `duplicateScript` and `createLanguageVariant` reuse the content-addressed `thumbnailAssetID` with zero extra storage; permanent delete (`purgedAt != nil`) scrubs `packaging = nil`, immediately deletes unreferenced local files, and queues reference-verified CloudKit orphan deletion (`pendingCloudThumbnailDeletes`).

### Out of Scope (Tracked as Follow-Ups in Section 10)
- **LAN binary thumbnail transfer** (`.fetchThumbnail` / `.uploadThumbnail` over `DirectorServer` ↔ `StudioRemoteClient`) — cut from v1 per `SIMP-1` (metadata syncs over LAN; binary thumbnails sync via CloudKit on-demand; DMG LAN-only peers show a clean placeholder `"Thumbnail stored on original device — enable iCloud Sync or attach locally"`).
- YouTube Data API / OAuth publishing or automated CTR analytics.
- Built-in thumbnail image editor, text compositor, or AI image generation.
- Persisting packaging inside legacy `.dante` files (`[String]` arrays) or injecting packaging into external linked `.md`/`.txt` frontmatter (`#42` lossless frontmatter guarantee preserved).
- Displaying packaging or thumbnails on live teleprompter overlays (`NotchOverlayController`, `PromptSessionView`), `BrowserServer`, or `DirectorServer` web HTML.
- Rendering thumbnail previews on every 500-script Library list row.

---

## 2. Technical Architecture & Data Flow

### 2.1 Pure Domain Model (`Textream/Shared/ScriptPackaging.swift`)
- Strictly Foundation-only, `nonisolated`, `Sendable` across all 4 toolchains (Swift 5.9 macOS 14 `benchmarks/speech-tracking`, Swift 5 macOS 15 `Textream` & `TextreamAppStore`, Swift 6.0 iOS 26 `TextreamiOS`).
- `ScriptPackaging`: `workingTitles: [String]` (`maxWorkingTitlesCount = 10`, `200` chars / `512` UTF-8 bytes), `selectedWorkingTitleIndex: Int`, `viewerPromise: String` (`280` chars / `1024` UTF-8 bytes), `thumbnailAssetID: String?` (strictly 64-char lowercase ASCII hex SHA-256).
- `allowPackagingOverflowSentinelKey`: local/CloudKit decode caps visited JSON elements at 10 and sanitizes; `StudioRemoteCodec.makeDecoder()` sets the sentinel so LAN decode reads up to 11 elements and raw bounded strings (64 KB anti-OOM cap) for explicit rejection by `StudioRemotePayloadValidator`.
- `PackagingReferenceSnapshot`: lightweight `Equatable, Sendable` projection passed to Inspector, Rehearse, Film, and shared `PackagingReferenceBanner`.

### 2.2 `DanteScript` Schema & Sync Parity (`Textream/Shared/ScriptLibrary.swift`)
- Append `var packaging: ScriptPackaging? = nil` as final defaulted parameter on `DanteScript.init`.
- `normalizedPackaging` returns `nil` when `purgedAt != nil` or `isCompletelyEmpty`, used uniformly in `encode(to:)`, `estimatedPayloadUTF8Bytes`, `isSyncEquivalent(to:)`, `canonicalTieBreakerKey` (appended **after** `hookVariants`), and CloudKit `applyFields`.
- `ScriptLibraryPersistence.filtered` searches non-empty `workingTitles` and `viewerPromise` when `normalizedPackaging != nil`.
- Forward `packaging` in `ScriptLanguageVariants.createVariant` and `makeDuplicate`; scrub `packaging: nil` in `ScriptTrashOperations.permanentlyDelete`.

### 2.3 Hardened Sidecar Thumbnail Engine (`Textream/Shared/ScriptThumbnailStore.swift`)
- `nonisolated actor ScriptThumbnailStore` (zero `@unchecked Sendable`, zero AppKit/UIKit).
- POSIX `O_NOFOLLOW` + `fstat(S_IFREG)` + 25 MB chunked read; exact 7-UTI magic-byte `CGImageSourceGetType` allowlist (`png`, `jpeg`, `heic`, `webp`, `tiff`, `bmp`, `gif`); header-only `16,384 px` / `100 MP` (`Int64`) pre-check; Frame-0 `CGImageSourceCreateThumbnailAtIndex` (`FromImageAlways: true`, `WithTransform: true`, `maxPixelSize: 1280`) drawn into opaque 8-bpc sRGB `CGContext` (100% EXIF/GPS/ICC/XMP/PNG-chunk strip); adaptive JPEG encode `<= 512 KB`; SHA-256 hash; `128 MB` / `500 assets` hard disk quota; POSIX `O_CREAT|O_EXCL 0o600` + `fsync` + `rename` + `isExcludedFromBackup = true` on iOS & entitled App Store macOS builds.
- Two-tier decoded `CGImage` `NSCache` (`.thumbnail` `480px` 24 items / 16 MB; `.preview` `1280px` 4 items / 20 MB evicted on dismiss & memory warning) keyed by `"\(assetID)@\(maxPixelSize)"` with exact `bytesPerRow * height` cost.
- Pinning table + strictly event-driven GC (`keeping` = all `!isPermanentlyDeleted` scripts in `allScripts`, preserving Recently Deleted for 30 days; zero repeating timers).

### 2.4 CloudKit & LAN Sync Integration
- **CloudKit (`Textream/Shared/ScriptSyncEngine.swift`):**
  - `DanteScriptRecord["packagingJSON"]` (cleared to `nil` when empty/purged; `<= 16_384` byte decode cap) + one-time text-only `didHydratePackagingDefaultsKey` upgrade fetch on `DanteScriptsZone`.
  - Dedicated `DanteThumbnailsZone` storing immutable content-addressed `DanteThumbnailRecord` (`CKAsset`). Upload dirty assets BEFORE script push (2 assets / 1 MB per batch, `.serverRecordChanged` = success, `.unknownItem` non-fatal, short-lived temp copy/pin); lazy foreground fetch (4 records/batch, active script first, skipped in 30s APNs silent pushes, hydrated on view appear); durable `pendingCloudThumbnailDeletes` cleared on all 4 account/zone-reset paths and executed only after full baseline + scrubbed script push with self-healing re-upload from offline devices retaining a shared hash.
- **LAN Bonjour (`Textream/Shared/StudioRemoteProtocol.swift`):**
  - Metadata-only over existing 1-RTT `syncScripts`; `StudioRemotePayloadValidator.validateSyncScriptsWithByteCount` validates bounds & hex64 hash, forwards `packaging`, and aligns `remainingSnippetByteBudget`.

---

## 3. UI & Accessibility Design
- **macOS (`Textream/Textream/Studio/Views/`):** `ScriptPreProductionStripView.swift` (~65 lines), `PackagingHeaderView.swift` (~420 lines, `@AppStorage` 1-click collapse, leaf-local 250ms debounced drafts, height-capped `<= 190pt` / `<= 160pt` compact with scrollable title list `maxHeight: 112pt`, drop/browse/paste/lightbox), `PackagingInspectorCard.swift` (~130 lines, drop-enabled + focus-safe `selectStudioStage(.write, focusEditor: false)` jump). Image drops onto `editorCanvas` / `SpeakabilityTextView` route to thumbnail attach when `service.currentFileURL == nil`.
- **Shared (`Textream/Shared/PackagingReferenceBanner.swift`):** Subtle `.compactDraftingRibbon` and `.preShootCard` rendered with `Image(decorative: cgImage, scale: 1.0)` across collapsed Write, macOS/iOS Rehearse & Film, and iOS `ExpandedScriptEditor`.
- **iOS / iPadOS (`Textream/TextreamiOS/Views/PackagingHeaderView.swift`):** 1-row `>= 44pt` pill + `.sheet` (`.presentationDetents([.medium, .large])`) on iPhone & `PromptFoldLayout`, height-capped inline (`<= 220pt`) on iPad regular, `PhotosPicker`, `.fileImporter`, `.onDrop`, SwiftUI `PasteButton`, `>= 11pt` native typography, WCAG AA `accentText` / `statusWarningText` + non-color icons, RTL, `reduceMotion`, Increased Contrast, and VoiceOver landmarks/announcements.

---

## 4. Files to Change
- New Shared: `Textream/Shared/ScriptPackaging.swift`, `Textream/Shared/ScriptThumbnailStore.swift`, `Textream/Shared/PackagingReferenceBanner.swift`
- Modified Shared: `ScriptLibrary.swift`, `ScriptLanguageVariants.swift`, `ScriptTrashOperations.swift`, `ScriptSyncEngine.swift`, `StudioRemoteProtocol.swift`
- New macOS Studio Views: `Textream/Textream/Studio/Views/ScriptPreProductionStripView.swift`, `PackagingHeaderView.swift`, `PackagingInspectorCard.swift`
- Modified macOS: `ScriptLibraryStore.swift`, `HookVariantsStripView.swift`, `StudioInspectorView.swift`, `StudioRehearseStageView.swift`, `StudioFilmStageView.swift`, `HighlightingTextEditor.swift`, `ContentView.swift`
- New iOS View: `Textream/TextreamiOS/Views/PackagingHeaderView.swift`
- Modified iOS: `AppModel.swift`, `HookVariantsStripView.swift`, `RootView.swift`
- Tests & Docs: `Textream/TextreamTests/ScriptPackagingTests.swift`, `Textream/TextreamiOSTests/ScriptPackagingIOSTests.swift`, extensions in `StudioViewLayoutSmokeTests.swift`, `WCAGContrastTests.swift`, `PerformanceAndQueryGuardrailTests.swift`, `EndToEndWorkflowGuardrailTests.swift`, `DanteScreenshotCaptureTests.swift`, `AGENTS.md`, `docs/plans/issue-146.md`.

---

## 5. Council Review Decision Log (51 Recommendations Adjudicated)
- **Correctness (`COR-1`–`COR-6`):** All accepted (`COR-3`/`COR-4` modified to align with `PERF-2` dedicated `DanteThumbnailsZone` and `SEC-4` zero `@unchecked Sendable` actor).
- **Failure Modes (`FAIL-1`–`FAIL-5`):** All accepted (`FAIL-2` resolved via `SIMP-1` cutting LAN binary RPCs from v1).
- **API & Contract (`API-1`–`API-6`):** All accepted (`API-6` resolved via `SIMP-1`).
- **Security & Privacy (`SEC-1`–`SEC-8`):** All accepted (`SEC-1` resolved via `SIMP-1`; `SEC-8` verified zero new entitlements/privacy manifest entries).
- **Performance & Storage (`PERF-1`–`PERF-8`):** All accepted (`PERF-4` resolved via `SIMP-1` + deferring CloudKit thumbnail fetches while prompter/session is active).
- **UX & Accessibility (`UX-1`–`UX-6`):** All accepted.
- **Simplicity (`SIMP-1`–`SIMP-4`):** All accepted.
- **Maintainability (`MNT-1`–`MNT-4`):** All accepted.
- **Test Coverage (`TEST-1`–`TEST-4`):** All accepted.
