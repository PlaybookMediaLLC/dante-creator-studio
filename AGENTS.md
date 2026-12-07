# Engineering & Agent Verification Policy — Dante for Creators

This repository (`PlaybookMediaLLC/textream`, **Dante for Creators**) enforces a permanent, evidence-driven engineering verification workflow across every branch, pull request, coding agent, and model.

---

## 1. Repository Architecture & Existing Infrastructure

| Surface | Path | Verification / Capture |
| --- | --- | --- |
| Shared Swift core (Smart Follow, Script Library, Presets, Sync, Exports, Protocols) | `Textream/Shared/` | `xcodebuild test` (`TextreamTests`, `TextreamiOSTests`), speech-tracking benchmark |
| macOS app (`Textream` scheme, Universal `arm64 + x86_64`, App Sandbox + Hardened Runtime) | `Textream/Textream/` | `TextreamTests`, `TextreamUITests`, `DanteScreenshotCaptureTests.swift` |
| iOS / iPadOS app (`TextreamiOS` scheme, iOS 26.0+) | `Textream/TextreamiOS/` | `TextreamiOSTests`, iOS Simulator (`xcrun simctl`), `.github/workflows/capture-screenshots.yml` |
| Browser Monitor & Director Console web surfaces | `Textream/Textream/BrowserServer.swift`, `DirectorServer.swift` | Playwright capture against live server or isolated harness |
| Marketing & Creator Guide web site | `web/` (`web/src/routes/index.tsx`, `docs/index.tsx`, `support.tsx`, `privacy.tsx`, `ios.tsx`) | `npm --prefix web run test`, Playwright E2E, `python3 -B tooling/guardrails/cli.py all` |
| Static, bundle & benchmark guardrails | `tooling/guardrails/` | `python3 -B tooling/guardrails/cli.py all` |
| Release signing & notarization scripts | `Textream/build.sh`, `.github/workflows/release.yml`, `fastlane/` | `python3 -B -m unittest discover -s tests -p 'test_release_signing.py' -v` |
| Speech-tracking & desktop benchmarks | `benchmarks/speech-tracking/`, `benchmarks/desktop/` | `go run run.go -check`, `go run run.go micro` |
| Engineering PR video verification pipeline | `tooling/pr-video-evidence/` | `npm run devx:video-evidence` / `python3 tooling/pr-video-evidence/cli.py` |

### Preserved Assets & Non-Duplication Rules
- **Preserve silent marketing media:** `docs/video.mp4` and `docs/video.gif` are silent marketing assets. Do **not** alter, replace, or apply engineering verification duration/narration constraints to marketing media.
- **Integrate with existing capture tooling:** macOS/iOS static screenshot captures live in `Textream/TextreamTests/DanteScreenshotCaptureTests.swift` and `.github/workflows/capture-screenshots.yml`. Narrated engineering PR verification extends this infrastructure through `tooling/pr-video-evidence/` (profile: `engineering-verification`) rather than creating conflicting capture stacks.
- **Architectural invariants:** Never weaken App Sandbox entitlements, Developer ID signing / Apple notarization gates (`REQUIRE_NOTARIZATION=1`), privacy manifests (`PrivacyInfo.xcprivacy`), or speech-tracking benchmark regression thresholds.

---

## 2. Mandatory Implementation, Independent Review & Narrated Video Evidence

**Every implementation thread — across every branch, contributor, agent, and model — MUST execute the `pr-video-evidence` skill (`.agents/skills/pr-video-evidence/SKILL.md`) before declaring implementation work complete or marking a pull request ready for review.**

### 2.1 Independent Engineering Review (Mandatory Before Video & PR Readiness)
Every substantive implementation MUST undergo independent engineering review before generating final readiness evidence:
1. **Mandatory core review roles** (dispatch as independent subagents):
   - `senior-code-critic` — implementation correctness, architectural integrity, security, performance, concurrency, error handling, maintainability, and test quality.
   - `review-changes` — structural and blast-radius analysis (changed functions, callers/callees, affected execution flows, shared dependencies, coverage gaps; uses code-graph tooling if available, otherwise explicit source-based impact analysis).
   - `ponytail-review` — simplicity and production-quality evaluation in strict priority order: (1) correctness, (2) safety (macOS/iOS sandbox, entitlements, signing, privacy, secrets), (3) behavior under production load, (4) adequate testing, (5) performance, and (6) simplicity.
2. **Domain specialists** (dispatch according to affected surface):
   - SwiftUI / UI / Accessibility specialist for macOS or iOS view changes.
   - Speech / Audio / Performance specialist for `PromptMatcher`, `LocalSpeechEngine`, `SpeechRecognizer`, or `benchmarks/`.
   - Networking / Security specialist for `BrowserServer`, `DirectorServer`, `OBSWebSocketClient`, `dante://` deep links, or CI secrets.
   - Web / Docs / DevX specialist for `docs/`, `tooling/`, or `.github/workflows/`.
3. **Separation of duties:**
   - The implementing agent MUST NOT be the sole reviewer of its own implementation.
   - Review-only subagents MUST NOT recursively initiate the full implementation or video-recording workflow.
   - Consolidate all findings, resolve every blocking defect, and return corrections for independent re-review before recording final PR video evidence.

### 2.2 Mandatory Verification Procedure (Every Pull Request)
For every pull request:
1. **Inspect scope:** Review the original task, acceptance criteria, implementation diff, and all affected functionality.
2. **Run actual implementation:** Start the actual application or target surface from the proposed implementation in an isolated environment with seeded test data. Never use simulated UIs or reconstructed mockups.
3. **Execute applicable automated tests:**
   - Python / tooling / signing tests: `python3 -B -m unittest discover -s tests -p 'test_*.py' -v`
   - macOS unit tests (on macOS): `xcodebuild test -project Textream/Textream.xcodeproj -scheme Textream -destination 'platform=macOS' -only-testing:TextreamTests CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM="" CODE_SIGN_STYLE=Manual`
   - iOS unit tests (on macOS): `xcodebuild test -project Textream/Textream.xcodeproj -scheme TextreamiOS -destination 'platform=iOS Simulator,...' -only-testing:TextreamiOSTests CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM="" CODE_SIGN_STYLE=Manual`
   - Speech-tracking gate (when speech/matcher files change): `cd benchmarks/speech-tracking && go run run.go -check`
   - Desktop micro benchmark (when macOS rendering/broadcast files change): `cd benchmarks/desktop && go run run.go micro`
   - If a platform-specific suite cannot execute in the current host (for example, `xcodebuild` on a Linux VM), record the exact platform limitation explicitly in the evidence manifest and verify via GitHub Actions macOS runners — never claim a skipped test passed.
4. **Generate narrated video evidence:** Invoke `.agents/skills/pr-video-evidence/SKILL.md` and run `tooling/pr-video-evidence/cli.py` (or `npm run devx:video-evidence`) to produce a narrated, visually annotated MP4 demonstrating the actual running implementation.
5. **Review the rendered recording:** Inspect `ffprobe` streams, verify extracted scene keyframes visually, check readability, captions, audio synchronization, and ensure zero secrets or sensitive data appear.
6. **Deliver evidence:**
   - Attach/deliver the playable MP4 video, consolidated engineering review report, and verification results in the active review thread.
   - Include an accessible video link and the machine-readable `pr-video-evidence` metadata block (generated by `cli.py markdown`) in the pull request description.
7. **Readiness gate:** Mark the pull request ready for review **only** after independent review, applicable automated tests, and narrated video evidence all pass for the exact head commit SHA. Keep incomplete or blocked pull requests in **draft**.

---

## 3. Video Production & Narration Standards

- **Real running application only:** Use Playwright (`tooling/pr-video-evidence/playwright_capture.py`) for web, LAN Remote/Director, and live terminal/verification surfaces, or native macOS / iOS Simulator capture (`xcrun simctl io recordVideo` / `screencapture`) ingested via `cli.py narrate`. Never submit mockups or fake screens.
- **Required visual & audio elements:**
  - Clear, synchronized spoken narration.
  - Visible cursor movements and click indicators (for interactive UI demos).
  - Bounding boxes or highlights around relevant interface elements.
  - Legible burned-in captions plus SRT and WebVTT caption sidecars.
  - Smooth, restrained zooming where necessary for readability.
  - Actual user interactions and observed results, including relevant error states and edge cases.
  - Explicit demonstration of each acceptance criterion.
- **Technical specification:**
  - Container/codecs: **MP4** with **H.264** (`libx264`, `yuv420p`, `+faststart`) video and **AAC** audio.
  - Resolution & frame rate: **1920 × 1080 at 30 fps** by default.
  - Duration: Concise, typically **30–120 seconds** for a straightforward change; split larger implementations into multiple focused recordings.
  - **No** background music, promotional language, unnecessary transitions, or decorative animations.
- **Text-to-Speech (TTS) & Human Voice Quality:**
  - Narration MUST sound like a natural, calm human engineer — never robotic, clipped, or rushed.
  - Default local provider: full-precision **FP32 Kokoro ONNX** (`kokoro-v1.0.onnx` via `kokoro-onnx`) with natural blended neural voice (`af_heart:0.65+af_bella:0.35`), calm conversational pace (`0.98`), natural sentence/clause pauses, spoken acronym normalization (keeping captions verbatim), and broadcast `-16 LUFS` audio mastering.
  - Local fallback on macOS: enhanced/neural `macos-say` voices.
  - Optional approved cloud neural TTS fallback (`openai` `gpt-4o-mini-tts` via `OPENAI_API_KEY`) only when explicitly requested via `--tts-provider openai`.
  - Robotic `espeak-ng` is **never** selected automatically and is rejected by `pr-video-evidence` CI unless an explicit `tts.fallback_reason` is documented.
- **Narration standards:**
  - Explain: (1) what was broken or missing, (2) what changed, (3) how the new behavior works, (4) what happens on user interaction, (5) which acceptance criteria are being demonstrated, and (6) any limitations or outstanding concerns.
  - Strictly describe **observed behavior**. Never claim an operation succeeded unless verified.
  - Synchronize spoken narration directly with the visible action and highlight; never narrate a feature while showing an unrelated screen.

---

## 4. Evidence Integrity, Security & Non-UI Changes

- **Mandatory metadata** (stored in `manifest.json` and embedded in the PR description):
  - Repository and branch
  - Exact head commit SHA (`commit_sha`)
  - Pull request number (once assigned)
  - Capture timestamp (UTC ISO-8601)
  - Application route / target surface
  - Test environment
  - Acceptance criteria
  - Assertion and test suite results
  - Independent review summary (reviewers, blocking defects resolved)
- **Preserved artifacts** (retained in `.pr-evidence/<run-id>/` and/or review thread artifacts, **never** committed to Git):
  - Raw footage (`.webm` / `.mov`)
  - Final rendered `.mp4`
  - Transcript (`.txt`), SRT (`.srt`), and WebVTT (`.vtt`) captions
  - Playwright trace (`trace.zip`) when browser-captured
  - Extracted scene keyframes for visual QA
- **Security & hygiene:**
  - Never expose credentials, tokens, Apple certificates/passwords, API keys, financial data, or real customer data.
  - **Never commit binary recording artifacts** (`.mp4`, `.mov`, `.webm`, `.wav`, `.m4a`, trace `.zip`) to the repository. `.gitignore` excludes `.pr-evidence/` and `artifacts/pr-evidence/`, and the `pr-video-evidence` CI check rejects newly committed media artifacts.
- **Backend, Swift core, and infrastructure changes:**
  - Demonstrate behavior via real terminal recordings, API/CLI invocations, unit/contract/benchmark test runs, or structured verification dashboards rendered through the same narrated MP4 pipeline (`tooling/pr-video-evidence/scenarios/terminal_verification.py`).
  - For genuinely non-demonstrable changes (e.g., pure typo/license metadata edits), document an explicit `waiver` (`reason` + `equivalent_artifacts`) in the evidence manifest and PR description. Never silently skip verification.

---

## 5. Pull Request Feedback Loop & Merge Policy

When a human reviewer annotates a video or submits review comments:
1. Inspect every marked frame, timestamp, and associated comment.
2. Locate the corresponding implementation files.
3. Convert all feedback into concrete acceptance criteria.
4. Implement the corrections.
5. Repeat applicable independent reviews and rerun all relevant automated verification.
6. Generate a **new** narrated video against the **new head commit SHA**. Never reuse an earlier commit's recording as evidence that subsequent changes work.
7. Deliver the updated recording in the same review thread and update the PR description evidence block.
8. Explicitly list which review comments have been addressed and which remain outstanding.
9. Repeat until approved.

### Strict Enforcement Rules
- **GitHub Actions check:** `.github/workflows/pr-video-evidence.yml` runs the `pr-video-evidence` check on every pull request to validate evidence availability, commit SHA freshness, required metadata, independent review sign-off, binary-artifact cleanliness, and applicable test results.
- **Failure handling:** If the recording or verification pipeline fails, report the exact blocker, keep the PR in **draft**, and never fabricate evidence or bypass quality gates.
- **Merge authorization:** Never merge any pull request without explicit human authorization.

---

## 6. Studio UI Feature Placement Rule & Canonical Glossary (`#146`)

### 6.1 Permanent UI Feature Placement Rule
Every new UI feature PR MUST declare **one primary home** before writing view code:
- **Write (`⌘1`)** — distraction-free script editing (max 5 toolbar actions; creation & formatting tools live inside `New Script ▾` and `Format ▾`), collapsible Title & Thumbnail Packaging Header (`#44`, collapsed by default), and A/B Hook Variants strip (`#32`).
- **Rehearse (`⌘2`)** — Speakability checks, Table Read (`⌥⌘L`), Pronunciations (`⇧⌘P`), Practice Rehearsal, Pace Calibration (30s), Voiceover Studio (`⌥⌘V`), and subtle read-only Click Promise banner when packaged.
- **Film (`⌘3`)** — preflight summary, subtle read-only Click Promise banner when packaged, opt-in `"Test Mic"`, per-take screen-share visibility, rig status, single `Start Prompter` (`⌘↩`) CTA, and live prompter HUD.
- **Review (`⌘4`)** — latest take summary, Recent Takes history (`⇧⌘T`), comparison, and caption/NLE exports (SRT, VTT, FCPXML, EDL, Premiere CSV).
- **Script Inspector (`⌥⌘I`)** — per-script properties (Title & Thumbnail summary mirror, Preset, Language, Target WPM, Project, Tags, Hooks, Linked Markdown file).
- **Settings (`⌘,`)** — 5 global categories (`General`, `Prompter`, `Voice`, `Connections`, `Shortcuts & Hardware`); zero global settings controls in main editor chrome.

### 6.2 Canonical Product Glossary
Use these exact terms across macOS, iOS, LAN web UIs, and Creator Guide docs:
| Canonical Term | Replaces | Notes |
| --- | --- | --- |
| **Script** | Document, `DOC` badge | User-authored teleprompter script |
| **Project** | Folder, Project Folder | Sidebar script grouping |
| **Start Prompter / Stop Prompter** | Start, Run, `▶ Go` | Primary teleprompter toggle |
| **Take** | Session | Recorded or completed read |
| **Smart Follow** | Word Tracking | Plain-language microcopy: `"voice-synced scrolling"` |
| **Classic Auto-Scroll** | Classic, Auto | Fixed-pace scrolling without microphone |
| **Browser Monitor** | Remote Connection | Local LAN teleprompter viewer |
| **Director Console** | Director Mode | Local LAN team/producer control surface |
| **iOS Studio Remote** | Mac Studio Remote | iPhone/iPad LAN remote control |
| **Speakability** | Raw score badge | Inline plain English (*"2 lines are hard to say"*); numeric score inside popover |


---

## Mandatory Golden Path Protection and Regression Verification

This repository enforces a permanent, executable Golden Path Protection, Formal Verification, and Regression Prevention system (`ADR-001` – `ADR-013`). Documentation alone never satisfies verification: every change MUST pass the executable registries, architectural rules, formal models, and regression suites corresponding to its direct and transitive impact.

### Canonical Sources of Truth

- **Golden Path Registry:** `verification/golden-paths.json` (authoritative map of `GP-01` – `GP-12`, owning modules, protected files, transitive dependencies, invariants, specs, and required tests/CI checks).
- **Business Invariant Registry:** `verification/invariants.json` (`INV-01` – `INV-16`, positive & negative verification requirements).
- **Formal Behavioral Specifications & Mapping:** `verification/specs/tla/` (TLA+ models + deliberately defective counterexample models) and `verification/specs/spec-map.json`.
- **Core Architectural ADRs:** `docs/adr/README.md` (`ADR-001` – `ADR-013`).
- **Dependency Graph & Incident Registry:** `verification/dependency-graph.json` and `verification/incidents.json` (workflow in `docs/verification/incident-regression-workflow.md`).
- **Quality Dashboard & Audit Risk Inventory:** `verification/reports/quality-dashboard.md` and `verification/audit/risk-inventory.json`.
- **Protected Verification Files (`.github/CODEOWNERS`):** `AGENTS.md`, `CLAUDE.md`, `.github/CODEOWNERS`, `.github/workflows/`, `tooling/guardrails/`, `tooling/pr-video-evidence/`, `verification/`, `docs/adr/`, `benchmarks/**/run.go`, `scripts/verify_*.py`, `scripts/generate_appcast.py`, `Textream/build.sh`, entitlements, `PrivacyInfo.xcprivacy`, and `web/src/server/urlPolicy.ts`.

### Determining Impact & Verification Commands

Run change-impact analysis before and after edits:
- Change-impact & tier selection: `python3 -B tooling/guardrails/cli.py impact --base-ref origin/master`
- Tier 0 (every change): `python3 -B tooling/guardrails/cli.py static` and `python3 -B tooling/guardrails/cli.py integrity --base-ref origin/master`
- Registry & ADR enforcement: `python3 -B tooling/guardrails/cli.py registry` and `python3 -B tooling/guardrails/cli.py arch`
- Formal TLA+ verification (TLC + counterexamples): `python3 -B tooling/guardrails/cli.py formal --require-tlc`
- Mutation testing (critical golden paths): `python3 -B tooling/guardrails/cli.py mutate`
- Full local guardrail suite (web + Python + Playwright E2E): `python3 -B tooling/guardrails/cli.py all`
- Engineering quality dashboard: `python3 -B tooling/guardrails/cli.py dashboard`

### Mandatory pre-implementation workflow

Before modifying application code, every coding agent MUST:
1. Read this `AGENTS.md` and any applicable directory-specific instructions.
2. Consult `verification/golden-paths.json` and run `tooling/guardrails/cli.py impact`.
3. Identify every affected golden path, including indirect/transitive dependencies.
4. Read the applicable ADRs in `docs/adr/`.
5. Identify every business invariant in `verification/invariants.json` that must remain true.
6. Inspect existing formal specs (`verification/specs/`), incident regressions (`verification/incidents.json`), and test suites.
7. Determine the required verification tier (Tier 0–4) for the proposed change.
8. Determine whether the change modifies an existing golden path or introduces a new critical path requiring registration.

### Mandatory implementation requirements

During implementation, every coding agent MUST:
- Preserve all registered business invariants at the authoritative boundary (not UI-only).
- Use canonical implementations (e.g., `web/src/server/urlPolicy.ts`, `PromptScript`, `StudioRemoteProtocol`) rather than duplicating logic.
- Maintain directional architectural boundaries (`ADR-003`) and cross-platform `Textream/Shared/` purity.
- Update formal TLA+ specifications and conformance tests whenever state-machine behavior intentionally changes (never satisfy spec review with whitespace/comment-only edits).
- Follow `docs/verification/incident-regression-workflow.md` (`ADR-011`) for every confirmed defect: add a failing-first regression test, audit sibling modules, and register the incident in `verification/incidents.json`.
- Add positive, negative, boundary, concurrency, and failure-recovery tests as applicable.
- Register every newly introduced critical route, server, persistence module, or script in `verification/golden-paths.json` (`ADR-002`).
- Investigate and fix the root cause of any verification or architectural failure rather than weakening checks.

### Mandatory post-implementation workflow

Before declaring any task complete, every coding agent MUST:
1. Run `python3 -B tooling/guardrails/cli.py impact --base-ref origin/master` to confirm impacted golden paths and tier.
2. Execute all required Tier 0–3 verification suites (unit, property, integration, contract, formal TLC, mutation, E2E/perf) for the affected paths.
3. Run `tooling/guardrails/cli.py registry`, `arch`, and `integrity --base-ref origin/master`.
4. Confirm existing protected behavior and incident regression tests remain green.
5. Confirm new behavior has positive and negative test coverage.
6. Inspect `git diff` for unintended edits, secrets, or binary artifacts.
7. Confirm zero verification mechanisms, budgets, ratchets, or `AGENTS.md` instructions were weakened.
8. Provide concrete execution evidence (commands, outputs, commit SHA, independent reviews, and narrated PR video evidence per §2).
9. Explicitly disclose any platform-limited checks (e.g., `xcodebuild` / `speech-tracking` on Linux VMs) and never claim an unexecuted test passed.

### Prohibited agent behavior

Coding agents MUST NOT:
- Skip required verification or add bypass flags (`continue-on-error: true`, `|| true`, `--no-verify`, `DANTE_SKIP_GUARDRAILS`).
- Delete, disable, or skip failing tests (`@unittest.skip`, `it.skip`, `XCTSkip`, `xit`).
- Remove assertions, weaken `expect`/`assert` checks, or author empty/superficial tests.
- Silently regenerate snapshots or loosen `tooling/guardrails/budgets.json` / `verification/mutation-config.json` thresholds.
- Suppress type/lint checks (`@ts-ignore`, `@ts-expect-error`, `as any`, `eslint-disable`) in protected modules.
- Unregister golden paths, invariants, formal specs, or incident entries, or modify CI workflows to exclude impacted tests.
- Alter or truncate pre-existing `AGENTS.md` instructions or remove this section (enforced mechanically via SHA-256 prefix and directive verification in `tooling/guardrails/verification_integrity.py`).
- Claim verification passed without actual execution output.
