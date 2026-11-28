"""Run the production dictation lifecycle and transcript checks without an audio device."""
import pathlib
import platform
import shutil
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]


@unittest.skipUnless(platform.system() == "Darwin" and shutil.which("swiftc"), "requires macOS Swift and Speech")
class DictationTests(unittest.TestCase):
    def test_dictation_regressions(self):
        with tempfile.TemporaryDirectory(prefix="dante-dictation-tests-") as directory:
            binary = pathlib.Path(directory) / "dictation-checks"
            compilation = subprocess.run([
                "swiftc", "-swift-version", "5", "-parse-as-library",
                str(ROOT / "Textream/Textream/DictationText.swift"),
                str(ROOT / "Textream/Textream/AppleDictationSession.swift"),
                str(ROOT / "Textream/Textream/HighlightingTextEditor.swift"),
                str(ROOT / "Textream/Textream/TextDirection.swift"),
                str(ROOT / "Textream/Shared/PromptMatcher.swift"),
                str(ROOT / "Textream/Shared/PromptTextProcessor.swift"),
                str(ROOT / "Textream/Shared/SpeechTextAlignment.swift"),
                str(ROOT / "Textream/Shared/SpeechModelOwnership.swift"),
                str(ROOT / "tests/swift/dictation_checks.swift"),
                "-o", str(binary),
            ], capture_output=True, text=True, timeout=120)
            self.assertEqual(compilation.returncode, 0, compilation.stderr)
            result = subprocess.run([str(binary), str(ROOT)],
                                    capture_output=True, text=True, timeout=30)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("Dictation regression checks passed", result.stdout)
            print(result.stdout, end="")


if __name__ == "__main__":
    unittest.main()
