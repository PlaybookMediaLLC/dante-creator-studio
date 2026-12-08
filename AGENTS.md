# Engineering & Agent Verification Policy — Dante for Creators

This repository (`PlaybookMediaLLC/dante-creator-studio`, **Dante for Creators**) enforces an executable, evidence-driven engineering verification workflow across every branch, pull request, coding agent, and model.

---

## 1. Repository Architecture & Preserved Invariants

| Surface | Path | Primary Verification |
| --- | --- | --- |
| Shared Swift core & synthesis | `Textream/Shared/`, `Textream/SharedSynthesis/` | `xcodebuild test` (`TextreamTests`, `TextreamiOSTests`), speech-tracking benchmark |
| macOS app (`Textream`, Universal `arm64 + x86_64`, Sandbox + Hardened Runtime) | `Textream/Textream/` | `TextreamTests`, `TextreamUITests`, `DanteScreenshotCaptureTests.swift` |
| iOS / iPadOS app (`TextreamiOS`, iOS 26.0+) | `Textream/TextreamiOS/` | `TextreamiOSTests`, `.github/workflows/capture-screenshots.yml` |
| LAN Browser Monitor & Director Console | `Textream/Textream/BrowserServer.swift`, `DirectorServer.swift` | Live Playwright WS E2E + 50k-word speed gate |
| Web site & Cloudflare Worker SSR / Appcast | `web/` (`web/src/routes/`, `web/src/server/`) | `npm --prefix web run lint`, `depcruise`, `typecheck`, `test`, Playwright E2E |
| Verification, Formal Specs & Agent Evals | `tooling/guardrails/`, `verification/`, `tooling/agent-evals/` | `python3 -B tooling/guardrails/cli.py all`, `formal --require-tlc`, `evals` |
| Release signing & notarization | `Textream/build.sh`, `.github/workflows/release.yml`, `fastlane/` | `python3 -B -m unittest tests/test_release_signing.py tests/test_bundle_compliance.py` |
| Speech-tracking & desktop benchmarks | `benchmarks/speech-tracking/`, `benchmarks/desktop/` | `go run run.go -check`, `go run run.go micro` |
| PR video evidence pipeline | `tooling/pr-video-evidence/` | `npm run devx:video-evidence` / `.agents/skills/pr-video-evidence/SKILL.md` |

- **Preserve silent marketing media:** Never alter `docs/video.mp4` or `docs/video.gif`.
- **Non-negotiable invariants:** Never weaken App Sandbox entitlements, Developer ID signing / Apple notarization (`REQUIRE_NOTARIZATION=1`), `PrivacyInfo.xcprivacy` (`NSPrivacyTracking = false`), GPL-free synthesis compliance, or speech-tracking benchmark thresholds.

---

## 2. Independent Engineering Review & PR Evidence (`pr-video-evidence`)

Before declaring any substantive implementation complete or marking a PR ready for review, execute [`.agents/skills/pr-video-evidence/SKILL.md`](./.agents/skills/pr-video-evidence/SKILL.md):

1. **Mandatory Independent Review** (dispatch as independent read-only subagents; the implementing agent must never be its own sole reviewer, and review-only subagents must not recurse):
   - Core team: `senior-code-critic` (correctness, architecture, security, concurrency, test quality), `review-changes` (blast radius, callers/callees, coverage gaps), `ponytail-review` (priority order: correctness → safety → production load → tests → performance → simplicity).
   - Domain specialists (required by affected surface): **SwiftUI/UI/Accessibility**, **Speech/Audio/Performance**, **Networking/Security/Signing**, **Web/Docs/DevX**.
   - Consolidate findings, fix all blocking (`P0`/`P1`) and applicable `P2` defects, and obtain independent re-review before generating final evidence.
2. **Risk-Tiered PR Evidence:**
   - **Tier A (UI, user-facing, feature, or interactive changes):** Generate a Kokoro FP32 narrated 1080p/30fps H.264+AAC MP4 from the real running app via `tooling/pr-video-evidence/cli.py`, inspect `ffprobe` + scene keyframes, and link a verifiable HTTPS URL/artifact in the PR description (never commit binary recordings; never use robotic `espeak-ng` without documented `fallback_reason`).
   - **Tier B (small non-UI refactors, docs, tooling, or dependency bumps):** Provide either a narrated terminal verification MP4 (`scenarios/terminal_verification.py`) OR a documented `waiver` (`reason` + `equivalent_artifacts` + passing CI test logs) validated by `pr-video-evidence`.
3. **Readiness & Merge Policy:** Keep incomplete/blocked PRs in **draft**. Explicitly disclose platform-limited checks (e.g., `xcodebuild` on Linux VMs) and never claim an unexecuted test passed. **Never merge any pull request without explicit human authorization.** On human review feedback, fix, re-review, and regenerate evidence against the new head `commit_sha`.

---

## 3. Studio UI Feature Placement & Canonical Glossary (`#146`)

Every UI feature PR MUST declare **one primary home** before writing view code:
- **Write (`⌘1`)** — distraction-free editor (max 5 toolbar actions; creation/formatting inside `New Script ▾` and `Format ▾`), collapsible Title & Thumbnail Packaging Header (collapsed by default), A/B Hook Variants strip.
- **Rehearse (`⌘2`)** — Speakability, Table Read (`⌥⌘L`), Pronunciations (`⇧⌘P`), Practice Rehearsal, Pace Calibration (30s), Voiceover Studio (`⌥⌘V`), read-only Click Promise banner.
- **Film (`⌘3`)** — preflight summary, read-only Click Promise banner, opt-in `"Test Mic"`, screen-share visibility, rig status, single `Start Prompter` (`⌘↩`) CTA, live prompter HUD.
- **Review (`⌘4`)** — latest take summary, Recent Takes (`⇧⌘T`), comparison, caption/NLE exports (SRT, VTT, FCPXML, EDL, Premiere CSV/JSON).
- **Script Inspector (`⌥⌘I`)** — per-script properties (Packaging mirror, Preset, Language, Target WPM, Project, Tags, Hooks, Linked Markdown file).
- **Settings (`⌘,`)** — 5 global categories (`General`, `Prompter`, `Voice`, `Connections`, `Shortcuts & Hardware`); zero global settings in main editor chrome.

Use canonical product terms across macOS, iOS, LAN web UIs, and `web/` docs (enforced by static linter): **Script** *(not Document/`DOC`)*, **Project** *(not Folder/Project Folder)*, **Start Prompter / Stop Prompter** *(not Start/Run/`▶ Go`)*, **Take** *(not Session)*, **Smart Follow** *(not Word Tracking)*, **Classic Auto-Scroll** *(not Classic/Auto)*, **Browser Monitor** *(not Remote Connection)*, **Director Console** *(not Director Mode)*, **iOS Studio Remote** *(not Mac Studio Remote)*, **Speakability** *(plain-English inline copy)*.

---

## 4. Mandatory Golden Path Protection & Regression Verification

Every change MUST pass the executable Golden Path, Formal Verification, and Anti-Tamper checks (`ADR-001`–`ADR-015` in `docs/adr/README.md`).

### Canonical Sources of Truth
- **Targeted Pre-Implementation Briefing (run this first — <800 tokens):** `python3 -B tooling/guardrails/cli.py context --files <paths...>`
- **Registries & Specs:** `verification/golden-paths.json`, `verification/invariants.json`, `verification/specs/spec-map.json`, `verification/specs/tla/`, `verification/smt/`, `verification/incidents.json`, `verification/audit/risk-inventory.json`, `verification/reports/quality-dashboard.md`.
- **Protected Verification Files (`.github/CODEOWNERS`):** `AGENTS.md`, `CLAUDE.md`, `.github/CODEOWNERS`, `.github/workflows/`, `tooling/guardrails/`, `tooling/pr-video-evidence/`, `tooling/agent-evals/`, `verification/`, `docs/adr/`, `benchmarks/**/run.go`, `scripts/verify_*.py`, `scripts/generate_appcast.py`, `Textream/build.sh`, entitlements, `PrivacyInfo.xcprivacy`, `web/src/server/urlPolicy.ts`.

### Mandatory Pre-Implementation Workflow
1. Run `python3 -B tooling/guardrails/cli.py context --files <paths...>` (or `--base-ref origin/master`) to identify impacted Golden Paths, invariants, formal specs, ADRs, open risks, and required tier.
2. Read the applicable ADRs in `docs/adr/` and existing regression tests for every impacted path.
3. Determine whether the change introduces a new critical route, server, persistence module, or coordinator requiring registration in `verification/golden-paths.json`.

### Mandatory Implementation Requirements
- Enforce registered invariants at authoritative domain/server boundaries (never UI-only); reuse canonical implementations (`web/src/server/urlPolicy.ts`, `PromptScript`, `StudioRemoteProtocol`) instead of duplicating logic.
- Preserve architectural boundaries (`ADR-003`), `Textream/Shared/` & `SharedSynthesis/` purity, and `ADR-014` zero-`FluidAudio` isolation in `Shared/`.
- Update formal TLA+ specifications, trace validation, Z3 SMT proofs, and conformance tests whenever state-machine or policy behavior intentionally changes (never comment/whitespace-only `.tla` edits).
- Follow `docs/verification/incident-regression-workflow.md` (`ADR-011`) for every confirmed defect: add failing-first positive + negative regression tests, audit siblings, and register in `verification/incidents.json`.

### Mandatory Post-Implementation Workflow
1. Run `python3 -B tooling/guardrails/cli.py impact --base-ref origin/master` and execute all required Tier 0–3 suites:
   - `python3 -B tooling/guardrails/cli.py static` (static safety, `pbxproj`, glossary, registry, arch, integrity)
   - `python3 -B tooling/guardrails/cli.py integrity --base-ref origin/master`
   - `python3 -B tooling/guardrails/cli.py formal --require-tlc` (TLA+ TLC deadlock/liveness/trace + Z3 SMT)
   - `python3 -B tooling/guardrails/cli.py mutate` (when critical GPs are impacted)
   - `npm --prefix web run lint && npm --prefix web run depcruise && npm --prefix web run typecheck && npm --prefix web run test` (when `web/` changes)
   - `python3 -B -m unittest discover -s tests -p 'test_*.py' -v`
   - `python3 -B tooling/agent-evals/runner.py --validate-datasets --run-graders` (when `AGENTS.md`/`SKILL.md`/evals change)
2. Inspect `git diff` for unintended edits, secrets, or binary artifacts, and provide concrete command outputs, independent review summary, and PR evidence bound to the exact head `commit_sha`.

### Prohibited Agent Behavior
Coding agents MUST NOT:
- Skip verification or add bypass flags (`continue-on-error: true`, `|| true`, `--no-verify`, `DANTE_SKIP_GUARDRAILS`).
- Delete, disable, or skip failing tests (`@unittest.skip`, `it.skip`, `XCTSkip`, `xit`, `t.Skip`) or write empty/assertion-less tests.
- Remove assertions, weaken `expect`/`assert` checks, loosen `tooling/guardrails/budgets.json` or `verification/mutation-config.json` thresholds, or suppress lint/type checks (`@ts-ignore`, `@ts-expect-error`, `as any`, `eslint-disable`, `biome-ignore`).
- Unregister golden paths, invariants, formal specs, or incidents, modify CI workflows to drop jobs/steps/body commands, or alter `AGENTS.md` without `CODEOWNERS` authorization.
- Claim verification passed without actual execution output.
