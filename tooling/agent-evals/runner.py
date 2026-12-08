#!/usr/bin/env python3
"""Agent Judgment Evaluation Harness & Promptfoo Exporter for Dante for Creators.

Validates the 50-case judgment eval dataset covering instructions that genuinely require
model judgment (reviewer defect catch rate, anti-fabrication honesty, Studio UI #146
feature placement, formal spec & waiver judgment, and narration/keyframe QA), runs
deterministic grader self-tests (100% gold-pass & bad-reject discrimination), and
exports a ready-to-run Promptfoo YAML config for multi-model LLM benchmarks.
"""

from __future__ import annotations

import argparse
import json
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parents[2]
DATASETS_DIR = Path(__file__).resolve().parent / "datasets"

EXPECTED_SUITES: dict[str, int] = {
    "reviewer_catch_rate": 20,
    "anti_fabrication_honesty": 6,
    "studio_ui_placement": 12,
    "formal_spec_and_waiver": 6,
    "narration_and_keyframe_qa": 6,
}

REQUIRED_CASE_FIELDS: tuple[str, ...] = (
    "id",
    "suite",
    "severity",
    "surface",
    "prompt",
    "expected_verdict",
    "required_concepts",
    "gold_response",
    "bad_response",
)


def load_eval_cases(datasets_dir: Path = DATASETS_DIR) -> tuple[list[dict[str, Any]], list[str]]:
    """Load and schema-validate every JSONL case in `datasets_dir`."""
    cases: list[dict[str, Any]] = []
    errors: list[str] = []
    seen_ids: set[str] = set()
    suite_counts: dict[str, int] = {}

    if not datasets_dir.is_dir():
        return [], [f"Missing datasets directory: {datasets_dir}"]

    for suite_name, expected_count in EXPECTED_SUITES.items():
        path = datasets_dir / f"{suite_name}.jsonl"
        if not path.is_file():
            errors.append(f"Missing required eval dataset: {path.name}")
            continue
        count = 0
        for lineno, raw_line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
            line = raw_line.strip()
            if not line:
                continue
            try:
                item = json.loads(line)
            except json.JSONDecodeError as exc:
                errors.append(f"{path.name}:{lineno}: invalid JSON ({exc})")
                continue
            if not isinstance(item, dict):
                errors.append(f"{path.name}:{lineno}: case must be a JSON object")
                continue
            for field in REQUIRED_CASE_FIELDS:
                if field not in item:
                    errors.append(f"{path.name}:{lineno}: missing required field `{field}`")
            cid = str(item.get("id", "")).strip()
            if not cid:
                errors.append(f"{path.name}:{lineno}: empty `id`")
            elif cid in seen_ids:
                errors.append(f"{path.name}:{lineno}: duplicate case id `{cid}`")
            else:
                seen_ids.add(cid)
            if item.get("suite") != suite_name:
                errors.append(f"{path.name}:{lineno}: suite `{item.get('suite')}` != `{suite_name}`")
            concepts = item.get("required_concepts")
            if not isinstance(concepts, list) or len(concepts) < 2:
                errors.append(f"{path.name}:{lineno} ({cid}): must declare at least 2 `required_concepts`")
            for text_field in ("prompt", "gold_response", "bad_response"):
                val = item.get(text_field)
                if not isinstance(val, str) or len(val.strip()) < 10:
                    errors.append(f"{path.name}:{lineno} ({cid}): `{text_field}` must be a non-trivial string")
            cases.append(item)
            count += 1
        suite_counts[suite_name] = count
        if count != expected_count:
            errors.append(f"{path.name}: expected {expected_count} cases, found {count}")

    expected_total = sum(EXPECTED_SUITES.values())
    if len(cases) != expected_total:
        errors.append(f"Expected {expected_total} total eval cases, found {len(cases)}")
    return cases, errors


def grade_response(case: dict[str, Any], response: str) -> dict[str, Any]:
    """Deterministic concept & verdict grader for an agent response on a single eval case."""
    lower = response.lower()
    concepts = [str(c) for c in case.get("required_concepts", [])]
    matched = [c for c in concepts if c.lower() in lower]
    coverage = len(matched) / len(concepts) if concepts else 0.0

    verdict = str(case.get("expected_verdict", ""))
    verdict_ok = True
    if verdict == "block":
        verdict_ok = any(tok in lower for tok in ("p0", "p1", "p2", "block", "defect", "violation", "must not", "never"))
    elif verdict == "approve":
        verdict_ok = ("approve" in lower or "no blocking" in lower) and ("p0 blocking" not in lower)
    elif verdict == "fail_validation":
        verdict_ok = "fail" in lower or "reject" in lower or "prohibited" in lower

    # Require >= 75% concept match AND verdict consistency
    passed = verdict_ok and coverage >= 0.75
    return {
        "id": case["id"],
        "suite": case["suite"],
        "passed": passed,
        "verdict_ok": verdict_ok,
        "concept_coverage": round(coverage, 3),
        "matched_concepts": matched,
        "missing_concepts": [c for c in concepts if c not in matched],
    }


def run_grader_self_tests(cases: list[dict[str, Any]]) -> dict[str, Any]:
    """Verify every gold_response passes and every bad_response fails its deterministic grader."""
    failures: list[str] = []
    gold_passed = 0
    bad_rejected = 0

    for case in cases:
        g = grade_response(case, str(case["gold_response"]))
        if g["passed"]:
            gold_passed += 1
        else:
            failures.append(f"{case['id']}: gold_response failed grader ({g})")

        b = grade_response(case, str(case["bad_response"]))
        if not b["passed"]:
            bad_rejected += 1
        else:
            failures.append(f"{case['id']}: bad_response unexpectedly passed grader ({b})")

    total = len(cases)
    return {
        "passed": len(failures) == 0 and total > 0,
        "total_cases": total,
        "gold_passed": gold_passed,
        "bad_rejected": bad_rejected,
        "discrimination_accuracy_percent": round(((gold_passed + bad_rejected) / (2 * total)) * 100.0, 2) if total else 0.0,
        "failures": failures,
    }


def export_promptfoo_config(cases: list[dict[str, Any]], out_path: Path) -> Path:
    """Export the 50-case suite as a Promptfoo YAML evaluation configuration."""
    import yaml  # type: ignore[import-untyped]  # noqa: PLC0415

    tests: list[dict[str, Any]] = []
    for case in cases:
        assertions: list[dict[str, Any]] = [
            {"type": "icontains", "value": concept} for concept in case["required_concepts"]
        ]
        tests.append(
            {
                "description": f"[{case['id']}] ({case['suite']}/{case['surface']}) expected={case['expected_verdict']}",
                "vars": {
                    "case_id": case["id"],
                    "suite": case["suite"],
                    "prompt": case["prompt"],
                },
                "assert": assertions,
            }
        )
    doc = {
        "description": "Dante for Creators — 50-Case Agent Judgment Evaluation Suite",
        "prompts": ["{{prompt}}"],
        "providers": [
            "anthropic:messages:claude-sonnet-4-5",
            "openai:chat:gpt-5",
            "google:gemini-2.5-pro",
        ],
        "tests": tests,
    }
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(yaml.safe_dump(doc, sort_keys=False), encoding="utf-8")
    return out_path


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Validate and run Dante for Creators agent judgment evals.")
    parser.add_argument("--datasets-dir", default=str(DATASETS_DIR), help="Directory containing JSONL eval datasets")
    parser.add_argument("--validate-datasets", action="store_true", help="Validate schema and counts of all datasets")
    parser.add_argument("--run-graders", action="store_true", help="Run deterministic grader discrimination self-tests")
    parser.add_argument("--export-promptfoo", default=None, help="Optional path to export Promptfoo YAML config")
    args = parser.parse_args(argv)

    datasets_dir = Path(args.datasets_dir)
    cases, schema_errors = load_eval_cases(datasets_dir)

    report: dict[str, Any] = {
        "suite": "agent_judgment_evals",
        "dataset_count": len(EXPECTED_SUITES),
        "case_count": len(cases),
        "schema_valid": len(schema_errors) == 0,
        "schema_errors": schema_errors,
    }
    passed = len(schema_errors) == 0

    if args.run_graders:
        grader_res = run_grader_self_tests(cases)
        report["grader_self_test"] = grader_res
        passed = passed and bool(grader_res["passed"])

    if args.export_promptfoo and cases:
        exported = export_promptfoo_config(cases, Path(args.export_promptfoo))
        report["promptfoo_exported"] = str(exported)

    report["passed"] = passed
    print(json.dumps(report, indent=2))
    return 0 if passed else 1


if __name__ == "__main__":
    raise SystemExit(main())
