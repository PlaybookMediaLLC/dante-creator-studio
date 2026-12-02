# Plan: Visual Section Runtime Budget Bar (Issue #41)

> **Status:** Revised after 9-member Council Review (Correctness, Security, Performance, Failure Modes, Test Coverage, Simplicity, API/Contract Compatibility, UX & Accessibility, Maintainability). All Blocker and Major findings adjudicated below.

---

## 1. Analysis

### Problem Statement
Creators scripting multi-section or multi-page videos in Dante for Creators currently see only an aggregate word count and total estimated duration for the entire script (`ScriptMetrics.summaryLabel`) plus an overall preset fit pill (`Fits 60s` / `+Ns over 60s`). They have no at-a-glance visibility into how much speaking time each individual `# Section` or page consumes, so they frequently write an oversized intro or setup that hurts audience retention or pushes a 60-second Short over its target runtime without realizing which section caused the overrun until after filming.

### Testable Acceptance Criteria
- **AC-1 (Live updates on edit & WPM change):** A compact color-coded stacked runtime bar above the script editor (macOS `ContentView`, iOS inline `RootView`, and iOS `ExpandedScriptEditor`) displays per-section titles and speaking durations (`Hook 0:14 · Setup 0:45 · Core 3:10 · CTA 0:20`) and updates live whenever script text, page content, `# Section` headings, or target WPM changes.
- **AC-2 (Interactive jump-to-section):** Clicking/tapping any segment in the stacked bar or its legend switches to that segment's page (if different on multi-page editors), scrolls the editor directly to that `# Section` heading or page start, and places the editor caret at the section without overwriting the heading text or popping the iOS keyboard.
- **AC-3 (Preset budget overrun flagging):** When an active `CreatorPreset` defines `targetDurationSeconds` (e.g., 60s Shorts / Reels / TikTok cap), the breakdown and bar visibly and accessibly flag every section whose cumulative spoken duration exceeds the preset cap (using non-color cues — diagonal hatch + warning icon + interpolated cap threshold marker + over-budget delta) while staying 100% consistent with `ScriptMetrics.measure`.

### Out of Scope
- Custom per-section manual time budgets (e.g., inline `# Hook (15s)` syntax or user-editable per-preset custom target durations) — `CreatorPreset.targetDurationSeconds` is the existing budget source.
- Automatic script trimming or AI rewriting to fit a budget (already covered by Smart Text Fit / Ramble workflows).
- Post-shoot actual-vs-planned retention audit reports (Issue #67) or teleprompter live countdown timers (Issue #78).
- Multi-page switching inside `ExpandedScriptEditor` (which is a focused single-page fullscreen sheet whose header measures `draft` alone).
- Browser/Director LAN web UI (`BrowserServer.swift` / `DirectorServer.swift`) — Issue #41 targets the macOS and iOS script editors.
- Modifying `DanteScript` persisted schema, CloudKit/iCloud sync payloads, or existing `ScriptMetrics` stored fields.

### Recorded Defaults & Revised Design Decisions
- **Pure single-pass O(N) scanner + per-page incremental cache (`SectionRuntimeBudget.swift`):** Replace per-section `PromptScript` instantiation with a dedicated, regex-free, zero-`Array(rawText)`-copy, strictly-O(N) scanner that extracts ATX headings (`0–3` spaces, `1–6` `#`, space/tab, CommonMark closing-hash stripping preserving `# Intro to C#`) and counts spoken words + CJK `0.5` word-equivalents (excluding heading titles, balanced `[...]` cues per section, and punctuation/emoji-only tokens) in one pass while tracking exact UTF-16 `NSRange` coordinates. Cache parsed `ParsedPageSections` per `(pageText, pageTitle)` so typing only re-scans the single edited page (`O(page_k)`), caret moves do zero string scanning, and WPM/preset changes run pure `O(segments)` arithmetic (`< 0.1 ms`). Update `ScriptMetrics.measure(text:)` and `ScriptMetrics.measure(pages:)` to use this same per-page scanner for 100% parity and immunity to cross-page unclosed `[` cues or unclosed `**` DoS.
- **Title sanitization & segment capping:** Strip Unicode Bidi format controls (`U+202A...U+202E`, `U+2066...U+2069`, `U+061C`, `U+200E`, `U+200F`), C0/C1 control characters, and `U+2028`/`U+2029` from heading/page titles; bound titles by BOTH `Character` count (`<= 80`) AND scalar/UTF-16 count (`<= 128`) to prevent Zalgo/Bidi spoofing. Cap rendered bar segments at `48` (coalescing excess tail segments into a `"+N more"` summary segment while preserving exact total/over-budget math) and render legend chips in a `LazyHStack`.
- **Stable segment identity:** `SectionDurationSegment.id` is `"\(pageIndex)-\(sectionIndexInPage)"` (never embedding `utf16Range.location`) so typing in Section 0 never destroys/recreates downstream SwiftUI views, hover tooltips, or VoiceOver focus.
- **Exact rounding & defensive bounds:** Normalize `targetDurationSeconds` via `flatMap { $0 > 0 ? $0 : nil }`. Accumulate exact IEEE-754 `cumulativeEffectiveWordEquivalents` (increments of `1.0` and `0.5`), derive `cumulativeEndSeconds = spoken == 0 ? 0 : max(1, Int((equiv / safeWPM * 60.0).rounded()))` matching `ScriptMetrics.measure`. Set `exceedsBudget = (target != nil && spokenWordCount > 0 && cumulativeEndSeconds > target)`. Set `budgetCapFraction = nil` unless `isOverBudget && totalExactSeconds > 0` (preventing `0/0` NaN, `Infinity`, or false cap markers on a 60.4s "Fits 60s" script).
- **Bar visibility rule:** Show the bar when `segments.count >= 2 || hasExplicitHeading || (targetDurationSeconds != nil && totalSpokenWordCount > 0)`. Keep empty or untitled single-page scripts without headings or preset caps uncluttered.
- **Unified focus request (zero `pendingSectionFocus` state machine):** Append three defaulted parameters to `SpeakabilityFocusRequest.init`: `selectRange: Bool = true`, `targetPageIndex: Int? = nil`, `documentIdentity: String? = nil`. Add a shared pure `SectionFocusTargetResolver.resolve(utf16Range:textLength:selectRange:)` helper used by both macOS and iOS `performFocus`, snapping caret offsets to composed-character boundaries (`rangeOfComposedCharacterSequence(at:)`) and rejecting `NSNotFound`/negative ranges while keeping `HighlightingTextEditor.Coordinator.clampedRange` untouched. `.onChange(of: pageIndex)` becomes a 1-line check: `if speakabilityFocusRequest?.targetPageIndex != newIndex { speakabilityFocusRequest = nil }`.
- **External `.dante` file & playback/dictation/IME safety:** On macOS, scope preset cap to `service.currentFileURL == nil ? activePreset?.targetDurationSeconds : nil` so external `.dante` files never inherit an unrelated library script's 60s Shorts cap. Stop `tableRead` and active macOS dictation (clearing `dictationCaretPosition` / `dictationHighlightRange`) before jumping. Commit/unmark IME composition on document/page switches before replacing text, and guard `!textView.hasMarkedText()` in macOS `performFocus`.
- **UX & Accessibility (WCAG AA / 1.4.1 / 1.4.11):** Use a dedicated cool/neutral categorical palette for healthy sections (reserving `statusDanger` / `statusWarningText` strictly for over-budget), >= 2pt canvas gaps between bar segments, diagonal hatch + warning icon on over-budget segments, and exact visual cap-line X interpolation inside laid-out segment rects via a pure unit-tested `SectionBarLayoutSolver`. Hide individual bar slivers from VoiceOver (exposing one concise bar summary) and make the scrollable legend chips the single interactive VoiceOver button list with natural spoken durations (`"14 seconds"`, `"3 minutes 10 seconds"`). Align macOS bar to `maxWidth: 820` matching `HighlightingTextEditor`. Keep `ExpandedScriptEditor` scoped to single-page `draft` so its header and bar never contradict and `ExpandedScriptEditorDraftPolicy` remains untouched.

---

## 2. Files to Change

| File | Change |
| --- | --- |
| `Textream/Shared/SectionRuntimeBudget.swift` *(new)* | `nonisolated` pure model & engine: `SectionDurationSegment`, `SectionDurationBreakdown`, `ParsedPageSections`, `SectionBreakdownCache`, strictly-O(N) regex-free `SectionRuntimeScanner` (ATX headings + spoken word/CJK/bracket counting + Bidi/Zalgo title sanitization), `ScriptMetrics.sectionBreakdown(...)`, `SectionBarLayoutSolver` (finite non-overflowing bar geometry + visual cap-line X interpolation), `SectionFocusTargetResolver` (clamping + caret-vs-selection resolution), and spoken VoiceOver duration formatting. Strictly `Foundation`-only, Swift 5.9 / macOS 14+ & Swift 6 `nonisolated` compatible. |
| `Textream/Shared/ScriptLibrary.swift` | Delegate `ScriptMetrics.measure(text:wordsPerMinute:)` and `ScriptMetrics.measure(pages:wordsPerMinute:)` to `SectionRuntimeScanner.measureSpokenWords` (preserving exact `characterCount`, `spokenWordCount`, `estimatedSeconds`, and per-page bracket isolation without `pages.joined` allocation). |
| `Textream/Shared/SpeakabilityAnalyzer.swift` | Append defaulted `selectRange: Bool = true`, `targetPageIndex: Int? = nil`, `documentIdentity: String? = nil` to `SpeakabilityFocusRequest.init` (100% backward-compatible). |
| `Textream/Shared/SectionRuntimeBudgetBar.swift` *(new)* | Thin cross-platform SwiftUI `Equatable` view (`Foundation` + `SwiftUI` only, macOS 14+ / Swift 5.9 compatible for `benchmarks/speech-tracking`). Stacked bar rendered via `Canvas` + tap hit-testing (zero `GeometryReader` layout churn) with cool/neutral categorical colors, >= 2pt gaps, diagonal hatch for over-budget, interpolated cap-line marker, `LazyHStack` legend chips wrapped in `ScrollViewReader`, hover cross-highlighting & tooltips on macOS, Dynamic Type & Reduced Motion & Increased Contrast support, and single-stop VoiceOver semantics. |
| `Textream/Textream/HighlightingTextEditor.swift` | Unmark active IME composition before document-change text replacement; validate `documentIdentity` and `!textView.hasMarkedText()` in `Coordinator.performFocus`; use `SectionFocusTargetResolver` + `rangeOfComposedCharacterSequence(at:)` + `layoutManager.ensureLayout(forCharacterRange:)` for caret-only jumps (`selectRange == false`), sync `editorCaretPosition`, and report `hasSelection: false` cleanly without modifying `clampedRange`. |
| `Textream/TextreamiOS/Views/BracketHighlightingTextEditor.swift` | Unmark active IME composition before document-change text replacement; validate `documentIdentity` in `Coordinator.performFocus`; use `SectionFocusTargetResolver` + `rangeOfComposedCharacterSequence(at:)` + `layoutIfNeeded()` for caret-only jumps (`selectRange == false`), never call `becomeFirstResponder()`, and report `hasSelection: targetRange.length > 0, selectionRange: ...` accurately. |
| `Textream/Textream/ContentView.swift` | Maintain `@State private var sectionBreakdownCache = SectionBreakdownCache()`; render `SectionRuntimeBudgetBar` centered at `maxWidth: 820` directly above `HighlightingTextEditor` when `breakdown.shouldDisplayBar`; compute `activeTargetWPM` directly without invoking `activeMetrics`; isolate external files (`service.currentFileURL != nil`) from library preset caps; add concise `jumpToSection(_:)` (bounds check, stop `tableRead`, stop dictation + clear `dictationCaretPosition`, set focus request + page switch, post macOS VoiceOver announcement); update `.onChange(of: service.currentPageIndex)` to 1-line `targetPageIndex` check. |
| `Textream/TextreamiOS/Views/RootView.swift` | Inline `editorPanel`: compute breakdown via `SectionBreakdownCache` from `model.activePages`/`model.activePageTitles`/`model.activeTargetWPM`/`model.activePreset?.targetDurationSeconds`; render compact `SectionRuntimeBudgetBar` above `BracketHighlightingTextEditor`; wire concise `jumpToSection(_:)` (bounds check, `activeScript != nil`, stop `tableRead`, set focus request + `selectPage`, post iOS VoiceOver announcement); update `.onChange(of: model.selectedPageIndex)` to 1-line `targetPageIndex` check. `ExpandedScriptEditor`: compute single-page breakdown for live `draft` (consistent with its single-page header), render compact `SectionRuntimeBudgetBar` above `BracketHighlightingTextEditor`, and jump directly to `# Headings` on the current page without touching `ExpandedScriptEditorDraftPolicy`. |
| `Textream/TextreamTests/SectionRuntimeBudgetTests.swift` *(new)* | macOS `XCTest` suite: ATX parsing, CommonMark edge cases, Bidi/Zalgo sanitization, CJK & `[bracket]` parity with `PromptScript`, half-second rounding boundaries, 0-word stubs, `shouldDisplayBar` truth table, `SectionBarLayoutSolver` geometry/cap-line/NaN invariants, `SectionFocusTargetResolver` & hosted `NSWindow` `HighlightingTextEditor.Coordinator.performFocus` (`selectRange: false` & `true`, empty buffer, `NSNotFound`, surrogate split, IME), `SectionBreakdownCache` incremental hits, off-MainActor `Task.detached`, and `#if !DEBUG` / Debug-bounded 50k-word + adversarial `#`/`**` perf tests. |
| `Textream/TextreamiOSTests/SectionRuntimeBudgetIOSTests.swift` *(new)* | iOS Swift Testing (`@Test`) suite: off-MainActor `nonisolated` breakdown & layout tests, `AppModel` live reactivity on script edit / preset switch / WPM change, and hosted `UIWindow` `BracketHighlightingTextEditor.Coordinator.performFocus` tests (`selectRange: false` & `true`, `!isFirstResponder`, `onSelectionHasTextChanged(false, nil)`, `onConsumeFocusRequest`, empty buffer, surrogate boundary, IME marked text). |

---

## 3. Existing Code Reused (and Why Close Matches Don't Fit)

- **Reused:**
  - `Unicode.Scalar.isPromptCJK` (`Textream/Shared/PromptTextProcessor.swift`) — exact CJK scalar definition for 0.5 word-equivalent weighting.
  - `ScriptMetrics.formattedDuration`, `ScriptMetrics.clampedWPM`, `ScriptMetrics.defaultWPM` (`Textream/Shared/ScriptLibrary.swift`).
  - `CreatorPreset.targetDurationSeconds` (`Textream/Shared/CreatorPreset.swift`) — single source of truth for preset caps (60s Shorts cap).
  - `DantePalette` (`Textream/Shared/DanteTheme.swift`) — studio canvas/surface/border/text/statusDanger/statusWarningText tokens.
  - `SpeakabilityFocusRequest` & `SpeakabilityUTF16Range` (`Textream/Shared/SpeakabilityAnalyzer.swift`) & editor `performFocus` pipelines (`HighlightingTextEditor.swift`, `BracketHighlightingTextEditor.swift`).
- **Close matches NOT reused directly:**
  - `PromptScript(text)` inside `ScriptMetrics.measure` / `sectionBreakdown` — executes 8–10 full-text passes including O(N²) `findBoldMatches` and `NSRegularExpression` stage-cue scans; replaced by strictly-O(N) regex-free `SectionRuntimeScanner` verified for parity in unit tests.
  - `DantePalette.speakerPalette` — contains crimson (`#991B1B`) and amber (`#8A3C04`) tokens that collide visually with over-budget `statusDanger`/`statusWarningText` (1.28:1 contrast); replaced by a dedicated cool/neutral categorical palette in `SectionRuntimeBudgetBar`.
  - `TalkingPointsParser` (`TalkingPointsDeck.swift`), `AudioInformedScriptMetrics`, `MultiTakeModels.parseHeading` — different domain semantics or iOS-only.

---

## 4. Ordered Implementation Steps

1. **Create `Textream/Shared/SectionRuntimeBudget.swift`**
   - Implement strictly-O(N) regex-free `SectionRuntimeScanner` (ATX headings, Bidi/Zalgo title sanitizer, balanced `[...]` cue skipping, whitespace/CJK tokenization, UTF-16 offset tracking without copying `[Character]` or `[Int]` tables).
   - Implement `SectionDurationSegment`, `SectionDurationBreakdown`, `ParsedPageSections`, `SectionBreakdownCache`, and `extension ScriptMetrics { sectionBreakdown(...) }`.
   - Implement `SectionBarLayoutSolver` (segment width allocation, segment capping at 48, exact interpolated visual cap-line X, finite non-negative bounds) and `SectionFocusTargetResolver` + spoken VoiceOver duration formatter.
   - Annotate all types, inits, and methods `nonisolated` and `Sendable`; keep `Foundation`-only.
2. **Delegate `ScriptMetrics.measure` in `Textream/Shared/ScriptLibrary.swift` to `SectionRuntimeScanner`**
   - Keep `ScriptMetrics` stored fields and public API 100% unchanged; eliminate `pages.joined(separator: "\n\n")` and cross-page `[` cue leakage.
3. **Extend `SpeakabilityFocusRequest` (`SpeakabilityAnalyzer.swift`) and update macOS/iOS `performFocus`**
   - Append defaulted `selectRange: Bool = true`, `targetPageIndex: Int? = nil`, `documentIdentity: String? = nil` to `SpeakabilityFocusRequest.init`.
   - Update `HighlightingTextEditor.swift` and `BracketHighlightingTextEditor.swift` to unmark IME on document switch, validate `documentIdentity` and IME state, use `SectionFocusTargetResolver` + composed-character boundary snapping + layout prep, and report selection state accurately for both `selectRange: true` and `false`.
4. **Create `Textream/Shared/SectionRuntimeBudgetBar.swift`**
   - Implement thin, `Equatable`, macOS 14+ / Swift 5.9 compatible SwiftUI view with `Canvas`-rendered stacked bar + tap hit-testing, cool/neutral categorical palette, non-color over-budget hatch & cap line, `LazyHStack` legend chips inside `ScrollViewReader`, hover cross-highlighting + tooltips on macOS, Dynamic Type / Increased Contrast / Reduced Motion support, and single-stop VoiceOver accessibility.
5. **Integrate into macOS `ContentView.swift`**
   - Wire `SectionBreakdownCache`, direct `activeTargetWPM`, external-file preset isolation, centered `maxWidth: 820` `SectionRuntimeBudgetBar` placement in `editorCanvas`, `jumpToSection(_:)` (stopping `tableRead` & dictation), and 1-line `.onChange(of: service.currentPageIndex)` preservation.
6. **Integrate into iOS `RootView.swift` (`editorPanel` & `ExpandedScriptEditor`)**
   - Wire `SectionBreakdownCache`, compact `SectionRuntimeBudgetBar` placement, `jumpToSection(_:)` with bounds & `activeScript` guard + `tableRead.stop()` + VoiceOver announcement, 1-line `.onChange(of: model.selectedPageIndex)` preservation, and single-page `draft` bar inside `ExpandedScriptEditor`.
7. **Add comprehensive unit tests (`SectionRuntimeBudgetTests.swift` & `SectionRuntimeBudgetIOSTests.swift`)**
   - Cover every AC, CommonMark & Bidi/Zalgo edge case, rounding/parity boundary, layout/cap-line math, hosted `NSWindow`/`UIWindow` `performFocus` (both modes), off-MainActor Swift 6 concurrency, `AppModel` reactivity, and Release/Debug-calibrated 50k-word + adversarial performance tests.
8. **Verify, run independent engineering review, generate narrated PR video evidence, and open draft PR**
   - Run `python3 -B tooling/guardrails/cli.py static` and `python3 -B -m unittest discover -s tests -p 'test_*.py' -v`.
   - Run mandatory independent code review (`senior-code-critic`, `review-changes`, `ponytail-review`, SwiftUI/UI specialist) on the final implementation diff.
   - Generate narrated PR video evidence (`tooling/pr-video-evidence/cli.py`), open draft PR with `"Closes #41"` and full evidence block, and monitor GitHub Actions macOS/iOS CI (`ci-apple.yml`, `ios-tests.yml`, `guardrails.yml`, `pr-video-evidence.yml`).

---

## 5. Test Plan (Mapped to Acceptance Criteria)

| Acceptance Criterion | Automated Tests / Verification |
| --- | --- |
| **AC-1: Live updates on edit & WPM change** | `SectionRuntimeBudgetTests`: verify `ScriptMetrics.sectionBreakdown` updates immediately on text edit and WPM change (90–240 WPM + clamping), matches `PromptScript` spoken word/CJK/bracket counts, handles multi-page + `# Heading` + preamble + 0-word stubs, verifies `SectionBreakdownCache` incremental page re-scan & O(segments) WPM re-projection, and validates `shouldDisplayBar` truth table. `SectionRuntimeBudgetIOSTests`: verify live `AppModel` updates on `model.script`, `model.apply(preset:)`, and `model.setActiveTargetWPM(_:)` plus off-MainActor `nonisolated` execution. |
| **AC-2: Clicking/tapping segment scrolls directly to page/heading** | `SectionRuntimeBudgetTests` & `SectionRuntimeBudgetIOSTests`: verify exact UTF-16 `NSRange` accuracy across ASCII, `🎬`, ZWJ emoji `👨‍👩‍👧‍👦`, combining marks, `\r\n`, and EOF headings; test `SectionFocusTargetResolver` and hosted `NSWindow`/`UIWindow` `performFocus` for BOTH `selectRange: false` (zero-length caret, `hasSelection == false`, `!isFirstResponder` on iOS, empty buffer, surrogate boundary, `NSNotFound`, IME refusal, `onConsumeFocusRequest`, `documentIdentity` mismatch) and `selectRange: true` (Speakability regression protection); test repeat-tap fresh UUID & cross-page `targetPageIndex` preservation/cancellation. |
| **AC-3: Flags sections exceeding target preset duration (e.g., 60s Shorts cap)** | `SectionRuntimeBudgetTests`: test Shorts 60s cap at 55s (0 flagged), 60.0s (0 flagged), 60.4s (0 flagged, `budgetCapFraction == nil`), 60.5s (`61s`, flagged, `overBudgetSeconds == 1`), 75s (crossing + subsequent non-empty sections flagged, 0-word trailing heading NOT flagged), 90s single `# Hook` flagged, `targetDurationSeconds == nil` & `<= 0` (0 flagged), exact parity with `ScriptMetrics.measure`, `SectionBarLayoutSolver` visual cap-line X alignment inside crossing segment rect, and segment capping at 48. |
| **Security, Perf & Repo Guardrails** | Bidi/Zalgo title sanitization tests; 50k-word / 50-page / 200-heading + adversarial `**` / `#` scaling tests (`#if !DEBUG` Release gate + Debug ceiling + O(N) scaling ratio + Cocoa-bridged `NSString`); `python3 -B tooling/guardrails/cli.py static`; `python3 -B -m unittest discover -s tests -p 'test_*.py' -v`; GitHub Actions `ci-apple.yml`, `ios-tests.yml`, `guardrails.yml`, `pr-video-evidence.yml`; narrated PR video evidence. |

---

## 6. Risks & Rollback

### Risks
1. **Linux VM cannot run `xcodebuild` locally:** Swift compilation and Apple XCTest/Swift Testing suites must be verified via GitHub Actions `macos-26` + iOS Simulator runners after opening the draft PR. *Mitigation:* Double-check every Swift 5.9/6.0 signature, `nonisolated` annotation, macOS 14+ API availability, and `MemberImportVisibility` import before pushing, then monitor all CI workflows to green.
2. **Scanner parity edge cases vs `PromptScript`:** Any divergence on unusual punctuation/bracket/CJK text could cause subtle word-count differences. *Mitigation:* Write randomized/exhaustive parity tests in `SectionRuntimeBudgetTests` comparing `SectionRuntimeScanner` directly against `PromptScript` across Latin, CJK, emoji, bold, headings, and cues.
3. **Layout density on 375pt iPhone & 840pt macOS windows:** *Mitigation:* Keep bar ultra-compact (no duplicate preset pill, `Canvas` bar + single `LazyHStack` legend row), align macOS to `maxWidth: 820`, and adapt gracefully for Dynamic Type accessibility sizes.

### Rollback
- All changes are additive and isolated to `SectionRuntimeBudget.swift`, `SectionRuntimeBudgetBar.swift`, defaulted parameters on `SpeakabilityFocusRequest`, and thin wiring in `ContentView.swift` / `RootView.swift`.
- Zero persistence, sync, entitlement, or privacy manifest changes; reverting the PR cleanly restores prior behavior.

---

## 7. Council Review Decision Log

| Recommendation | Reviewer | Verdict | Reason |
| --- | --- | --- | --- |
| Fix `ExpandedScriptEditor` cross-page jump state machine, bounds safety, and header-metrics mismatch | Correctness | **Modify** | Keeping `ExpandedScriptEditor` single-page on `draft` eliminates all cross-page draft/sync corruption and aligns its bar with its single-page header. |
| Fix macOS/iOS `performFocus` for zero-length ranges, empty pages, IME `hasMarkedText()`, `ensureLayout`, and iOS `reportSelectionState` | Correctness | **Accept** | Prevents silent no-ops on empty/headingless pages, IME corruption, TextKit 1 layout mis-scrolls, and stuck `"Format Selection"` state. |
| Eliminate cross-page `[bracket]` cue divergence between `ScriptMetrics.measure(pages:)` and `SectionDurationBreakdown` | Correctness | **Accept** | Measuring per-page via shared scanner guarantees 100% AC-3 parity with header pills and prevents unclosed `[` from swallowing later pages. |
| Ensure `Textream/Shared/` compiles under Swift 6 strict `MainActor` AND `benchmarks/speech-tracking` (Swift 5.9 / macOS 14) | Correctness | **Accept** | Explicit `nonisolated` + macOS 14+ / `Foundation`+`SwiftUI`-only APIs prevent breaking `SpeechTrackingBench` and iOS Swift 6 CI. |
| Accumulate `cumulativeEffectiveWordEquivalents`, share `max(1, ...)` floor, `target <= 0 -> nil`, `budgetCapFraction = nil` when `!isOverBudget`, guard `0/0` NaN | Correctness | **Accept** | Eliminates IEEE-754 half-second drift, false cap lines at 60.4s, and NaN bar widths on outline-only scripts. |
| Guard cross-page focus against stranded state & script-switch leaks | Correctness | **Accept** | Solved cleanly via `targetPageIndex` + `documentIdentity` on `SpeakabilityFocusRequest` plus bounds & `activeScript` checks before arming. |
| Stabilize `SectionDurationSegment.id` (`"\(pageIndex)-\(sectionIndexInPage)"`) and bound preamble `utf16Range` to first line | Correctness | **Accept** | Prevents O(N) SwiftUI view teardown on keystrokes and avoids macOS `showFindIndicator` flashing multi-paragraph preambles. |
| Avoid quadratic `String.Index` slicing, redundant UTF-16 tables, untrimmed `pageTitles`, empty `pages: []` | Correctness | **Accept** | Single-pass streaming scanner with `String.Index` and trimmed `pageTitles` eliminates quadratic scans and handles empty arrays cleanly. |
| Replace `PromptScript`-backed measurement with strictly-O(N) regex-free word counter + caching (and debounced large-script task) | Security | **Modify** | Accepted strictly-O(N) regex-free scanner + incremental per-page cache; rejected async debounce because single-page scan is `< 2 ms` and synchronous updates feel instant. |
| Harden `performFocus` against `NSNotFound`/negative/out-of-bounds, surrogate splits, empty buffers, macOS IME | Security | **Accept** | Prevents Obj-C `NSRangeException` crashes and CJK IME corruption during async focus execution. |
| Cap rendered bar segments (prevent 5,000-heading SwiftUI DoS) & use `LazyHStack` | Security | **Accept** | Capping bar at 48 segments (+ coalesced tail) + `LazyHStack` legend prevents MainActor hangs and broken VoiceOver trees. |
| Sanitize & bound heading/page titles against Bidi spoofing, control chars, and Zalgo diacritics | Security | **Accept** | Stripping Bidi/control chars and bounding by Character (`<= 80`) AND scalar/UTF-16 (`<= 128`) prevents timestamp spoofing and CoreText DoS. |
| Guard against integer overflow (`targetDurationSeconds <= 0`), divide-by-zero, and `Double -> Int` traps | Security | **Accept** | Normalizing `target <= 0` to `nil` and clamping finite floats prevents signed overflow and CoreGraphics traps. |
| Add strict index/slice bounds checks and cross-script invalidation for `bodyStartCharIndex`, page jumps, and draft substitution | Security | **Accept** | Prevents out-of-bounds traps on EOF headings and concurrent page deletion; cross-script invalidation handled via `documentIdentity`. |
| Maintain `Shared/` platform-import purity, static guardrail ratchets, and no script-content logging | Security | **Accept** | Required by `tooling/guardrails/static_guardrails.py` and creator privacy policy. |
| Replace `PromptScript` instantiation with lightweight single-pass spoken-word scanner | Performance | **Accept** | Eliminates 8–10 full-text passes and hundreds of thousands of transient allocations per keystroke. |
| Eliminate duplicate `activeMetrics` + `activeSectionBreakdown` parsing in SwiftUI `body` & cache breakdown | Performance | **Modify** | Accepted `SectionBreakdownCache` + direct `activeTargetWPM` read; rejected `Task.detached` debounce as unnecessary with incremental `< 2 ms` scan. |
| Separate per-page structural parsing from WPM/preset projection (incremental page cache) | Performance | **Accept** | Makes typing `O(page_k)` and WPM slider dragging `< 0.1 ms` `O(segments)` arithmetic. |
| Remove `utf16Range.location` from `SectionDurationSegment.id` | Performance | **Accept** | Prevents destroying and recreating downstream segment/legend views on every keystroke. |
| Avoid `GeometryReader` layout churn & eager 200-view `HStack`s (`Canvas` + `LazyHStack` + `Equatable` leaf + no typing width animation) | Performance | **Accept** | Eliminates 2-pass geometry jitter and redundant re-evaluations on caret moves. |
| Eliminate O(N) `[Character]` / `[Int]` heap allocations and `pages.joined` | Performance | **Accept** | Single-pass `String.Index` + running `utf16Offset` cuts transient memory from megabytes to O(headings). |
| Add concrete large-script performance regression tests (50k words / 50 pages / 200 headings) | Performance | **Accept** | Added Release/Debug-calibrated cold, incremental, and WPM-projection perf tests. |
| Commit/unmark IME marked text before page switch & guard `hasMarkedText()` on macOS `performFocus` | Failure Modes | **Accept** | Prevents old-page IME commits from silently overwriting the destination page. |
| Prevent `ExpandedScriptEditor` cross-page draft/sync corruption, state leaks, and out-of-bounds crash | Failure Modes | **Modify** | Resolved completely by keeping `ExpandedScriptEditor` scoped to single-page `draft`. |
| Guard `SectionRuntimeBudgetBar` against `0/0` NaN, `target/0` Infinity, zero/negative width, unnormalized min-width overflow | Failure Modes | **Accept** | Encapsulated in pure, unit-tested `SectionBarLayoutSolver`. |
| Scope `SpeakabilityFocusRequest` with `documentIdentity` and harden cross-page lifecycle | Failure Modes | **Accept** | Prevents stale async focus requests from firing on a different script or page. |
| Handle empty pages, zero-length ranges, surrogate boundaries in `performFocus`, and fix iOS `reportSelectionState` | Failure Modes | **Accept** | Ensures headingless/empty page jumps work cleanly and never leave `"Format Selection"` stuck on. |
| Stop active macOS dictation & clear `dictationCaretPosition` before jumping | Failure Modes | **Accept** | Prevents dictation caret yank from overriding section jump and avoids corrupting active dictation. |
| Isolate external `.dante` files (`service.currentFileURL != nil`) from background library preset | Failure Modes | **Accept** | Prevents an unrelated library Shorts preset from falsely flagging a long standalone `.dante` file. |
| Bounds-check `segment.pageIndex` on tap before switching pages (macOS & iOS) | Failure Modes | **Accept** | Prevents stale segment taps from indexing out-of-bounds or clamping to the wrong page after deletion. |
| Stop active `TableReadController` playback on segment jump (macOS & iOS) | Failure Modes | **Accept** | Prevents Table Read playback ticks from immediately yanking the editor back away from the jumped section. |
| Verify `ScriptMetrics.measure(pages:)` vs `sectionBreakdown(pages:)` parity for unclosed `[` cues | Failure Modes | **Accept** | Both now use identical per-page scanning. |
| Align `ExpandedScriptEditor` header word/duration readout with bar | Failure Modes | **Accept** | Both measure single-page `draft`, guaranteeing exact agreement. |
| Keep macOS `editorCaretPosition` synchronized when `selectRange == false` | Failure Modes | **Accept** | Ensures subsequent dictation inserts at the jumped section rather than the pre-jump caret. |
| Replace unconditional `< 15 ms` perf assertion with `#if !DEBUG` Release gate + Debug ceiling + O(N) scaling ratio + Cocoa-bridged & adversarial `#` tests | Test Coverage | **Accept** | Prevents deterministic CI failure under Debug `-Onone` while catching real algorithmic regressions. |
| Add explicit unit tests for BOTH `selectRange: false` and `selectRange: true` in macOS & iOS `performFocus` | Test Coverage | **Accept** | Verifies caret jump, selection clearing, responder policy, IME refusal, and zero Speakability regression. |
| Test `ExpandedScriptEditor` cross-page draft commit & `ExpandedScriptEditorDraftPolicy` | Test Coverage | **Modify** | Since `ExpandedScriptEditor` stays single-page, preserve `ExpandedScriptEditorDraftPolicy` untouched and test single-page breakdown consistency. |
| Test cross-page jump focus matching, cancellation, repeat-tap, and invalid-page-index transitions | Test Coverage | **Accept** | Covers repeat-tap fresh UUIDs, wrong-page cancellation, and stale page bounds checks. |
| Close CommonMark, half-second rounding, 0-word, ZWJ emoji, and defensive input boundary tests | Test Coverage | **Accept** | Ensures complete non-tautological coverage of parser and budget math edge cases. |
| Test `shouldDisplayBar` truth table, `budgetCapFraction`, palette wrap-around, VoiceOver strings, and iOS `AppModel` reactivity | Test Coverage | **Accept** | Directly tests AC-1 and AC-3 reactivity and UI model invariants. |
| Add explicit off-MainActor Swift 6 `nonisolated` concurrency tests | Test Coverage | **Accept** | Catches accidental `@MainActor` isolation regressions under Swift 6 strict concurrency. |
| Use hosted `NSWindow` / `UIWindow` harnesses for `performFocus` tests | Test Coverage | **Accept** | Prevents silent no-ops on unhosted text views. |
| Replace duplicated `pendingSectionFocus` state machine with `targetPageIndex` + `documentIdentity` on `SpeakabilityFocusRequest` | Simplicity | **Accept** | Eliminates redundant state machines across 3 views in favor of a 1-line `.onChange` guard. |
| Keep `ExpandedScriptEditor` single-page (`draft` alone) | Simplicity | **Accept** | Matches existing single-page header, avoids fragile draft-commit/sync choreography, keeps diff minimal. |
| Shrink heading metadata & avoid per-section substring `PromptScript` slicing | Simplicity | **Accept** | Superseded by single-pass `SectionRuntimeScanner` with zero unnecessary fields or intermediate types. |
| Drop `utf16Range.location` from `SectionDurationSegment.id` | Simplicity | **Accept** | Cleaner and prevents SwiftUI identity churn. |
| Avoid reading `activeMetrics.targetWPM` inside `activeSectionBreakdown` or double-evaluating | Simplicity | **Accept** | Eliminates redundant full-script parses in `editorCanvas`. |
| Remove speculative `DanteScript.sectionDurationBreakdown` and stored cumulative fields | Simplicity | **Modify** | Dropped unused `DanteScript` overload; kept only minimal segment properties needed by bar, tooltips, and tests. |
| Explicitly annotate all new `Shared/` types, inits, and methods `nonisolated` | API/Contract | **Accept** | Required for `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` on iOS Swift 6. |
| Keep `SectionRuntimeBudgetBar.swift` macOS 14+ / Swift 5.9 compatible with guarded imports | API/Contract | **Accept** | Required by `benchmarks/speech-tracking/Package.swift` symlink. |
| Keep `HighlightingTextEditor.Coordinator.clampedRange` unchanged; handle zero-length in `performFocus` & fix selection callbacks | API/Contract | **Accept** | Preserves temporary-attribute cleanup callers that depend on `nil` for zero-length ranges. |
| Append defaulted params to `SpeakabilityFocusRequest.init` & keep editor memberwise inits untouched | API/Contract | **Accept** | Preserves 100% source compatibility with existing callers and tests. |
| Align `max(1, ...)` rounding floor, `target <= 0`, `pages: []`, `pageTitles` bounds | API/Contract | **Accept** | Matches `ScriptMetrics.measure` and `DanteScript.titleForPage(at:)` contracts. |
| Preserve `DanteScript` Codable/sync layout & remove `targetDurationSeconds` default-`nil` ambiguity | API/Contract | **Accept** | Zero Codable/sync changes; unused `DanteScript` overload removed. |
| Document per-page `[bracket]` isolation & UTF-16 coordinate-space invariants | API/Contract | **Accept** | Prevents future caller confusion on emoji/surrogate offsets. |
| Preserve `ExpandedScriptEditorDraftPolicy.shouldCommitDraft` untouched | API/Contract | **Accept** | Kept completely untouched since `ExpandedScriptEditor` stays single-page. |
| Dedicated cool/neutral categorical palette + non-color over-budget cues (hatch, warning icon, >= 2pt gaps, Increased Contrast) | UX | **Accept** | Eliminates red/amber collision with `speakerPalette` and satisfies WCAG 1.4.1 & 1.4.11. |
| Prevent vertical chrome bloat on compact iOS `editorPanel` / `ExpandedScriptEditor` & remove duplicate budget pills | UX | **Accept** | Preserves writing lines on 375pt iPhones and avoids repeating the header's `"Fits 60s"` pill. |
| Fix iOS touch targets, 0-word stubs in legend, and visual cap-line X interpolation inside laid-out rects | UX | **Accept** | Keeps every section reachable on touch and ensures cap marker never lands on the wrong segment. |
| Add active page/section indication + `ScrollViewReader` auto-scroll | UX | **Modify** | Accepted `activePageIndex` + macOS `editorCaretPosition` + iOS active page/last-jumped chip + `ScrollViewReader`; deferred live iOS caret binding to follow-up to preserve `BracketHighlightingTextEditor` init. |
| Provide visible & spoken jump confirmation on iOS and Reduce Motion | UX | **Modify** | Accepted VoiceOver announcements on macOS & iOS + active chip highlight + scroll; deferred animated iOS heading-flash UIView overlay to follow-up. |
| Eliminate duplicate VoiceOver traversal stops & format spoken durations ("14 seconds") | UX | **Accept** | Cuts VoiceOver swipe count in half and avoids ambiguous `"0:14"` speech. |
| Reconcile conflicting single-page vs multi-page totals in `ExpandedScriptEditor` | UX | **Accept** | Both header and bar measure single-page `draft`. |
| Enforce platform-aware Dynamic Type (`AX1`–`AX5`) & narrow macOS (~600pt) layout | UX | **Accept** | Uses Dynamic Type text styles + `@ScaledMetric` + adaptive accessibility sizing. |
| Align macOS bar to centered `maxWidth: 820` column & cross-highlight on hover with rich tooltip | UX | **Accept** | Matches `HighlightingTextEditor` reading column and gives full untruncated section details on hover. |
| Extract pure model to `Textream/Shared/SectionRuntimeBudget.swift` & make `spokenWordStats` internal (and update `AudioInformedScriptMetrics`) | Maintainability | **Modify** | Accepted dedicated file & internal helper; deferred unifying `AudioInformedScriptMetrics.swift` to follow-up to stay strictly within Issue #41 scope. |
| Extract shared `SectionJumpCoordinator` instead of duplicating `pendingSectionFocus` | Maintainability | **Modify** | Superseded by simpler `targetPageIndex` + `documentIdentity` on `SpeakabilityFocusRequest` + shared `SectionFocusTargetResolver`. |
| Centralize focus-target range clamping & caret-vs-selection resolution in a shared pure helper | Maintainability | **Accept** | Eliminates macOS/iOS `performFocus` drift and makes every edge case directly unit-testable in `Shared/`. |
| Keep `ContentView.swift` & `RootView.swift` diffs razor-thin | Maintainability | **Accept** | Keeps both large host views clean and avoids Swift type-checker pressure. |
| Rename `SpeakabilityFocusRequest` to `EditorFocusRequest` + `typealias` | Maintainability | **Reject** | Unnecessary cross-file rename churn outside Issue #41 scope; logged as follow-up. |
| Keep `SectionRuntimeBudgetBar.swift` thin (`Foundation` + `SwiftUI`) with pure helpers in model file | Maintainability | **Accept** | Keeps formatting, layout math, and VoiceOver strings unit-testable across platforms. |
| Document UTF-16 coordinate-space invariants clearly | Maintainability | **Accept** | All public jump ranges use UTF-16 `NSRange` exclusively, documented explicitly. |

### Follow-Ups (Explicitly Deferred Out of Scope)
1. **Unify `AudioInformedScriptMetrics` spoken-word loop** with `ScriptMetrics.spokenWordStats` (`Textream/Shared/AudioInformedScriptMetrics.swift`).
2. **Rename `SpeakabilityFocusRequest` -> `EditorFocusRequest`** with a dedicated domain-neutral file and `SelectionBehavior` enum.
3. **Live iOS caret-tracking sync** from `BracketHighlightingTextEditor` back to `SectionRuntimeBudgetBar` so moving the iOS cursor manually highlights the active `# Section` chip in real time.
4. **Animated non-destructive heading-flash overlay on iOS** (`BracketHighlightingTextEditor`) when jumping to a heading already visible on screen while `!isFocused`.
5. **Custom per-section time budgets** (e.g., `# Hook (15s)` inline overrides or user-configurable preset runtime caps).
