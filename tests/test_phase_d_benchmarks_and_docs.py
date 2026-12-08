import copy
import json
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
BENCH_DIR = REPO_ROOT / "benchmarks" / "speech-synthesis"
MATRIX_PATH = BENCH_DIR / "fixtures" / "evaluation_matrix.json"


class PhaseDBenchmarksAndDocsTests(unittest.TestCase):
    def _run_go(self, *args: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            ["go", "run", "run.go", *args],
            cwd=BENCH_DIR,
            capture_output=True,
            text=True,
            check=False,
        )

    def test_evaluation_matrix_integrity_and_license_exclusions(self) -> None:
        self.assertTrue(MATRIX_PATH.is_file(), "evaluation_matrix.json must exist")
        matrix = json.loads(MATRIX_PATH.read_text(encoding="utf-8"))

        self.assertTrue(matrix["zero_production_replacements_in_issue_106"])
        self.assertEqual(matrix["issue"], "#106")

        # Verify FluidAudio pin matches BOTH Package.swift AND Package@swift-6.2.swift
        rev = matrix["fluidaudio_fork"]["revision"]
        self.assertRegex(rev, r"^[0-9a-f]{40}$")
        pkg_swift = (REPO_ROOT / "Textream" / "Vendor" / "DanteSynthesisKit" / "Package.swift").read_text(encoding="utf-8")
        pkg_62 = (REPO_ROOT / "Textream" / "Vendor" / "DanteSynthesisKit" / "Package@swift-6.2.swift").read_text(encoding="utf-8")
        self.assertIn(f'revision: "{rev}"', pkg_swift)
        self.assertIn(f'revision: "{rev}"', pkg_62)
        self.assertIn("LuxTtsG2pResources", matrix["fluidaudio_fork"]["excluded_resources"])

        domains = {d["id"]: d for d in matrix["domains"]}
        self.assertEqual(set(domains.keys()), {"asr", "vad", "diarization", "aec", "tts"})

        for dom_id, dom in domains.items():
            self.assertIn(dom["decision"], {"Retain", "Extend"}, f"{dom_id} must not Replace in #106")
            self.assertGreater(len(dom["evaluated_fluidaudio_candidates"]), 0)
            for cand in dom["evaluated_fluidaudio_candidates"]:
                lower = cand.lower()
                for forbidden in ("luxtts", "espeak", "gpl", "agpl", "lgpl", "cc-by-sa", "cloning"):
                    self.assertNotIn(forbidden, lower)
            fx_root = REPO_ROOT / dom["fixture_source_dir"]
            self.assertGreater(len(dom["required_fixtures"]), 0)
            for fx in dom["required_fixtures"]:
                self.assertTrue((fx_root / fx).is_dir(), f"Missing referenced fixture {fx} for {dom_id}")

    def test_speech_synthesis_go_runner_micro_evaluate_and_fail_closed_hardware(self) -> None:
        eval_proc = self._run_go("-check", "evaluate")
        self.assertEqual(eval_proc.returncode, 0, f"evaluate failed: {eval_proc.stderr}\n{eval_proc.stdout}")
        eval_report = json.loads(eval_proc.stdout)
        self.assertTrue(eval_report["passed"])
        self.assertTrue(eval_report["package_pin_matches"])
        self.assertTrue(eval_report["swift_62_pin_matches"])
        self.assertTrue(eval_report["luxtts_resource_excluded"])
        self.assertTrue(eval_report["adr_present"])
        self.assertTrue(eval_report["zero_production_replacements"])
        self.assertEqual(len(eval_report["domains"]), 5)
        self.assertGreaterEqual(eval_report["total_speech_tracking_fixtures"], 50)

        # Use -skip-swift so Python unit tests remain fast & offline on macOS too
        micro_proc = self._run_go("-check", "-skip-swift", "micro")
        self.assertEqual(micro_proc.returncode, 0, f"micro failed: {micro_proc.stderr}\n{micro_proc.stdout}")
        micro_report = json.loads(micro_proc.stdout)
        self.assertTrue(micro_report["catalog_sync_ok"])
        self.assertTrue(micro_report["evaluation_matrix_ok"])

        # hardware -check MUST fail closed (non-zero) until physical Core ML soak assertions run
        hw_proc = self._run_go("-check", "hardware")
        self.assertNotEqual(hw_proc.returncode, 0, "hardware -check must fail closed")

        # Invalid mode must fail closed
        bad_mode = self._run_go("bogus-mode")
        self.assertNotEqual(bad_mode.returncode, 0)

    def test_speech_synthesis_go_runner_rejects_mutated_invalid_matrices(self) -> None:
        base_matrix = json.loads(MATRIX_PATH.read_text(encoding="utf-8"))

        mutations: list[tuple[str, dict]] = []

        # 1. Disallowed "Replace" decision
        m_replace = copy.deepcopy(base_matrix)
        m_replace["domains"][0]["decision"] = "Replace"
        mutations.append(("replace_decision", m_replace))

        # 2. Forbidden LuxTTS / GPL candidate
        m_lux = copy.deepcopy(base_matrix)
        m_lux["domains"][4]["evaluated_fluidaudio_candidates"].append("LuxTTS")
        mutations.append(("luxtts_candidate", m_lux))

        # 3. Missing LuxTtsG2pResources exclusion
        m_excl = copy.deepcopy(base_matrix)
        m_excl["fluidaudio_fork"]["excluded_resources"] = []
        mutations.append(("missing_luxtts_exclusion", m_excl))

        # 4. Mismatched SHA pin
        m_sha = copy.deepcopy(base_matrix)
        m_sha["fluidaudio_fork"]["revision"] = "0" * 40
        mutations.append(("mismatched_sha", m_sha))

        # 5. Empty ADR path (must not treat repo root directory as valid ADR)
        m_adr = copy.deepcopy(base_matrix)
        m_adr["adr"] = ""
        mutations.append(("empty_adr", m_adr))

        # 6. Empty required_fixtures
        m_empty_fx = copy.deepcopy(base_matrix)
        m_empty_fx["domains"][1]["required_fixtures"] = []
        mutations.append(("empty_fixtures", m_empty_fx))

        # 7. Path traversal fixture name
        m_trav = copy.deepcopy(base_matrix)
        m_trav["domains"][0]["required_fixtures"] = [".."]
        mutations.append(("traversal_fixture", m_trav))

        # 8. Missing domain
        m_missing_dom = copy.deepcopy(base_matrix)
        m_missing_dom["domains"] = m_missing_dom["domains"][:-1]
        mutations.append(("missing_domain", m_missing_dom))

        with tempfile.TemporaryDirectory(prefix="dante-phase-d-matrix-") as tmpdir:
            for label, payload in mutations:
                tmp_matrix = Path(tmpdir) / f"{label}.json"
                tmp_matrix.write_text(json.dumps(payload), encoding="utf-8")
                proc = self._run_go("-check", "-matrix", str(tmp_matrix), "evaluate")
                self.assertNotEqual(proc.returncode, 0, f"Expected failure for mutation {label}, stdout={proc.stdout}")
                report = json.loads(proc.stdout)
                self.assertFalse(report["passed"], f"Expected passed=False for {label}")

    def test_adr_002_and_pillar_06_wiki_cross_links(self) -> None:
        adr2_path = REPO_ROOT / "docs" / "adr" / "ADR-015-broader-fluidaudio-evaluation.md"
        wiki5_path = REPO_ROOT / "docs" / "wiki" / "05-distribution-platform-expansion-monetization.md"
        wiki6_path = REPO_ROOT / "docs" / "wiki" / "06-speech-synthesis-and-delivery-intelligence.md"
        wiki_readme_path = REPO_ROOT / "docs" / "wiki" / "README.md"

        adr2 = adr2_path.read_text(encoding="utf-8")
        for token in (
            "Domain 1",
            "Domain 2",
            "Domain 3",
            "Domain 4",
            "Domain 5",
            "VoiceActivityDetector",
            "RecognitionRestartPolicy",
            "Package@swift-6.2.swift",
            "ZERO production replacements",
            "LuxTTS",
        ):
            self.assertIn(token, adr2)

        wiki6 = wiki6_path.read_text(encoding="utf-8")
        for token in (
            "Implemented",
            "Validated",
            "Proposed / Gated",
            "Data Not Collected",
            "ADR-015",
            "DanteSynthesisKit/Models/SynthesisModelManager.swift",
            "HighlightingTextEditor.swift",
            "BracketHighlightingTextEditor.swift",
            "#93",
            "#106",
        ):
            self.assertIn(token, wiki6)

        readme = wiki_readme_path.read_text(encoding="utf-8")
        self.assertIn("6 Pillars", readme)
        self.assertIn("06-speech-synthesis-and-delivery-intelligence.md", readme)
        self.assertIn("ADR-015-broader-fluidaudio-evaluation.md", readme)

        # Verify all relative markdown links resolve to real files
        link_re = re.compile(r"\]\((\.\.?/[^)#\s]+)\)")
        for doc_path in (adr2_path, wiki5_path, wiki6_path, wiki_readme_path):
            content = doc_path.read_text(encoding="utf-8")
            for rel in link_re.findall(content):
                resolved = (doc_path.parent / rel).resolve()
                self.assertTrue(resolved.exists(), f"Broken relative link {rel} in {doc_path.relative_to(REPO_ROOT)}")


if __name__ == "__main__":
    unittest.main()
