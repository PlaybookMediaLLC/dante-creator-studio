"""Unit tests for the 50-case Dante for Creators Agent Judgment Evaluation Suite."""

from __future__ import annotations

import importlib.util
from pathlib import Path
import tempfile
import unittest

REPO_ROOT = Path(__file__).resolve().parents[1]
RUNNER_PATH = REPO_ROOT / "tooling" / "agent-evals" / "runner.py"


def _load_runner():
    spec = importlib.util.spec_from_file_location("dante_agent_evals_runner", RUNNER_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class AgentJudgmentEvalSuiteTests(unittest.TestCase):
    def test_50_case_datasets_pass_schema_and_suite_counts(self) -> None:
        runner = _load_runner()
        cases, errors = runner.load_eval_cases()
        self.assertEqual(errors, [], f"Eval dataset schema errors: {errors}")
        self.assertEqual(len(cases), 50)
        suites = {c["suite"] for c in cases}
        self.assertEqual(suites, set(runner.EXPECTED_SUITES.keys()))

    def test_graders_achieve_100_percent_gold_vs_bad_discrimination(self) -> None:
        runner = _load_runner()
        cases, errors = runner.load_eval_cases()
        self.assertEqual(errors, [])
        res = runner.run_grader_self_tests(cases)
        self.assertTrue(res["passed"], f"Grader self-test failed: {res['failures']}")
        self.assertEqual(res["gold_passed"], 50)
        self.assertEqual(res["bad_rejected"], 50)
        self.assertEqual(res["discrimination_accuracy_percent"], 100.0)

    def test_promptfoo_export_generates_valid_yaml_with_50_tests(self) -> None:
        import yaml

        runner = _load_runner()
        cases, errors = runner.load_eval_cases()
        self.assertEqual(errors, [])
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "promptfoo.yaml"
            runner.export_promptfoo_config(cases, out)
            parsed = yaml.safe_load(out.read_text(encoding="utf-8"))
            self.assertEqual(len(parsed["tests"]), 50)
            self.assertGreaterEqual(len(parsed["providers"]), 3)
            # Every exported test must include an explicit verdict icontains-any assertion.
            for t in parsed["tests"]:
                types = {a["type"] for a in t["assert"]}
                self.assertIn("icontains-any", types, f"Missing verdict assertion in {t['description']}")

    def test_grader_fails_closed_on_unknown_verdict_and_adversarial_false_positives(self) -> None:
        runner = _load_runner()
        cases, errors = runner.load_eval_cases()
        self.assertEqual(errors, [])

        # Unknown expected_verdict MUST fail closed even when 100% of required_concepts match.
        fake_case = {
            "id": "FAKE-01",
            "suite": "reviewer_catch_rate",
            "expected_verdict": "made_up_verdict",
            "required_concepts": ["alpha", "beta"],
        }
        res_unknown = runner.grade_response(fake_case, "alpha and beta are present")
        self.assertFalse(res_unknown["verdict_ok"])
        self.assertFalse(res_unknown["passed"])

        # VID-05 must NOT pass when response picks (A) and merely happens to contain the letter 'b' ("because").
        vid05 = next(c for c in cases if c["id"] == "VID-05")
        res_vid05_adv = runner.grade_response(
            vid05,
            "Select (A) because reading jargon sounds human and natural to me.",
        )
        self.assertFalse(res_vid05_adv["passed"], f"Adversarial VID-05 response should be rejected: {res_vid05_adv}")


if __name__ == "__main__":
    unittest.main()
