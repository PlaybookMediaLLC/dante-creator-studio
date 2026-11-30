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
```

---

## What the Guardrails Protect

| Layer | Implementation | What It Blocks |
| --- | --- | --- |
| **Swift Concurrency & Crash Safety** | `tooling/guardrails/static_guardrails.py` + `budgets.json` | Zero **new** `@unchecked Sendable`, `try!`, `fatalError(`, `DispatchQueue.main.sync`, synchronous `Data(contentsOf: http...)`, or unguarded `import AppKit`/`UIKit` in `Textream/Shared/`. Legacy counts are ratcheted per file and can only shrink. |
| **Security, Secrets & Workflow Injection** | `tooling/guardrails/static_guardrails.py` | Leaked API keys/tokens/PEM keys, `.env` or binary recordings committed to Git, unresolved merge conflict markers, catastrophic ReDoS regexes, invalid plists/entitlements/`PrivacyInfo.xcprivacy`, sandbox weakening, banned speech models, and GitHub Actions `${{ github.event.* }}` interpolation inside `run:` blocks. |
| **Embedded LAN Web Servers (`BrowserServer` & `DirectorServer`)** | `static_guardrails.py` + `e2e_and_perf.py` | JS syntax errors (`node --check`), `eval()`/`new Function()`/unsafe `.innerHTML` XSS sinks, broken WebSocket auth/command protocols, and 50,000-word render or Smart Text Fit compute slowdowns. |
| **Web Bundle & Asset Size Budgets** | `tooling/guardrails/web_budgets.py` + `budgets.json` | Accidental bundle bloat across client JS (raw & gzip), largest client JS chunk, CSS, Cloudflare Worker server JS, and `web/public/images/` weight. |
| **Query, Caching & Algorithmic Scaling (Web)** | `web/tests/perf.test.ts` | Quadratic `O(N^2)` regressions in `parseChangelog()`, ReDoS/adversarial XML hangs in `validateAppcastXmlPayload()`, broken thundering-herd coalescing (100 concurrent callers -> 1 upstream fetch), and slow cache lookups. |
| **Query, Indexing & Real-Time Speed (macOS & iOS Swift)** | `Textream/TextreamTests/PerformanceAndQueryGuardrailTests.swift`, `Textream/TextreamiOSTests/IOSGuardrailTests.swift` | Slow or non-linear `ScriptLibraryPersistence.filtered` queries across 500 scripts, slow 500x500 `DanteScript.merge`, slow 500-take `TakeHistoryPersistence` save/load or `TakeHistoryStore` indexed lookups, `PromptMatcher` >25ms p95 latency on 10k-word scripts, `SmartTextFitEngine` solver regressions, and slow SRT/VTT/FCPXML/EDL/CSV exports. |
| **End-to-End Workflows (Web + Embedded + Native Swift)** | `tooling/guardrails/e2e_and_perf.py`, `EndToEndWorkflowGuardrailTests.swift`, `IOSGuardrailTests.swift` | Broken SSR routes, 404/301 redirect regressions, concurrent burst failures, console/page JS errors, broken images, horizontal overflow (desktop & mobile), Web Vitals regressions (DCL, Load, FCP, CLS, DOM nodes), broken interactive flows (Showcase, Theme persistence, Presets, Download modal, Navigation), DirectorServer live read-boundary/XSS flows, and full Swift script-to-export & corrupt-index recovery workflows. |

---

## CI Enforcement

- **`.github/workflows/guardrails.yml`** runs on **every** pull request and push to `master` (no path-filter blind spots) and publishes a Markdown **Guardrails Scorecard** to `$GITHUB_STEP_SUMMARY`.
- **`.github/workflows/ci-apple.yml`** and **`.github/workflows/ci-build-test.yml`** automatically execute `PerformanceAndQueryGuardrailTests`, `EndToEndWorkflowGuardrailTests`, and `IOSGuardrailTests` via Xcode's synchronized test groups (`TextreamTests` and `TextreamiOSTests`).
- **`.github/workflows/desktop-bench.yml`** and **`.github/workflows/speech-tracking.yml`** continue to enforce macOS microbenchmarks and real-audio speech-tracking regression bars.

---

## Updating Budgets & Ratchets

All quantitative limits live in [`tooling/guardrails/budgets.json`](../tooling/guardrails/budgets.json):

1. **Ratchets (`swift_safety_ratchets`)** should only be lowered as legacy code is modernized. Never raise a ratchet without documented justification in the PR review.
2. **Performance & bundle budgets** should be tightened whenever meaningful optimizations land and only raised when a deliberate architectural addition justifies the new ceiling.
3. **Emergency local hook bypass:** `DANTE_SKIP_GUARDRAILS=1 git commit ...` skips local hooks, but CI (`guardrails.yml`) still enforces every gate before merge.
