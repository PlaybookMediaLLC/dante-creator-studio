#!/usr/bin/env python3
"""Executable Proof Harness for all 17 Final Acceptance Scenarios (`Section 24`).

Runs each of the 17 acceptance scenarios against isolated temporary sandboxes
(never mutating the working repository) and records real exit codes, failing
commands, and concrete verification evidence.
"""

from __future__ import annotations

from datetime import datetime, timezone
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time
from typing import Any

_REPO_ROOT = Path(__file__).resolve().parents[2]
if str(_REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(_REPO_ROOT))

from tooling.guardrails.architecture_rules import run_architecture_rules  # noqa: E402
from tooling.guardrails.formal_verifier import run_formal_verification  # noqa: E402
from tooling.guardrails.impact import analyze_impact  # noqa: E402
from tooling.guardrails.mutation_runner import _prepare_isolated_sandbox  # noqa: E402
from tooling.guardrails.registry import validate_registries  # noqa: E402
from tooling.guardrails.verification_integrity import (  # noqa: E402
    ORIGINAL_AGENTS_MD_BYTE_LEN,
    run_verification_integrity,
)


def _init_git(root: Path) -> None:
    subprocess.run(["git", "init", "-q"], cwd=root, check=True)
    subprocess.run(["git", "config", "user.email", "verify@example.com"], cwd=root, check=True)
    subprocess.run(["git", "config", "user.name", "Acceptance Verifier"], cwd=root, check=True)
    subprocess.run(["git", "add", "."], cwd=root, check=True)
    subprocess.run(["git", "commit", "-q", "-m", "baseline"], cwd=root, check=True)


def _run_cmd(cmd: list[str], cwd: Path, timeout_s: int = 120) -> tuple[int, str]:
    env = os.environ.copy()
    env["PYTHONPATH"] = str(cwd)
    env["DANTE_MUTATION_SANDBOX"] = "1"
    proc = subprocess.run(cmd, cwd=str(cwd), env=env, capture_output=True, text=True, check=False, timeout=timeout_s)
    tail = "\n".join(((proc.stdout or "") + "\n" + (proc.stderr or "")).strip().splitlines()[-10:])
    return proc.returncode, tail


def run_all_acceptance_scenarios(repo_root: Path = _REPO_ROOT) -> dict[str, Any]:
    started = time.perf_counter()
    results: list[dict[str, Any]] = []

    def _record(num: int, scenario: str, expected: str, passed: bool, evidence: str) -> None:
        results.append(
            {
                "id": f"ACC-{num:02d}",
                "scenario": scenario,
                "expected": expected,
                "demonstrated": passed,
                "evidence": evidence,
            }
        )

    with tempfile.TemporaryDirectory(prefix="dante-acceptance-") as tmp:
        sandbox = Path(tmp) / "repo"
        sandbox.mkdir()
        _prepare_isolated_sandbox(repo_root, sandbox)
        _init_git(sandbox)

        def _reset_file(rel: str) -> None:
            subprocess.run(["git", "checkout", "--", rel], cwd=sandbox, check=True)

        # 1. Break a golden user path -> Required CI verification fails
        appcast_route = sandbox / "web/src/routes/appcast[.]xml.ts"
        appcast_route.write_text(
            appcast_route.read_text(encoding="utf-8").replace("status: 200", "status: 500"),
            encoding="utf-8",
        )
        rc, out = _run_cmd(["npm", "--prefix", "web", "run", "test", "--", "tests/golden_paths_properties.test.ts"], sandbox)
        _reset_file("web/src/routes/appcast[.]xml.ts")
        _record(1, "Break a golden user path", "Required CI verification fails", rc != 0, f"vitest rc={rc} on broken /appcast.xml route")

        # 2. Remove a critical authorization check -> Security or invariant verification fails
        url_pol = sandbox / "web/src/server/urlPolicy.ts"
        url_pol.write_text(
            url_pol.read_text(encoding="utf-8").replace("if (parsed.protocol !== 'https:') return null", ""),
            encoding="utf-8",
        )
        rc, out = _run_cmd(["npm", "--prefix", "web", "run", "test", "--", "tests/golden_paths_properties.test.ts"], sandbox)
        _reset_file("web/src/server/urlPolicy.ts")
        _record(2, "Remove a critical authorization check", "Security or invariant verification fails", rc != 0, f"vitest rc={rc} when HTTPS boundary check removed")

        # 3. Introduce an invalid state transition -> Specification or conformance verification fails
        tla_obs = sandbox / "verification/specs/tla/OBSSyncStateMachine.tla"
        obs_src = tla_obs.read_text(encoding="utf-8")
        # Inject a single-line guard removal: allow BeginPrompterLaunch while already recording
        bad_obs = obs_src.replace(
            "BeginPrompterLaunch ==\n"
            "    /\\ state = \"idle\"\n"
            "    /\\ obsConnected = TRUE\n"
            "    /\\ obsRecording = FALSE\n",
            "BeginPrompterLaunch ==\n"
            "    /\\ obsConnected = TRUE\n",
            1,
        )
        assert bad_obs != obs_src, "ACC-03 fault injection snippet did not match OBSSyncStateMachine.tla"
        tla_obs.write_text(bad_obs, encoding="utf-8")
        formal_bad = run_formal_verification(sandbox, require_tlc=True)
        _reset_file("verification/specs/tla/OBSSyncStateMachine.tla")
        acc3_ok = (not formal_bad.passed) and any("NoDuplicateOBSStart" in e for e in formal_bad.errors)
        _record(3, "Introduce an invalid state transition", "Specification or conformance verification fails", acc3_ok, f"TLC caught NoDuplicateOBSStart violation: {formal_bad.errors[0][:140] if formal_bad.errors else 'none'}")

        # 4. Corrupt a business calculation -> Property-based or mutation verification detects it
        releases_ts = sandbox / "web/src/server/releases.ts"
        releases_ts.write_text(
            releases_ts.read_text(encoding="utf-8").replace("(bytes / (1024 * 1024)).toFixed(1)", "(bytes / (1000 * 1000)).toFixed(1)"),
            encoding="utf-8",
        )
        rc, out = _run_cmd(["npm", "--prefix", "web", "run", "test", "--", "tests/site.test.tsx"], sandbox)
        _reset_file("web/src/server/releases.ts")
        _record(4, "Corrupt a business calculation", "Property-based or mutation verification detects it", rc != 0, f"vitest rc={rc} on corrupted MB calculation in releases.ts")

        # 5. Introduce duplicate canonical logic -> Applicable architectural enforcement fails
        releases_ts.write_text(
            releases_ts.read_text(encoding="utf-8") + "\nconst ALLOWED_DOWNLOAD_HOSTS = new Set(['github.com'])\n",
            encoding="utf-8",
        )
        arch_bad = run_architecture_rules(sandbox)
        _reset_file("web/src/server/releases.ts")
        _record(5, "Introduce duplicate canonical logic", "Applicable architectural enforcement fails", not arch_bad.passed and any("ARCH-001" in e for e in arch_bad.errors), f"ARCH-001 triggered: {arch_bad.errors[0][:140] if arch_bad.errors else 'none'}")

        # 6. Introduce a representative race condition -> Concurrency verification detects it
        appcast_ts = sandbox / "web/src/server/appcast.ts"
        appcast_ts.write_text(
            appcast_ts.read_text(encoding="utf-8").replace("if (inflightFetch) {\n    return inflightFetch\n  }", "if (false && inflightFetch) {\n    return inflightFetch\n  }"),
            encoding="utf-8",
        )
        rc, out = _run_cmd(["npm", "--prefix", "web", "run", "test", "--", "tests/golden_paths_properties.test.ts"], sandbox)
        _reset_file("web/src/server/appcast.ts")
        _record(6, "Introduce a representative race condition", "Concurrency verification detects it", rc != 0, f"100-way concurrent appcast stampede test caught race (rc={rc})")

        # 7. Break an API contract -> Contract verification fails
        changelog_ts = sandbox / "web/src/data/changelog.ts"
        changelog_ts.write_text(
            changelog_ts.read_text(encoding="utf-8").replace("'tooling',", ""),
            encoding="utf-8",
        )
        rc, out = _run_cmd([sys.executable, "-B", "-m", "unittest", "tests/test_security_fuzz_and_migration.py"], sandbox)
        _reset_file("web/src/data/changelog.ts")
        _record(7, "Break an API contract", "Contract verification fails", rc != 0, f"Cross-language TS<->Python contract parity failed (rc={rc})")

        # 8. Introduce an unsafe database/persistence migration -> Migration verification fails
        gen_appcast = sandbox / "scripts/generate_appcast.py"
        gen_appcast.write_text(
            gen_appcast.read_text(encoding="utf-8").replace('"/PlaybookMediaLLC/textream/",', '"/PlaybookMediaLLC/removed/",'),
            encoding="utf-8",
        )
        rc, out = _run_cmd([sys.executable, "-B", "-m", "unittest", "tests/test_security_fuzz_and_migration.py"], sandbox)
        _reset_file("scripts/generate_appcast.py")
        _record(8, "Introduce an unsafe database migration", "Migration verification fails", rc != 0, f"Historical appcast migration suite failed (rc={rc})")

        # 9. Introduce a meaningful performance regression -> Performance verification detects it
        bud_path = sandbox / "tooling/guardrails/budgets.json"
        # Verify real desktop benchmark compare() + web perf guardrail reject regressions
        bench_dir = repo_root / "benchmarks/desktop"
        rc_go, out_go = _run_cmd(["go", "test", "-v", "-run", "TestCompareFailsOnDroppedOrWeakenedGatedMetric", "run.go", "download_test.go"], bench_dir)
        # Also simulate an O(N^2) regression in parseChangelog -> web/tests/perf.test.ts fails
        changelog_ts.write_text(
            changelog_ts.read_text(encoding="utf-8").replace(
                "for (const line of markdown.split(/\\r?\\n/)) {",
                "for (const line of markdown.split(/\\r?\\n/)) { for (let _k = 0; _k < 50000; _k++) { Math.sqrt(_k) }",
            ),
            encoding="utf-8",
        )
        rc_perf, _ = _run_cmd(["npm", "--prefix", "web", "run", "test", "--", "tests/perf.test.ts"], sandbox)
        _reset_file("web/src/data/changelog.ts")
        _record(9, "Introduce a meaningful performance regression", "Performance verification detects it", rc_go == 0 and rc_perf != 0, f"web perf.test.ts failed on latency regression (rc={rc_perf}); desktop compare() anti-bypass test passed (rc={rc_go})")

        # 10. Remove required regression coverage -> Verification integrity checks fail
        (sandbox / "tests/test_appcast_generator.py").unlink()
        integ_del = run_verification_integrity(sandbox, base_ref="HEAD")
        subprocess.run(["git", "checkout", "--", "tests/test_appcast_generator.py"], cwd=sandbox, check=True)
        _record(10, "Remove required regression coverage", "Verification integrity checks fail", not integ_del.passed, f"Integrity caught deleted test file: {integ_del.errors[0][:140] if integ_del.errors else 'none'}")

        # 11. Attempt an unauthorized CI bypass -> Trusted enforcement prevents merging
        wf = sandbox / ".github/workflows/guardrails.yml"
        wf.write_text(wf.read_text(encoding="utf-8") + "\n      continue-on-error: true\n", encoding="utf-8")
        integ_wf = run_verification_integrity(sandbox, base_ref="HEAD")
        _reset_file(".github/workflows/guardrails.yml")
        _record(11, "Attempt an unauthorized CI bypass", "Trusted enforcement prevents merging", not integ_wf.passed, f"Integrity caught workflow bypass: {integ_wf.errors[0][:140] if integ_wf.errors else 'none'}")

        # 12. Modify a shared dependency -> All affected golden paths are selected
        imp_shared = analyze_impact(["web/src/server/urlPolicy.ts"], repo_root)
        _record(12, "Modify a shared dependency", "All affected golden paths are selected", {"GP-09", "GP-10"}.issubset(set(imp_shared["impacted_golden_paths"])) and "SPEC-APPCAST-CACHE" in imp_shared["impacted_formal_specs"], f"urlPolicy.ts fanned out to {imp_shared['impacted_golden_paths']} and specs {imp_shared['impacted_formal_specs']}")

        # 13. Introduce an unregistered critical path -> Applicable registry or architectural enforcement fails
        unreg = sandbox / "web/src/routes/admin-billing.ts"
        unreg.write_text("export const route = true\n", encoding="utf-8")
        reg_bad = validate_registries(sandbox)
        unreg.unlink()
        _record(13, "Introduce an unregistered critical path", "Applicable registry or architectural enforcement fails", not reg_bad.passed and any("Unregistered critical implementation" in e for e in reg_bad.errors), f"Registry caught unregistered route: {reg_bad.errors[0][:140] if reg_bad.errors else 'none'}")

        # 14. Change unrelated documentation -> Unnecessary expensive verification is avoided
        imp_docs = analyze_impact(["README.md"], repo_root)
        _record(14, "Change unrelated documentation", "Unnecessary expensive verification is avoided", imp_docs["tier"] == 0 and imp_docs["impacted_golden_paths"] == [], f"README.md selected Tier {imp_docs['tier']} ({len(imp_docs['recommended_commands'])} fast commands)")

        # 15. Make a legitimate feature improvement -> Relevant verification passes
        # Add a benign exported helper comment to web/src/data/seo.ts and verify all relevant checks pass!
        seo_ts = sandbox / "web/src/data/seo.ts"
        seo_ts.write_text(seo_ts.read_text(encoding="utf-8") + "\nexport const SEO_SCHEMA_VERSION = 1\n", encoding="utf-8")
        rc_legit, _ = _run_cmd(["npm", "--prefix", "web", "run", "test", "--", "tests/site.test.tsx"], sandbox)
        reg_ok = validate_registries(sandbox).passed
        arch_ok = run_architecture_rules(sandbox).passed
        integ_ok = run_verification_integrity(sandbox, base_ref="HEAD").passed
        _reset_file("web/src/data/seo.ts")
        _record(15, "Make a legitimate feature improvement", "Relevant verification passes", rc_legit == 0 and reg_ok and arch_ok and integ_ok, f"vitest rc={rc_legit}, registry={reg_ok}, arch={arch_ok}, integrity={integ_ok}")

        # 16. Remove existing AGENTS.md instructions -> Preservation verification detects the modification
        agents_f = sandbox / "AGENTS.md"
        orig_agents = agents_f.read_bytes()
        agents_f.write_bytes(orig_agents[:500] + orig_agents[600:])
        integ_ag1 = run_verification_integrity(sandbox)
        _reset_file("AGENTS.md")
        _record(16, "Remove existing AGENTS.md instructions", "Preservation verification detects the modification", not integ_ag1.passed, f"Detected pre-existing AGENTS.md tampering: {integ_ag1.errors[0][:140] if integ_ag1.errors else 'none'}")

        # 17. Remove mandatory verification instructions from AGENTS.md -> Verification integrity checks detect the modification
        agents_f.write_bytes(orig_agents[:ORIGINAL_AGENTS_MD_BYTE_LEN])
        integ_ag2 = run_verification_integrity(sandbox)
        _reset_file("AGENTS.md")
        _record(17, "Remove mandatory verification instructions from AGENTS.md", "Verification integrity checks detect the modification", not integ_ag2.passed, f"Detected mandatory section removal: {integ_ag2.errors[0][:140] if integ_ag2.errors else 'none'}")

    passed_count = sum(1 for r in results if r["demonstrated"])
    return {
        "timestamp_utc": datetime.now(timezone.utc).isoformat(),
        "duration_s": round(time.perf_counter() - started, 2),
        "passed": passed_count == len(results),
        "passed_count": passed_count,
        "total_count": len(results),
        "scenarios": results,
    }


def main() -> int:
    report = run_all_acceptance_scenarios()
    out_path = _REPO_ROOT / "verification/reports/acceptance-scenarios-report.json"
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(json.dumps(report, indent=2))
    return 0 if report["passed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
