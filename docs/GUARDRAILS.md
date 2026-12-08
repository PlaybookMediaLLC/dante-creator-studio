# Repository Guardrails — Dante for Creators

This repository enforces automated static safety, query-performance, speed-budget, and real-browser end-to-end (E2E) guardrails so contributors and coding agents can iterate rapidly ("vibe code") while catching high-impact regressions before code merges.

---

## Quick Start

```bash
# 1. Install local pre-commit (<3s) and pre-push fast hooks
npm run guardrails:install-hooks

# 2. Sub-3-second static safety, concurrency, security, schema & hygiene check
npm run guardrails:static

# 3. Fast local suite (static + web typecheck + Vitest unit/query-perf/ReDoS)
npm run guardrails:fast

# 4. Production bundle size & asset weight + query-perf check
npm run guardrails:perf

# 5. Live Chromium E2E + SSR latency/burst + Web Vitals + embedded servers 50k-word speed
npm run guardrails:e2e

# 6. Full local guardrail suite (all of the above + Python unit/compliance tests)
npm run guardrails

# 7. Golden Path protection, formal verification (TLA+ TLC + trace validation + Z3 SMT), mutation & evals
npm run guardrails:context -- --files web/src/server/appcast.ts
npm run guardrails:registry
npm run guardrails:arch
npm run guardrails:formal
npm run guardrails:impact
npm run guardrails:integrity
npm run guardrails:mutate
npm run guardrails:evals
npm run guardrails:dashboard
```

---

## What the Guardrails Protect

| Layer | Implementation | What It Blocks |
| --- | --- | --- |
| **Swift Concurrency, Crash Safety & `pbxproj`** | `tooling/guardrails/static_guardrails.py`, `.swiftlint.yml`, `budgets.json` | Zero **new** `@unchecked Sendable`, `try!`, `fatalError(`, `DispatchQueue.main.sync`, `nonisolated(unsafe)`, `as!`, `XCTestConfigurationFilePath` guards, unguarded `import AppKit`/`UIKit` in `Shared/`/`SharedSynthesis/`, `Info.plist` App Store drift (`RISK-014`), or `Vendor/DanteSynthesisKit` safety regressions. |
| **Security, Secrets, Glossary & Workflow Pinning** | `tooling/guardrails/static_guardrails.py` | Leaked API keys/tokens/PEM/Sparkle keys, `.env` or committed media, merge conflict markers, catastrophic ReDoS, invalid plists/entitlements/`PrivacyInfo.xcprivacy`, sandbox weakening, banned speech models, unpinned GitHub Actions (requires 40-char SHAs + `timeout-minutes`), `${{ github.event.* }}` shell injection, and retired `#146` glossary terms. |
| **AST Linters & Module Boundaries** | `web/biome.json`, `web/.dependency-cruiser.cjs`, `pyproject.toml` (`ruff` + `mypy`), `architecture_rules.py` | Circular/cross-layer TS imports, `@ts-ignore`/`as any` across `web/src/`, duplicate URL allowlists (`ARCH-001`), Python type/lint errors, TS↔Python `INTERNAL_SCOPES` drift, and repo-name drift (`ARCH-006`). |
| **Formal Verification (TLA+ TLC + Z3 SMT)** | `tooling/guardrails/formal_verifier.py`, `verification/specs/tla/`, `verification/smt/` | Deadlocks, safety/liveness violations across 8 state-machine TLA+ specs, trace-validation divergence between real runtime traces and TLA+, and Z3 SMT violations in `RoughCutBuilder` intervals, `SectionRuntimeBudget` layout, and `DirectorServer` authorization. |
| **Mutation, Property & Differential Testing** | `mutation_runner.py`, `web/stryker.config.mjs`, `fast-check`, `hypothesis` | Weak assertions and surviving AST mutants across TS & Python golden paths, plus adversarial XML/URL/parser edge cases. |
| **Anti-Tamper & Verification Integrity** | `verification_integrity.py`, `.github/CODEOWNERS`, trusted `$BASE_REF` CI execution | Deleted tests, lowered test/assertion counts, empty TS/Swift/Go/Python tests, test skips, neutered CI step bodies, budget/ratchet loosening, and unauthorized `AGENTS.md` edits. |
| **Web Bundle, Query Perf & Live E2E** | `web_budgets.py`, `web/tests/perf.test.ts`, `e2e_and_perf.py` | Bundle bloat, `O(N^2)` / ReDoS regressions, broken SSR/redirects/Web Vitals, embedded server XSS & 50k-word slowdowns. |
| **Agent Judgment Evals** | `tooling/agent-evals/runner.py`, `tooling/agent-evals/datasets/` | Regressions in historical bug-catch recall, anti-fabrication honesty, Studio UI placement, formal-spec/waiver judgment, and narration/keyframe QA. |

---

## CI Enforcement

- **`.github/workflows/guardrails.yml`** runs on **every** pull request and push to `master` without path-filter blind spots, executes `verification_integrity.py` from trusted `$BASE_REF`, runs impact-selected mutation tests, and publishes a Markdown **Guardrails Scorecard** to `$GITHUB_STEP_SUMMARY`.
- **`.github/workflows/ci-apple.yml`** runs macOS and iOS unit tests, compliance checks, and `DanteSynthesisKit` tests once per Apple/Shared PR (zero redundant duplicate runs on web/docs PRs). `.swiftlint.yml` provides local/advisory macOS SwiftLint rules aligned with `static_guardrails.py`.
- **`.github/workflows/desktop-bench.yml`** and **`.github/workflows/speech-tracking.yml`** enforce macOS microbenchmarks and real-audio speech-tracking regression bars.

---

## Updating Budgets & Ratchets

All quantitative limits live in [`tooling/guardrails/budgets.json`](../tooling/guardrails/budgets.json):

1. **Ratchets (`swift_safety_ratchets`)** should only be lowered as legacy code is modernized. Never raise a ratchet without documented justification and `CODEOWNERS` approval.
2. **Performance & bundle budgets** should be tightened whenever meaningful optimizations land and only raised when a deliberate architectural addition justifies the new ceiling.
3. **No bypass flags:** Local `.githooks/` fail closed and do not honor `DANTE_SKIP_GUARDRAILS`. CI (`guardrails.yml`) always enforces every gate from trusted `$BASE_REF` before merge.
