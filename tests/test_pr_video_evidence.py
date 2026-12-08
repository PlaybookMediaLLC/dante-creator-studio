"""Unit and contract tests for the Dante for Creators PR video evidence pipeline."""

from __future__ import annotations

import hashlib
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock
import urllib.error
import urllib.request

ROOT = Path(__file__).resolve().parents[1]
TOOLING = ROOT / "tooling" / "pr-video-evidence"
if str(TOOLING) not in sys.path:
    sys.path.insert(0, str(TOOLING))

import cli  # noqa: E402
from composer import (  # noqa: E402
    CaptionCue,
    _parse_duration,
    write_captions_and_transcript,
)
from evidence import (  # noqa: E402
    MARKER_END,
    MARKER_START,
    build_manifest,
    extract_manifest_from_pr_body,
    render_pr_markdown,
    scan_for_secrets,
)
from playwright_capture import build_route_url  # noqa: E402
import tts  # noqa: E402
from validator import (  # noqa: E402
    find_forbidden_committed_media,
    git_changed_files,
    validate_manifest,
    validate_pr_body,
)


def _sample_manifest(commit_sha: str = "a" * 40) -> dict:
    return build_manifest(
        repository="PlaybookMediaLLC/textream",
        branch="feat/pr-video-evidence-workflow",
        commit_sha=commit_sha,
        pr_number=19,
        application_route="/ -> /docs/ -> /support.html",
        test_environment="Ubuntu 24.04 · Chromium Playwright (isolated localhost)",
        acceptance_criteria=[
            {
                "criterion": "Landing page renders and navigates to Creator Guide",
                "timestamp": "00:00",
                "route": "/",
                "passed": True,
                "detail": "Observed Creator Guide heading",
            }
        ],
        assertion_results=[
            {
                "beat": 1,
                "description": "Hero heading visible",
                "expected": "Stay on script",
                "observed": "visible=True",
                "passed": True,
            }
        ],
        test_suites=[
            {
                "command": "python3 -B -m unittest discover -s tests -p 'test_*.py' -v",
                "status": "passed",
                "exit_code": 0,
                "detail": "Ran 18 tests\nOK",
            },
            {
                "command": "xcodebuild test -scheme Textream",
                "status": "skipped",
                "exit_code": None,
                "detail": "Requires macOS host; verified on GitHub Actions macos-26 runner",
            },
        ],
        video={
            "path": "/home/tester/.pr-evidence/latest/evidence.mp4",
            "url": "https://example.invalid/evidence.mp4",
            "codec": "h264",
            "audio_codec": "aac",
            "width": 1920,
            "height": 1080,
            "fps": 30.0,
            "duration_seconds": 48.2,
            "audio_duration_seconds": 48.2,
            "size_bytes": 2_400_000,
            "sha256": "b" * 64,
        },
        tts={"provider": "kokoro", "voice": "af_heart"},
        artifacts={
            "raw_video": ".pr-evidence/latest/raw_capture.webm",
            "trace": ".pr-evidence/latest/trace.zip",
            "transcript": ".pr-evidence/latest/transcript.txt",
            "captions_srt": ".pr-evidence/latest/captions.srt",
            "captions_vtt": ".pr-evidence/latest/captions.vtt",
        },
        review_report={
            "repository": "PlaybookMediaLLC/textream",
            "base_branch": "master",
            "reviewed_commit_sha": commit_sha,
            "reviewer_identities": ["senior-code-critic", "review-changes", "ponytail-review"],
            "findings_by_severity": {"P0": 0, "P1": 0, "P2": 0, "P3": 1},
            "unresolved_blocking_findings": [],
            "final_recommendation": "approved",
        },
        known_limitations=["macOS Xcode suite skipped on Linux devbox."],
    )


class PRVideoEvidenceValidatorTests(unittest.TestCase):
    def test_valid_manifest_round_trips_and_sanitizes_local_paths(self) -> None:
        sha = "1234567890abcdef1234567890abcdef12345678"
        manifest = _sample_manifest(commit_sha=sha)
        manifest["video"]["url"] = "file:///home/tester/.pr-evidence/latest/evidence.mp4"
        md = render_pr_markdown(manifest)

        self.assertIn("### Narrated verification", md)
        self.assertIn("### Demonstrated behavior", md)
        self.assertIn("### Automated checks", md)
        self.assertIn("### Consolidated engineering review", md)
        self.assertIn("### Known limitations", md)
        # Local usernames/paths and file:// URLs must not leak into PR markdown
        self.assertNotIn("/home/tester", md)
        self.assertNotIn("file://", md)
        # Multi-line test suite detail must collapse onto one markdown bullet line
        self.assertIn("(Ran 18 tests OK)", md)

        extracted = extract_manifest_from_pr_body(md)
        self.assertIsNotNone(extracted)
        assert extracted is not None
        self.assertEqual(extracted["commit_sha"], sha)
        self.assertEqual(extracted["video"]["path"], "evidence.mp4")

        # Sanitized local file:// becomes placeholder, which MUST fail strict PR validation (pr_context=True)
        res_placeholder = validate_pr_body(md, expected_sha=sha, changed_files=["AGENTS.md", "docs/index.html"])
        self.assertFalse(res_placeholder.passed)
        self.assertTrue(any("verifiable 'https://' URL" in e for e in res_placeholder.errors))

        # Verifiable HTTPS artifact URL passes PR validation cleanly
        manifest["video"]["url"] = "https://github.com/PlaybookMediaLLC/dante-creator-studio/actions/runs/98765"
        md_https = render_pr_markdown(manifest)
        res = validate_pr_body(md_https, expected_sha=sha, changed_files=["AGENTS.md", "docs/index.html"])
        self.assertTrue(res.passed, res.errors)
        self.assertEqual(res.errors, [])

        # High-risk security file change requires security specialist reviewer
        res_missing_spec = validate_pr_body(
            md_https,
            expected_sha=sha,
            changed_files=["Textream/Textream/DirectorServer.swift"],
        )
        self.assertFalse(res_missing_spec.passed)
        self.assertTrue(any("specialist" in e.lower() for e in res_missing_spec.errors))

    def test_stale_commit_sha_is_rejected(self) -> None:
        manifest = _sample_manifest(commit_sha="a" * 40)
        res = validate_manifest(manifest, expected_sha="b" * 40)
        self.assertFalse(res.passed)
        self.assertTrue(any("Stale evidence" in e for e in res.errors))

    def test_review_and_test_gate_allowlists_prevent_bypasses(self) -> None:
        sha = "a" * 40
        manifest = _sample_manifest(commit_sha=sha)
        manifest["review_report"]["final_recommendation"] = "pending"
        manifest["review_report"]["reviewed_commit_sha"] = "0" * 40
        manifest["review_report"]["reviewer_identities"] = ["self"]
        manifest["test_suites"] = [{"command": "pytest", "status": "error", "detail": "boom"}]
        manifest["video"]["audio_duration_seconds"] = 0.0
        manifest["assertion_results"] = []

        res = validate_manifest(manifest, expected_sha=sha)
        self.assertFalse(res.passed)
        joined = "\n".join(res.errors)
        self.assertIn("recommendation must be approved", joined)
        self.assertIn("Stale independent review", joined)
        self.assertIn("missing mandatory core reviewer", joined)
        self.assertIn("disallowed status 'error'", joined)
        self.assertIn("At least one automated test suite", joined)
        self.assertIn("audio_duration_seconds > 0", joined)
        self.assertIn("assertion_results", joined)

    def test_pr_body_rejects_file_url_in_video_metadata(self) -> None:
        sha = "a" * 40
        manifest = _sample_manifest(commit_sha=sha)
        manifest["video"]["url"] = "file:///tmp/demo.mp4"
        raw_body = f"{MARKER_START}\n```json\n{json.dumps(manifest)}\n```\n{MARKER_END}"
        res = validate_pr_body(raw_body, expected_sha=sha)
        self.assertFalse(res.passed)
        self.assertTrue(any("file://" in e for e in res.errors))

    def test_untrusted_malformed_pr_bodies_do_not_crash_and_still_run_security_checks(self) -> None:
        # 1. Reversed markers return None
        reversed_body = f"{MARKER_END} hello {MARKER_START} {{\"a\": 1}}"
        self.assertIsNone(extract_manifest_from_pr_body(reversed_body))

        # 2. Non-dict JSON payloads never raise unhandled exceptions
        for payload in ("[]", "123", '"hello"', "null"):
            with self.subTest(payload=payload):
                body = f"{MARKER_START}\n{payload}\n{MARKER_END}"
                res = validate_pr_body(body, expected_sha="a" * 40)
                self.assertFalse(res.passed)

        # 3. Wrong nested field types never raise AttributeError/ValueError
        bad_types = _sample_manifest()
        bad_types["waiver"] = True
        bad_types["video"] = {"codec": "h264", "audio_codec": "aac", "width": "1920px", "fps": "bad"}
        bad_types["tts"] = "kokoro"
        bad_types["acceptance_criteria"] = ["not-a-dict"]
        bad_types["assertion_results"] = "bad"
        bad_types["test_suites"] = ["pytest"]
        bad_types["review_report"] = "approved"
        res_types = validate_manifest(bad_types, expected_sha="a" * 40)
        self.assertFalse(res_types.passed)
        self.assertGreaterEqual(len(res_types.errors), 5)

        # 4. Malformed JSON STILL reports forbidden committed media and leaked secrets
        fake_pat = "ghp_" + "A1b2C3d4E5f6G7h8I9j0K1l2"
        corrupt_body = f"{MARKER_START}\n{{not-valid-json}}\n{MARKER_END}\nleaked={fake_pat}"
        res_corrupt = validate_pr_body(
            corrupt_body,
            expected_sha="a" * 40,
            changed_files=["recordings/demo.mp4"],
        )
        self.assertFalse(res_corrupt.passed)
        joined = "\n".join(res_corrupt.errors)
        self.assertIn("Malformed JSON", joined)
        self.assertIn("recordings/demo.mp4", joined)
        self.assertIn("github_pat", joined)

    def test_video_spec_violations_are_rejected(self) -> None:
        manifest = _sample_manifest()
        manifest["video"]["codec"] = "vp9"
        manifest["video"]["audio_codec"] = "opus"
        manifest["video"]["width"] = 640
        manifest["video"]["fps"] = 10
        manifest["tts"] = {}
        res = validate_manifest(manifest, expected_sha="a" * 40)
        self.assertFalse(res.passed)
        joined = "\n".join(res.errors)
        self.assertIn("h264", joined)
        self.assertIn("aac", joined)
        self.assertIn("resolution", joined)
        self.assertIn("frame rate", joined)
        self.assertIn("tts.provider", joined)

    def test_documented_waiver_passes_and_empty_waiver_fails(self) -> None:
        manifest = _sample_manifest()
        manifest["video"] = None
        manifest["tts"] = None
        manifest["acceptance_criteria"] = []
        manifest["assertion_results"] = []
        manifest["waiver"] = {
            "reason": "License copyright year text-only change with zero runtime impact.",
            "equivalent_artifacts": ["git diff LICENSE", "CI unit tests passed"],
        }
        ok = validate_manifest(manifest, expected_sha="a" * 40)
        self.assertTrue(ok.passed, ok.errors)

        manifest["waiver"] = {"reason": "skip", "equivalent_artifacts": []}
        bad = validate_manifest(manifest, expected_sha="a" * 40)
        self.assertFalse(bad.passed)
        self.assertGreaterEqual(len(bad.errors), 2)

    def test_secret_scanner_blocks_env_and_json_credentials(self) -> None:
        fake_pat = "ghp_" + "A1b2C3d4E5f6G7h8I9j0K1l2"
        self.assertIn("github_pat", scan_for_secrets(f"token={fake_pat}"))
        json_apple = json.dumps(
            {
                "APPLE_APP_PASSWORD": "abcd-efgh-ijkl-mnop",
                "MACOS_CERT_PASSWORD": "super-secret-cert-pass",
            }
        )
        hits = scan_for_secrets(json_apple)
        self.assertIn("apple_app_password", hits)
        self.assertIn("macos_signing_secret", hits)

    def test_binary_media_guard_blocks_recordings_including_non_ascii_paths(self) -> None:
        changed = [
            "AGENTS.md",
            "docs/video.mp4",
            "docs/video.gif",
            "recordings/démo.mp4",
            "nested/.pr-evidence/run/output.txt",
            "TRACE.ZIP",
            "tmp/audio.wav",
        ]
        violations = find_forbidden_committed_media(changed)
        self.assertNotIn("docs/video.mp4", violations)
        self.assertNotIn("docs/video.gif", violations)
        self.assertIn("recordings/démo.mp4", violations)
        self.assertIn("nested/.pr-evidence/run/output.txt", violations)
        self.assertIn("TRACE.ZIP", violations)
        self.assertIn("tmp/audio.wav", violations)

        # Verify git_changed_files handles non-ASCII filenames with core.quotePath=false -z
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            subprocess.run(["git", "init", "-q"], cwd=repo, check=True)
            subprocess.run(["git", "config", "user.email", "test@example.invalid"], cwd=repo, check=True)
            subprocess.run(["git", "config", "user.name", "Test"], cwd=repo, check=True)
            (repo / "README.md").write_text("base\n", encoding="utf-8")
            subprocess.run(["git", "add", "README.md"], cwd=repo, check=True)
            subprocess.run(["git", "commit", "-q", "-m", "base"], cwd=repo, check=True)
            base_sha = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=repo, text=True).strip()

            media_file = repo / "démo.mp4"
            media_file.write_bytes(b"fake")
            subprocess.run(["git", "add", "démo.mp4"], cwd=repo, check=True)
            subprocess.run(["git", "commit", "-q", "-m", "add media"], cwd=repo, check=True)

            diff_files = git_changed_files(repo, base_sha, "HEAD")
            self.assertIn("démo.mp4", diff_files)
            self.assertIn("démo.mp4", find_forbidden_committed_media(diff_files))

    def test_caption_generation_and_duration_parsing(self) -> None:
        self.assertEqual(_parse_duration("N/A", fallback=0.0), 0.0)
        self.assertEqual(_parse_duration("", fallback=1.5), 1.5)
        self.assertEqual(_parse_duration(None, fallback=2.0), 2.0)
        self.assertAlmostEqual(_parse_duration("12.345"), 12.345)

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cues = [
                CaptionCue(
                    index=0,
                    start_seconds=0.0,
                    end_seconds=4.5,
                    text="Clicking the Creator Guide CTA navigates to the live documentation route.",
                    wav_path=root / "0.wav",
                ),
                CaptionCue(
                    index=1,
                    start_seconds=5.0,
                    end_seconds=9.25,
                    text="Requesting a missing route returns HTTP 404 deterministically.",
                    wav_path=root / "1.wav",
                ),
            ]
            srt = root / "captions.srt"
            vtt = root / "captions.vtt"
            txt = root / "transcript.txt"
            write_captions_and_transcript(cues, srt, vtt, txt)

            self.assertIn("00:00:00,000 --> 00:00:04,500", srt.read_text(encoding="utf-8"))
            self.assertTrue(vtt.read_text(encoding="utf-8").startswith("WEBVTT\n"))
            self.assertIn("HTTP 404 deterministically", txt.read_text(encoding="utf-8"))

    def test_tts_checksum_verification_secret_blocking_and_hyphen_safety(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            dest = Path(tmp) / "model.bin"
            payload = b"hello kokoro model payload"
            good_sha = hashlib.sha256(payload).hexdigest()

            class _FakeResp(io.BytesIO):
                def __enter__(self):
                    return self

                def __exit__(self, *args):
                    return False

            with mock.patch.object(tts.urllib.request, "urlopen", return_value=_FakeResp(payload)):
                with self.assertRaises(RuntimeError):
                    tts._download_if_missing("https://example.invalid/m", dest, expected_sha256="0" * 64)
                self.assertFalse(dest.exists())

            with mock.patch.object(tts.urllib.request, "urlopen", return_value=_FakeResp(payload)):
                result = tts._download_if_missing("https://example.invalid/m", dest, expected_sha256=good_sha)
                self.assertEqual(result, dest)
                self.assertEqual(dest.read_bytes(), payload)

            # Secret blocking before OpenAI outbound HTTP call
            with mock.patch.dict(os.environ, {"OPENAI_API_KEY": "test-dummy-key"}):
                engine = tts.TTSEngine(provider="openai")
                fake_pat = "ghp_" + "A1b2C3d4E5f6G7h8I9j0K1l2"
                with mock.patch.object(tts.urllib.request, "urlopen") as mock_open:
                    with self.assertRaises(RuntimeError):
                        engine.synthesize(f"Leaked token {fake_pat}", Path(tmp) / "out.wav")
                    mock_open.assert_not_called()

            # Leading-hyphen narration uses --stdin with espeak-ng
            with mock.patch.object(tts.shutil, "which", side_effect=lambda x: "/usr/bin/espeak-ng" if x == "espeak-ng" else None):
                eng = tts.TTSEngine(provider="espeak-ng")
                with mock.patch.object(tts.subprocess, "run") as mock_run:
                    eng._synthesize_espeak("-DanteSeedDemoScripts enables seeded demo scripts", Path(tmp) / "raw.wav")
                    called_argv = mock_run.call_args[0][0]
                    self.assertIn("--stdin", called_argv)
                    self.assertEqual(mock_run.call_args[1]["input"], "-DanteSeedDemoScripts enables seeded demo scripts")

    def test_cli_validate_handles_corrupt_json_and_path_traversal_guards(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            bad_manifest = Path(tmp) / "bad.json"
            bad_manifest.write_text("{corrupt", encoding="utf-8")
            proc = subprocess.run(
                [sys.executable, "-B", str(TOOLING / "cli.py"), "validate", "--manifest", str(bad_manifest)],
                capture_output=True,
                text=True,
            )
            self.assertEqual(proc.returncode, 1)
            data = json.loads(proc.stdout)
            self.assertFalse(data["passed"])
            self.assertTrue(any("Validation error" in e for e in data["errors"]))

            with self.assertRaises(ValueError):
                cli._resolve_repo_static_dir("../../etc")
            with self.assertRaises(FileNotFoundError):
                cli._load_review_report(Path(tmp) / "does-not-exist.json", "a" * 40, "PlaybookMediaLLC/textream")

        self.assertEqual(build_route_url("http://127.0.0.1:8080", "docs/"), "http://127.0.0.1:8080/docs/")
        self.assertEqual(build_route_url("http://127.0.0.1:8080/", "/support.html"), "http://127.0.0.1:8080/support.html")

    def test_terminal_verification_console_serves_200_and_404(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            url_file = Path(tmp) / "server_url.txt"
            env = os.environ.copy()
            env["PR_EVIDENCE_URL_FILE"] = str(url_file)
            env["PR_EVIDENCE_COMMIT"] = "abcdef1234567890"
            env["PR_EVIDENCE_BRANCH"] = "feat/test"
            env["PR_EVIDENCE_TEST_RESULTS"] = json.dumps(
                [{"command": "python3 -B -m unittest", "status": "passed", "detail": "OK <escaped>"}]
            )
            proc = subprocess.Popen(
                [sys.executable, "-B", str(TOOLING / "scenarios" / "terminal_verification.py")],
                env=env,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            try:
                deadline = time.monotonic() + 10.0
                base_url = ""
                while time.monotonic() < deadline:
                    if url_file.exists() and url_file.read_text(encoding="utf-8").strip():
                        base_url = url_file.read_text(encoding="utf-8").strip()
                        break
                    time.sleep(0.1)
                self.assertTrue(base_url.startswith("http://127.0.0.1:"))

                with urllib.request.urlopen(base_url + "/", timeout=5) as resp:
                    self.assertEqual(resp.status, 200)
                    body = resp.read().decode("utf-8")
                    self.assertIn("abcdef123456", body)
                    self.assertIn("OK &lt;escaped&gt;", body)

                with self.assertRaises(urllib.error.HTTPError) as ctx:
                    urllib.request.urlopen(base_url + "/missing", timeout=5)
                self.assertEqual(ctx.exception.code, 404)
            finally:
                proc.terminate()
                proc.wait(timeout=5)

    def test_repository_policy_and_workflow_files_are_wired(self) -> None:
        agents_md = (ROOT / "AGENTS.md").read_text(encoding="utf-8")
        claude_md = (ROOT / "CLAUDE.md").read_text(encoding="utf-8")
        skill_md = (ROOT / ".agents/skills/pr-video-evidence/SKILL.md").read_text(encoding="utf-8")
        workflow = (ROOT / ".github/workflows/pr-video-evidence.yml").read_text(encoding="utf-8")
        gitignore = (ROOT / ".gitignore").read_text(encoding="utf-8")

        self.assertIn("pr-video-evidence", agents_md)
        self.assertIn("senior-code-critic", agents_md)
        self.assertIn("review-changes", agents_md)
        self.assertIn("ponytail-review", agents_md)
        self.assertIn("AGENTS.md", claude_md)
        self.assertIn("name: pr-video-evidence", skill_md)
        self.assertIn("name: pr-video-evidence", workflow)
        self.assertIn("concurrency:", workflow)
        self.assertIn(".pr-evidence/", gitignore)
        self.assertIn("__pycache__/", gitignore)

    def test_human_narration_quality_and_anti_robotic_guards(self) -> None:
        import struct
        import wave

        # 1. Empirically G2P-verified spoken normalization preserves native Kokoro terms
        #    (AI, API/APIs, URL/URLs, UI/UIs, macOS, iOS, ../support.html) while fixing real pitfalls
        spoken = tts.prepare_speech_text(
            "Verify Local AI Models, macOS & iOS APIs, URLs, UIs, ../support.html, PR CLI, CLIs, "
            "HTTP 404, H.264, AAC, 1920x1080 ONNX TTS."
        )
        self.assertIn("Local AI Models", spoken)
        self.assertIn("macOS", spoken)
        self.assertIn("APIs", spoken)
        self.assertIn("URLs", spoken)
        self.assertIn("UIs", spoken)
        self.assertIn("../support.html", spoken)
        self.assertIn("pull request", spoken)
        self.assertIn("C L I", spoken)
        self.assertIn("C L eyes", spoken)
        self.assertIn("HTTP four oh four", spoken)
        self.assertIn("H two sixty four", spoken)
        self.assertIn("A.A.C.", spoken)
        self.assertIn("ten eighty P", spoken)
        self.assertIn("onyx", spoken)
        self.assertIn("text to speech", spoken)
        # OpenAI skips Kokoro-specific phonetic hacks
        openai_spoken = tts.prepare_speech_text("Verify ONNX AAC -> HTTP 404", provider="openai")
        self.assertEqual(openai_spoken, "Verify ONNX AAC to HTTP 404")

        # 2. Voice blend parsing rejects empty names, non-finite weights, and non-positive weights
        blend = tts.parse_voice_blend("af_heart:0.65+af_bella:0.35")
        self.assertEqual(len(blend), 2)
        self.assertEqual(blend[0][0], "af_heart")
        self.assertAlmostEqual(sum(w for _, w in blend), 1.0)
        for bad_spec in ("", "af_heart:0", "af_heart:-1", "af_heart:nan", "af_heart:inf", ":0.5", "af_heart:abc"):
            with self.subTest(bad_spec=bad_spec), self.assertRaises(ValueError):
                tts.parse_voice_blend(bad_spec)

        # 3. _resolve_kokoro_voice_input preserves float32 dtype & errors clearly on unknown voice
        class _FakeFloatArray:
            def __init__(self, vals: list[float], dtype: str = "float32"):
                self.vals = vals
                self.dtype = dtype

            def __mul__(self, scalar: float):
                return _FakeFloatArray([v * scalar for v in self.vals], dtype="float64")

            def __add__(self, other: "_FakeFloatArray"):
                return _FakeFloatArray([a + b for a, b in zip(self.vals, other.vals, strict=True)], dtype="float64")

            def astype(self, dtype: str, copy: bool = False):
                return _FakeFloatArray(list(self.vals), dtype=dtype)

        class _StubKokoro:
            def __init__(self):
                self.styles = {
                    "af_heart": _FakeFloatArray([2.0, 2.0, 2.0, 2.0]),
                    "af_bella": _FakeFloatArray([4.0, 4.0, 4.0, 4.0]),
                }

            def get_voice_style(self, name: str):
                return self.styles[name]

        with mock.patch.object(tts, "_kokoro_available", return_value=(True, "cached")):
            eng_blend = tts.TTSEngine(provider="kokoro", voice="af_heart:0.5+af_bella:0.5")
            vec = eng_blend._resolve_kokoro_voice_input(_StubKokoro())
            self.assertEqual(vec.dtype, "float32")
            self.assertAlmostEqual(float(vec.vals[0]), 3.0)

            eng_unknown = tts.TTSEngine(provider="kokoro", voice="af_heart:0.5+missing_voice:0.5")
            with self.assertRaises(ValueError):
                eng_unknown._resolve_kokoro_voice_input(_StubKokoro())

            with self.assertRaises(ValueError):
                tts.TTSEngine(provider="kokoro", precision="fp16")

        # 4. _synthesize_kokoro filters 0.6+ kwargs for older kokoro-onnx versions & synthesize keeps verbatim text
        captured_calls: list[tuple[str, dict]] = []

        class _LegacyKokoro:
            def create(self, text, voice, speed=1.0, lang="en-us"):
                captured_calls.append((text, {"voice": voice, "speed": speed, "lang": lang}))
                return [0] * 2400, 24000

        class _FakeSoundfile:
            @staticmethod
            def write(path_str, samples, sample_rate, subtype="PCM_16"):
                with wave.open(path_str, "wb") as wf:
                    wf.setnchannels(1)
                    wf.setsampwidth(2)
                    wf.setframerate(sample_rate)
                    wf.writeframes(struct.pack("<" + "h" * len(samples), *samples))

        with tempfile.TemporaryDirectory() as tmp:
            out_wav = Path(tmp) / "seg.wav"
            with (
                mock.patch.object(tts, "_kokoro_available", return_value=(True, "cached")),
                mock.patch.dict(sys.modules, {"soundfile": _FakeSoundfile()}),
            ):
                eng_legacy = tts.TTSEngine(provider="kokoro", voice="af_heart")
                eng_legacy._kokoro_instance = _LegacyKokoro()
                seg = eng_legacy.synthesize("Check HTTP 404 on ONNX.", out_wav, index=0)
            self.assertEqual(seg.text, "Check HTTP 404 on ONNX.")
            self.assertEqual(captured_calls[0][0], "Check HTTP four oh four on onyx.")
            self.assertEqual(seg.precision, "fp32")
            self.assertTrue(seg.human_grade)
            self.assertTrue(out_wav.exists())

            # 5. _master_voice_wav handles both normal (0.3s) and very short (0.02s) clips cleanly via real ffmpeg
            for dur_samples in (7200, 480):
                raw = Path(tmp) / f"raw_{dur_samples}.wav"
                mastered = Path(tmp) / f"mastered_{dur_samples}.wav"
                with wave.open(str(raw), "wb") as wf:
                    wf.setnchannels(1)
                    wf.setsampwidth(2)
                    wf.setframerate(24000)
                    wf.writeframes(struct.pack("<" + "h" * dur_samples, *([8000] * dur_samples)))
                tts.TTSEngine._master_voice_wav(raw, mastered)
                self.assertGreater(tts.wav_duration_seconds(mastered), 0.0)

            # 6. allow_download=False never calls urlopen even on corrupt cache
            corrupt = Path(tmp) / "corrupt.onnx"
            corrupt.write_bytes(b"corrupted")
            with mock.patch.object(tts.urllib.request, "urlopen") as mock_open:
                with self.assertRaises(RuntimeError):
                    tts._download_if_missing(
                        "https://example.invalid/model.onnx",
                        corrupt,
                        expected_sha256="0" * 64,
                        allow_download=False,
                    )
                mock_open.assert_not_called()

            # 7. OpenAI tts-1 omits `instructions` while gpt-4o-mini-tts includes it
            for model_name, expect_instr in (("gpt-4o-mini-tts", True), ("tts-1", False)):
                with mock.patch.dict(os.environ, {"OPENAI_API_KEY": "dummy", "OPENAI_TTS_MODEL": model_name}):
                    eng_oa = tts.TTSEngine(provider="openai")
                    sent_body: dict = {}

                    class _FakeResp(io.BytesIO):
                        def __enter__(self):
                            return self

                        def __exit__(self, *args):
                            return False

                    def _fake_urlopen(req, timeout=60, _sent=sent_body):
                        _sent.update(json.loads(req.data.decode("utf-8")))
                        return _FakeResp(b"RIFF")

                    with mock.patch.object(tts.urllib.request, "urlopen", side_effect=_fake_urlopen):
                        eng_oa._synthesize_openai("Hello world", Path(tmp) / f"{model_name}.wav")
                    self.assertEqual("instructions" in sent_body, expect_instr)

        # 8. Auto provider prefers cached int8 when allow_download=False & fp32 uncached; refuses robotic espeak-ng
        def _fake_avail(precision="fp32", allow_download=True):
            return (precision == "int8", "cached int8" if precision == "int8" else "missing")

        with mock.patch.object(tts, "_kokoro_available", side_effect=_fake_avail):
            eng_offline = tts.TTSEngine(provider="auto", precision="fp32", allow_download=False)
            self.assertEqual(eng_offline.provider, "kokoro")
            self.assertEqual(eng_offline.precision, "int8")

        with (
            mock.patch.object(tts, "_kokoro_available", return_value=(False, "missing")),
            mock.patch.object(tts.platform, "system", return_value="Linux"),
            mock.patch.object(tts.shutil, "which", side_effect=lambda x: "/usr/bin/espeak-ng" if x == "espeak-ng" else None),
        ):
            with self.assertRaises(RuntimeError) as ctx:
                tts.TTSEngine(provider="auto")
            self.assertIn("robotic espeak-ng", str(ctx.exception))

            # CLI fail-fast guard & _tts_metadata sanitization
            eng_rob = tts.TTSEngine(provider="espeak-ng")
            with self.assertRaises(ValueError):
                cli._validate_tts_fallback(eng_rob, "   ")
            cli._validate_tts_fallback(eng_rob, "Offline air-gapped runner without cached weights")
            meta_rob = cli._tts_metadata(eng_rob, "  Offline air-gapped runner  ")
            self.assertEqual(meta_rob["fallback_reason"], "Offline air-gapped runner")
            self.assertFalse(meta_rob["human_grade"])

        # 9. Validator blocks undocumented espeak / human_grade=False / non-string fallback_reason,
        #    and round-trips new tts metadata cleanly through PR markdown
        sha = "a" * 40
        manifest = _sample_manifest(commit_sha=sha)
        manifest["tts"] = {
            "provider": "kokoro",
            "voice": "af_heart:0.65+af_bella:0.35",
            "precision": "fp32",
            "human_grade": True,
        }
        md = render_pr_markdown(manifest)
        self.assertTrue(validate_pr_body(md, expected_sha=sha).passed)

        for bad_tts in (
            {"provider": "espeak-ng", "voice": "en-us"},
            {"provider": "espeak", "voice": "en-us"},
            {"provider": "custom", "voice": "x", "human_grade": False},
            {"provider": "espeak-ng", "voice": "en-us", "fallback_reason": ["not", "a", "string"]},
        ):
            with self.subTest(bad_tts=bad_tts):
                m_bad = _sample_manifest(commit_sha=sha)
                m_bad["tts"] = bad_tts
                res_bad = validate_manifest(m_bad, expected_sha=sha)
                self.assertFalse(res_bad.passed)

        manifest["tts"] = {
            "provider": "espeak-ng",
            "voice": "en-us",
            "human_grade": False,
            "fallback_reason": "Offline air-gapped runner without cached Kokoro weights.",
        }
        ok_warn = validate_manifest(manifest, expected_sha=sha)
        self.assertTrue(ok_warn.passed, ok_warn.errors)
        self.assertTrue(any("Robotic fallback TTS" in w for w in ok_warn.warnings))


class AudioBeatCompositionTests(unittest.TestCase):
    """Tests for narrator_only, app_audio_solo, and ducked_mix audio-beat composition."""

    def test_caption_cue_validation_and_gain_expression(self) -> None:
        from composer import build_app_audio_gain_expression

        # Valid narrator_only, app_audio_solo (wav_path=None), and ducked_mix cues
        cues = [
            CaptionCue(index=0, start_seconds=0.0, end_seconds=1.5, text="Intro", wav_path=Path("a.wav"), audio_mode="narrator_only"),
            CaptionCue(index=1, start_seconds=2.0, end_seconds=4.0, text="[Kokoro voice preview]", wav_path=None, audio_mode="app_audio_solo"),
            CaptionCue(index=2, start_seconds=4.5, end_seconds=6.5, text="Explain", wav_path=Path("b.wav"), audio_mode="ducked_mix", app_audio_duck_db=-24.0),
        ]
        expr = build_app_audio_gain_expression(cues)
        self.assertIn("gte(t,2.000)*lt(t,4.000)*1.000000", expr)
        self.assertIn("gte(t,4.500)*lt(t,6.500)*0.063096", expr)
        self.assertNotIn("if(", expr)

        # narrator_only-only cues produce constant 0 gain
        self.assertEqual(build_app_audio_gain_expression([cues[0]]), "0")

        # Multi-beat (30-beat) flat expression has O(1) nesting depth (zero nested if calls)
        many_cues = [
            CaptionCue(index=i, start_seconds=i * 3.0, end_seconds=i * 3.0 + 2.0, text=f"beat {i}", wav_path=None, audio_mode="app_audio_solo")
            for i in range(30)
        ]
        many_expr = build_app_audio_gain_expression(many_cues)
        self.assertEqual(many_expr.count("+"), 29)
        self.assertNotIn("if(", many_expr)

        # Invalid audio_mode, out-of-range duck_db, NaN/negative timestamps, wav_path mismatch fail fast
        with self.assertRaises(ValueError):
            CaptionCue(index=0, start_seconds=0.0, end_seconds=1.0, text="x", wav_path=Path("a.wav"), audio_mode="invalid")
        with self.assertRaises(ValueError):
            CaptionCue(index=0, start_seconds=0.0, end_seconds=1.0, text="x", wav_path=Path("a.wav"), audio_mode="ducked_mix", app_audio_duck_db=3.0)
        with self.assertRaises(ValueError):
            CaptionCue(index=0, start_seconds=0.0, end_seconds=1.0, text="x", wav_path=None, audio_mode="narrator_only")
        with self.assertRaises(ValueError):
            CaptionCue(index=0, start_seconds=0.0, end_seconds=1.0, text="x", wav_path=Path("a.wav"), audio_mode="app_audio_solo")
        with self.assertRaises(ValueError):
            CaptionCue(index=0, start_seconds=-0.5, end_seconds=1.0, text="x", wav_path=None, audio_mode="app_audio_solo")
        with self.assertRaises(ValueError):
            CaptionCue(index=0, start_seconds=float("nan"), end_seconds=1.0, text="x", wav_path=None, audio_mode="app_audio_solo")

    @unittest.skipUnless(
        __import__("shutil").which("ffmpeg") and __import__("shutil").which("ffprobe"),
        "ffmpeg/ffprobe required for audio-beat rendering tests",
    )
    def test_render_final_mp4_and_cmd_narrate_audio_beats_end_to_end(self) -> None:
        import re
        from composer import render_final_mp4

        def _measure_mean_volume_db(media_path: Path, start_s: float, dur_s: float) -> float:
            proc = subprocess.run(
                [
                    "ffmpeg",
                    "-v",
                    "info",
                    "-ss",
                    f"{start_s:.3f}",
                    "-t",
                    f"{dur_s:.3f}",
                    "-i",
                    str(media_path),
                    "-af",
                    "volumedetect",
                    "-f",
                    "null",
                    "-",
                ],
                capture_output=True,
                text=True,
                check=True,
            )
            match = re.search(r"mean_volume:\s*(-?\d+(?:\.\d+)?)\s*dB", proc.stderr)
            self.assertIsNotNone(match, proc.stderr)
            assert match is not None
            return float(match.group(1))

        with tempfile.TemporaryDirectory(prefix="dante-audio-beats-") as tmp:
            tmp_dir = Path(tmp)
            # Generate 7s synthetic test video with NO audio stream, plus a 7s 880Hz app audio WAV sidecar,
            # plus a 7s video WITH embedded 880Hz audio stream.
            silent_video = tmp_dir / "silent.mp4"
            av_video = tmp_dir / "with_audio.mp4"
            app_wav = tmp_dir / "app_audio.wav"
            quiet_narr = tmp_dir / "quiet_narr.wav"

            subprocess.run(
                [
                    "ffmpeg", "-y",
                    "-f", "lavfi", "-i", "color=c=#111827:s=640x360:r=30:d=7.0",
                    "-c:v", "libx264", "-pix_fmt", "yuv420p", str(silent_video),
                ],
                check=True, capture_output=True, text=True,
            )
            subprocess.run(
                [
                    "ffmpeg", "-y",
                    "-f", "lavfi", "-i", "sine=frequency=880:sample_rate=48000:duration=7.0",
                    "-ar", "48000", "-ac", "2", "-c:a", "pcm_s16le", str(app_wav),
                ],
                check=True, capture_output=True, text=True,
            )
            subprocess.run(
                [
                    "ffmpeg", "-y",
                    "-i", str(silent_video), "-i", str(app_wav),
                    "-c:v", "copy", "-c:a", "aac", "-shortest", str(av_video),
                ],
                check=True, capture_output=True, text=True,
            )
            # Silent narrator WAV so acoustic checks isolate the gated app audio cleanly!
            subprocess.run(
                [
                    "ffmpeg", "-y",
                    "-f", "lavfi", "-i", "anullsrc=r=48000:cl=stereo",
                    "-t", "1.5", "-ar", "48000", "-ac", "2", "-c:a", "pcm_s16le", str(quiet_narr),
                ],
                check=True, capture_output=True, text=True,
            )

            cues = [
                CaptionCue(index=0, start_seconds=0.0, end_seconds=1.5, text="Narrator intro", wav_path=quiet_narr, audio_mode="narrator_only"),
                CaptionCue(index=1, start_seconds=2.0, end_seconds=4.0, text="[Live Kokoro synthesis]", wav_path=None, audio_mode="app_audio_solo"),
                CaptionCue(index=2, start_seconds=4.5, end_seconds=6.0, text="Narrator ducked", wav_path=quiet_narr, audio_mode="ducked_mix", app_audio_duck_db=-24.0),
            ]

            # 1. Silent video + --app-audio-wav sidecar mixes and gates app audio accurately
            out_sidecar = tmp_dir / "out_sidecar.mp4"
            probe = render_final_mp4(
                raw_video_path=silent_video,
                cues=cues,
                output_mp4=out_sidecar,
                work_dir=tmp_dir / "work_sidecar",
                width=1280,
                height=720,
                fps=30,
                burn_captions=False,
                app_audio_path=app_wav,
            )
            self.assertEqual(probe.codec, "h264")
            self.assertEqual(probe.audio_codec, "aac")

            vol_narr_only = _measure_mean_volume_db(out_sidecar, 0.2, 1.0)
            vol_solo = _measure_mean_volume_db(out_sidecar, 2.3, 1.2)
            vol_ducked = _measure_mean_volume_db(out_sidecar, 4.7, 1.0)
            # During narrator_only (with silent narrator), app audio must be muted (< -70 dB)
            self.assertLess(vol_narr_only, -70.0)
            # During app_audio_solo, app audio passes at normalized loudness (> -25 dB)
            self.assertGreater(vol_solo, -25.0)
            # During ducked_mix (-24 dB), app audio is ~24 dB quieter than solo
            duck_delta = vol_solo - vol_ducked
            self.assertGreater(duck_delta, 18.0)
            self.assertLess(duck_delta, 30.0)

            # 2. Embedded audio stream in input video works without --app-audio-wav
            out_embedded = tmp_dir / "out_embedded.mp4"
            probe_emb = render_final_mp4(
                raw_video_path=av_video,
                cues=cues,
                output_mp4=out_embedded,
                work_dir=tmp_dir / "work_emb",
                width=1280,
                height=720,
                fps=30,
                burn_captions=False,
            )
            self.assertEqual(probe_emb.audio_codec, "aac")
            self.assertGreater(_measure_mean_volume_db(out_embedded, 2.3, 1.2), -25.0)

            # 3. Silent video WITHOUT --app-audio-wav raises ValueError for app_audio_solo beats
            with self.assertRaises(ValueError) as ctx:
                render_final_mp4(
                    raw_video_path=silent_video,
                    cues=cues,
                    output_mp4=tmp_dir / "should_fail.mp4",
                    work_dir=tmp_dir / "work_fail",
                    width=1280,
                    height=720,
                    fps=30,
                    burn_captions=False,
                )
            self.assertIn("--app-audio-wav", str(ctx.exception))

            # 4. cmd_narrate CLI parses per-beat audio_mode + --app-audio-wav and emits valid manifest
            scenario_path = tmp_dir / "scenario.json"
            scenario_path.write_text(
                json.dumps(
                    {
                        "application_route": "macos://rehearsal-studio",
                        "test_commands": [
                            {"command": "python3 -c 'print(1)'", "status": "passed"}
                        ],
                        "beats": [
                            {
                                "audio_mode": "narrator_only",
                                "start_seconds": 0.0,
                                "narration": "Opening verification beat.",
                                "acceptance_criterion": "Narrator explains test setup",
                                "expected_result": "Narrator audible",
                                "verified": True,
                            },
                            {
                                "audio_mode": "app_audio_solo",
                                "start_seconds": 2.0,
                                "duration_seconds": 2.0,
                                "caption": "[Live app audio: Kokoro voice preview]",
                                "acceptance_criterion": "Live Kokoro audio audible unmasked",
                                "expected_result": "Solo app audio captured cleanly",
                                "verified": True,
                            },
                            {
                                "audio_mode": "ducked_mix",
                                "start_seconds": 4.5,
                                "app_audio_duck_db": -24.0,
                                "narration": "Ducked closing summary.",
                                "acceptance_criterion": "Narrator ducks app audio by -24 dB",
                                "expected_result": "Ducked mix rendered",
                                "verified": True,
                            },
                        ],
                    }
                ),
                encoding="utf-8",
            )
            review_path = tmp_dir / "review.json"
            sha = "c" * 40
            review_path.write_text(
                json.dumps(
                    {
                        "repository": "PlaybookMediaLLC/textream",
                        "base_branch": "master",
                        "reviewed_commit_sha": sha,
                        "reviewer_identities": ["senior-code-critic", "review-changes", "ponytail-review"],
                        "findings_by_severity": {"P0": 0, "P1": 0, "P2": 0, "P3": 0},
                        "unresolved_blocking_findings": [],
                        "final_recommendation": "approved",
                    }
                ),
                encoding="utf-8",
            )

            class _StubTTS:
                provider = "kokoro"
                voice = "af_heart:0.65+af_bella:0.35"
                precision = "fp32"
                speed = 0.98
                human_grade = True

                def __init__(self, **_kwargs):
                    pass

                def synthesize(self, text: str, output_wav: Path, index: int = 0):
                    import shutil as _shutil
                    _shutil.copyfile(quiet_narr, output_wav)
                    return tts.SynthesizedSegment(
                        index=index,
                        text=text,
                        wav_path=output_wav,
                        duration_seconds=1.5,
                        provider=self.provider,
                        voice=self.voice,
                    )

            out_dir = tmp_dir / "cli_out"
            with mock.patch.object(cli, "TTSEngine", _StubTTS):
                rc = cli.main(
                    [
                        "narrate",
                        "--input-video", str(silent_video),
                        "--app-audio-wav", str(app_wav),
                        "--scenario", str(scenario_path),
                        "--output-dir", str(out_dir),
                        "--review-report", str(review_path),
                        "--commit-sha", sha,
                        "--video-url", "https://github.com/PlaybookMediaLLC/dante-creator-studio/actions/runs/12345",
                        "--width", "1920",
                        "--height", "1080",
                        "--no-burn-captions",
                    ]
                )
            self.assertEqual(rc, 0)
            manifest = json.loads((out_dir / "manifest.json").read_text(encoding="utf-8"))
            self.assertEqual(manifest["video"]["audio_modes"], ["app_audio_solo", "ducked_mix", "narrator_only"])
            self.assertIn("app_audio_sidecar", manifest["artifacts"])
            pr_md = (out_dir / "pr-evidence.md").read_text(encoding="utf-8")
            self.assertNotIn(str(tmp_dir), pr_md)
            val = validate_pr_body(pr_md, expected_sha=sha)
            self.assertTrue(val.passed, val.errors)

            # 5. Non-zero audio start PTS (+1.5s) is preserved (not reset to t=0) and pure app_audio_solo works
            offset_video = tmp_dir / "offset_audio.mp4"
            subprocess.run(
                [
                    "ffmpeg", "-y",
                    "-i", str(silent_video),
                    "-itsoffset", "1.5",
                    "-i", str(app_wav),
                    "-c:v", "copy", "-c:a", "aac", "-t", "5.0", str(offset_video),
                ],
                check=True, capture_output=True, text=True,
            )
            solo_only_cues = [
                CaptionCue(index=0, start_seconds=0.0, end_seconds=4.0, text="[Pure solo app audio]", wav_path=None, audio_mode="app_audio_solo"),
            ]
            out_offset = tmp_dir / "out_offset.mp4"
            render_final_mp4(
                raw_video_path=offset_video,
                cues=solo_only_cues,
                output_mp4=out_offset,
                work_dir=tmp_dir / "work_offset",
                width=1280,
                height=720,
                fps=30,
                burn_captions=False,
            )
            # Before audio PTS starts (0.2..1.0s) must remain silent; after 1.5s (2.0..3.2s) must be audible
            self.assertLess(_measure_mean_volume_db(out_offset, 0.2, 0.8), -70.0)
            self.assertGreater(_measure_mean_volume_db(out_offset, 2.0, 1.2), -25.0)

            # 6. CLI rejects narration on app_audio_solo, unused --app-audio-wav, and invalid end_seconds
            bad_cases = [
                (
                    "narration_on_solo",
                    [{"audio_mode": "app_audio_solo", "start_seconds": 0.0, "duration_seconds": 1.0, "narration": "oops", "verified": True}],
                    ["--app-audio-wav", str(app_wav)],
                    "must not provide 'narration'",
                ),
                (
                    "unused_app_audio_wav",
                    [{"audio_mode": "narrator_only", "start_seconds": 0.0, "narration": "Only narrator", "verified": True}],
                    ["--app-audio-wav", str(app_wav)],
                    "--app-audio-wav was provided",
                ),
                (
                    "invalid_end_seconds",
                    [{"audio_mode": "app_audio_solo", "start_seconds": 2.0, "end_seconds": 1.5, "verified": True}],
                    ["--app-audio-wav", str(app_wav)],
                    "end_seconds",
                ),
            ]
            for label, beats_cfg, extra_flags, expected_msg in bad_cases:
                with self.subTest(case=label):
                    bad_sc = tmp_dir / f"{label}.json"
                    bad_sc.write_text(
                        json.dumps({"application_route": "macos://test", "test_commands": [], "beats": beats_cfg}),
                        encoding="utf-8",
                    )
                    with mock.patch.object(cli, "TTSEngine", _StubTTS):
                        with self.assertRaises(ValueError) as bad_ctx:
                            cli.main(
                                [
                                    "narrate",
                                    "--input-video", str(silent_video),
                                    *extra_flags,
                                    "--scenario", str(bad_sc),
                                    "--output-dir", str(tmp_dir / f"out_{label}"),
                                    "--review-report", str(review_path),
                                    "--commit-sha", sha,
                                    "--no-burn-captions",
                                ]
                            )
                    self.assertIn(expected_msg, str(bad_ctx.exception))


if __name__ == "__main__":
    unittest.main()

