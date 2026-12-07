"""Mutation Testing Self-Verification Suite (`Section 10`, `ADR-004`).

Verifies that our isolated-sandbox mutation engine detects realistic injected
defects across critical Python & TypeScript golden paths. Skips recursive
self-execution when already inside a mutation sandbox (`DANTE_MUTATION_SANDBOX=1`).
"""

from __future__ import annotations

import os
from pathlib import Path
import unittest

from tooling.guardrails.mutation_runner import run_mutation_testing

REPO_ROOT = Path(__file__).resolve().parents[1]


class MutationTestingEffectivenessTests(unittest.TestCase):
    def test_targeted_python_and_web_mutants_are_killed(self) -> None:
        if os.environ.get("DANTE_MUTATION_SANDBOX") == "1":
            # Prevent recursive nested mutation sandboxes; still assert env invariant.
            self.assertEqual(os.environ.get("DANTE_MUTATION_SANDBOX"), "1")
            return

        # Run a fast representative cross-module slice during unittest discovery;
        # full 22-mutant sweep runs via `tooling/guardrails/cli.py mutate` (and guardrails.yml).
        py_sample = {"MUT-13", "MUT-18", "MUT-20"}
        web_ready = (REPO_ROOT / "web/node_modules/.bin/vitest").is_file()
        sample_ids = py_sample | ({"MUT-02", "MUT-06"} if web_ready else set())
        outcome = run_mutation_testing(REPO_ROOT, only_mutant_ids=sample_ids)
        self.assertTrue(outcome.passed, f"Surviving mutants or errors: {outcome.errors}")
        self.assertEqual(outcome.metrics["killed_mutants"], len(sample_ids))
        self.assertEqual(outcome.metrics["surviving_mutants"], 0)
        self.assertEqual(outcome.metrics["overall_score_percent"], 100.0)


if __name__ == "__main__":
    unittest.main()
