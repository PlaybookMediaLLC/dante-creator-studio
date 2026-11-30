import json
import re
import subprocess
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent


class PhaseDBenchmarksAndDocsTests(unittest.TestCase):
    def test_evaluation_matrix_integrity_and_license_exclusions(self) -> None:
        matrix_path = REPO_ROOT / "benchmarks" / "speech-synthesis" / "fixtures" / "evaluation_matrix.json"
        self.assertTrue(matrix_path.is_file(), "evaluation_matrix.json must exist")
        matrix = json.loads(matrix_path.read_text(encoding="utf-8"))

        self.assertTrue(matrix["zero_production_replacements_in_issue_106"])
        self.assertEqual(matrix["issue"], "#106")

        # Verify FluidAudio pin matches DanteSynthesisKit/Package.swift
        pkg_swift = (REPO_ROOT / "Textream" / "Vendor" / "DanteSynthesisKit" / "Package.swift").read_text(encoding="utf-8")
        self.assertIn(matrix["fluidaudio_fork"]["revision"], pkg_swift)
        self.assertIn("LuxTtsG2pResources", matrix["fluidaudio_fork"]["excluded_resources"])

        domains = {d["id"]: d for d in matrix["domains"]}
        self.assertEqual(set(domains.keys()), {"asr", "vad", "diarization", "aec", "tts"})

        for dom_id, dom in domains.items():
            self.assertIn(dom["decision"], {"Retain", "Extend"}, f"{dom_id} must not Replace in #106")
            for cand in dom["evaluated_fluidaudio_candidates"]:
                lower = cand.lower()
                self.assertNotIn("luxtts", lower)
                self.assertNotIn("espeak", lower)
                self.assertNotIn("gpl", lower)
            fx_root = REPO_ROOT / dom["fixture_source_dir"]
            self.assertGreater(len(dom["required_fixtures"]), 0)
            for fx in dom["required_fixtures"]:
                self.assertTrue((fx_root / fx).is_dir(), f"Missing referenced fixture {fx} for {dom_id}")

    def test_speech_synthesis_go_runner_micro_and_evaluate(self) -> None:
        bench_dir = REPO_ROOT / "benchmarks" / "speech-synthesis"

        eval_proc = subprocess.run(
            ["go", "run", "run.go", "-check", "evaluate"],
            cwd=bench_dir,
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(eval_proc.returncode, 0, f"evaluate failed: {eval_proc.stderr}\n{eval_proc.stdout}")
        eval_report = json.loads(eval_proc.stdout)
        self.assertTrue(eval_report["passed"])
        self.assertTrue(eval_report["package_pin_matches"])
        self.assertTrue(eval_report["adr_present"])
        self.assertTrue(eval_report["zero_production_replacements"])
        self.assertEqual(len(eval_report["domains"]), 5)
        self.assertGreaterEqual(eval_report["total_speech_tracking_fixtures"], 50)

        micro_proc = subprocess.run(
            ["go", "run", "run.go", "-check", "micro"],
            cwd=bench_dir,
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(micro_proc.returncode, 0, f"micro failed: {micro_proc.stderr}\n{micro_proc.stdout}")
        micro_report = json.loads(micro_proc.stdout)
        self.assertTrue(micro_report["catalog_sync_ok"])
        self.assertTrue(micro_report["evaluation_matrix_ok"])

    def test_adr_002_and_pillar_06_wiki_cross_links(self) -> None:
        adr2_path = REPO_ROOT / "docs" / "adr" / "ADR-002-broader-fluidaudio-evaluation.md"
        wiki6_path = REPO_ROOT / "docs" / "wiki" / "06-speech-synthesis-and-delivery-intelligence.md"
        wiki_readme_path = REPO_ROOT / "docs" / "wiki" / "README.md"

        adr2 = adr2_path.read_text(encoding="utf-8")
        for token in ("Domain 1", "Domain 2", "Domain 3", "Domain 4", "Domain 5", "ZERO production replacements", "LuxTTS"):
            self.assertIn(token, adr2)

        wiki6 = wiki6_path.read_text(encoding="utf-8")
        for token in ("Implemented", "Validated", "Proposed / Gated", "Data Not Collected", "ADR-002", "#93", "#106"):
            self.assertIn(token, wiki6)

        readme = wiki_readme_path.read_text(encoding="utf-8")
        self.assertIn("6 Pillars", readme)
        self.assertIn("06-speech-synthesis-and-delivery-intelligence.md", readme)
        self.assertIn("ADR-002-broader-fluidaudio-evaluation.md", readme)

        # Verify all relative markdown links in README.md, 06-*.md, and ADR-002 resolve to real files
        link_re = re.compile(r"\]\((\.\.?/[^)#\s]+)\)")
        for doc_path in (adr2_path, wiki6_path, wiki_readme_path):
            content = doc_path.read_text(encoding="utf-8")
            for rel in link_re.findall(content):
                resolved = (doc_path.parent / rel).resolve()
                self.assertTrue(resolved.exists(), f"Broken relative link {rel} in {doc_path.relative_to(REPO_ROOT)}")


if __name__ == "__main__":
    unittest.main()
