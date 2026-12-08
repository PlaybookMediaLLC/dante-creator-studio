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


if __name__ == "__main__":
    unittest.main()
