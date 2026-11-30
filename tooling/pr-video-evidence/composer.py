"""FFmpeg video/audio composer, SRT/WebVTT caption generator, and ffprobe verifier.

Renders final engineering verification MP4 recordings:
- H.264 video (libx264, yuv420p, +faststart)
- AAC stereo audio (48kHz, 160kbps)
- Default 1920x1080 @ 30 fps
- Legible burned-in captions synchronized to spoken narration
- No music, no decorative transitions, no promotional overlays
"""

from __future__ import annotations

from dataclasses import dataclass
import hashlib
import json
import math
from pathlib import Path
import re
import shutil
import subprocess
import textwrap
from typing import Any


DEFAULT_WIDTH = 1920
DEFAULT_HEIGHT = 1080
DEFAULT_FPS = 30
VALID_AUDIO_MODES: tuple[str, ...] = ("narrator_only", "app_audio_solo", "ducked_mix")
DEFAULT_APP_AUDIO_DUCK_DB = -24.0
DEFAULT_APP_AUDIO_RAMP_SECONDS = 0.020


@dataclass(frozen=True)
class CaptionCue:
    """Timed narration or live app-audio segment for track assembly and SRT/VTT captions."""

    index: int
    start_seconds: float
    end_seconds: float
    text: str
    wav_path: Path | None = None
    audio_mode: str = "narrator_only"
    app_audio_duck_db: float = DEFAULT_APP_AUDIO_DUCK_DB

    def __post_init__(self) -> None:
        if self.audio_mode not in VALID_AUDIO_MODES:
            raise ValueError(
                f"Invalid audio_mode '{self.audio_mode}'; expected one of {', '.join(VALID_AUDIO_MODES)}"
            )
        if not math.isfinite(self.start_seconds) or self.start_seconds < 0.0:
            raise ValueError(
                f"CaptionCue start_seconds ({self.start_seconds}) must be finite and >= 0"
            )
        if not math.isfinite(self.end_seconds) or self.end_seconds < self.start_seconds:
            raise ValueError(
                f"CaptionCue end_seconds ({self.end_seconds}) must be finite and >= start_seconds ({self.start_seconds})"
            )
        duck_db = float(self.app_audio_duck_db)
        if not math.isfinite(duck_db) or not (-60.0 <= duck_db <= 0.0):
            raise ValueError(
                f"app_audio_duck_db ({self.app_audio_duck_db}) must be finite and between -60.0 and 0.0 dB"
            )
        if self.audio_mode == "app_audio_solo" and self.wav_path is not None:
            raise ValueError("audio_mode 'app_audio_solo' must not provide wav_path")
        if self.audio_mode != "app_audio_solo" and self.wav_path is None:
            raise ValueError(f"audio_mode '{self.audio_mode}' requires wav_path")


@dataclass(frozen=True)
class VideoProbe:
    """Verified ffprobe stream parameters of the final rendered MP4."""

    codec: str
    audio_codec: str
    width: int
    height: int
    fps: float
    duration_seconds: float
    audio_duration_seconds: float
    size_bytes: int
    sha256: str


def _parse_duration(value: Any, fallback: float = 0.0) -> float:
    """Safely parse ffprobe duration strings, gracefully handling 'N/A' or empty values."""
    if value is None:
        return fallback
    text = str(value).strip()
    if not text or text.upper() == "N/A":
        return fallback
    try:
        parsed = float(text)
        return parsed if parsed >= 0.0 else fallback
    except ValueError:
        return fallback


def _probe_raw_duration(raw_video_path: Path) -> float:
    """Return duration of raw capture video in seconds (handles WebM 'N/A' headers)."""
    if not shutil.which("ffprobe"):
        raise RuntimeError("ffprobe is required to inspect captured video duration")

    # Try container format duration first
    res = subprocess.run(
        [
            "ffprobe",
            "-v",
            "error",
            "-show_entries",
            "format=duration",
            "-of",
            "default=noprint_wrappers=1:nokey=1",
            str(raw_video_path),
        ],
        check=True,
        capture_output=True,
        text=True,
    )
    dur = _parse_duration(res.stdout, fallback=0.0)
    if dur > 0.0:
        return dur

    # Fallback: probe stream duration or tags (common for Chromium WebM captures)
    res_stream = subprocess.run(
        [
            "ffprobe",
            "-v",
            "error",
            "-select_streams",
            "v:0",
            "-show_entries",
            "stream=duration:stream_tags=DURATION",
            "-of",
            "json",
            str(raw_video_path),
        ],
        check=True,
        capture_output=True,
        text=True,
    )
    data = json.loads(res_stream.stdout or "{}")
    streams = data.get("streams") or []
    if streams:
        stream_dur = _parse_duration(streams[0].get("duration"), fallback=0.0)
        if stream_dur > 0.0:
            return stream_dur
        tag_dur = str((streams[0].get("tags") or {}).get("DURATION") or "").strip()
        if ":" in tag_dur:
            parts = tag_dur.split(":")
            if len(parts) == 3:
                try:
                    return int(parts[0]) * 3600.0 + int(parts[1]) * 60.0 + float(parts[2])
                except ValueError:
                    pass
    return 0.0


def _format_srt_time(seconds: float) -> str:
    ms_total = max(0, int(round(seconds * 1000)))
    hours, rem = divmod(ms_total, 3_600_000)
    minutes, rem = divmod(rem, 60_000)
    secs, ms = divmod(rem, 1000)
    return f"{hours:02d}:{minutes:02d}:{secs:02d},{ms:03d}"


def _format_vtt_time(seconds: float) -> str:
    return _format_srt_time(seconds).replace(",", ".")


def _wrap_caption(text: str, max_chars: int = 68) -> list[str]:
    """Split a long spoken sentence into readable 1-2 line caption chunks."""
    words = text.split()
    if not words:
        return []
    lines = textwrap.wrap(" ".join(words), width=max_chars)
    chunks: list[str] = []
    for i in range(0, len(lines), 2):
        chunks.append("\n".join(lines[i : i + 2]))
    return chunks


def expand_caption_chunks(cues: list[CaptionCue]) -> list[tuple[float, float, str]]:
    """Split long cues proportionally into 2-line max display chunks for legibility."""
    expanded: list[tuple[float, float, str]] = []
    for cue in cues:
        chunks = _wrap_caption(cue.text)
        if not chunks:
            continue
        if len(chunks) == 1:
            expanded.append((cue.start_seconds, cue.end_seconds, chunks[0]))
            continue
        total_chars = sum(len(c) for c in chunks)
        span = max(0.2, cue.end_seconds - cue.start_seconds)
        cursor = cue.start_seconds
        for idx, chunk in enumerate(chunks):
            weight = len(chunk) / float(total_chars)
            next_cursor = cue.end_seconds if idx == len(chunks) - 1 else cursor + span * weight
            expanded.append((cursor, next_cursor, chunk))
            cursor = next_cursor
    return expanded


def write_captions_and_transcript(
    cues: list[CaptionCue],
    srt_path: Path,
    vtt_path: Path,
    transcript_path: Path,
) -> None:
    """Write SRT, WebVTT, and plain-text timestamped transcript files."""
    expanded = expand_caption_chunks(cues)

    srt_lines: list[str] = []
    vtt_lines: list[str] = ["WEBVTT", ""]
    for idx, (start_s, end_s, chunk) in enumerate(expanded, start=1):
        srt_lines.extend(
            [
                str(idx),
                f"{_format_srt_time(start_s)} --> {_format_srt_time(end_s)}",
                chunk,
                "",
            ]
        )
        vtt_lines.extend(
            [
                f"{_format_vtt_time(start_s)} --> {_format_vtt_time(end_s)}",
                chunk,
                "",
            ]
        )

    transcript_lines = [
        f"[{_format_vtt_time(cue.start_seconds)} - {_format_vtt_time(cue.end_seconds)}] {cue.text}"
        for cue in cues
    ]

    srt_path.write_text("\n".join(srt_lines), encoding="utf-8")
    vtt_path.write_text("\n".join(vtt_lines), encoding="utf-8")
    transcript_path.write_text("\n".join(transcript_lines) + "\n", encoding="utf-8")


def _write_ass_subtitles(cues: list[CaptionCue], ass_path: Path, width: int, height: int) -> None:
    """Generate clean, high-contrast ASS subtitles for crisp ffmpeg burn-in."""
    expanded = expand_caption_chunks(cues)

    def fmt_ass(seconds: float) -> str:
        cs_total = max(0, int(round(seconds * 100)))
        hours, rem = divmod(cs_total, 360_000)
        minutes, rem = divmod(rem, 6_000)
        secs, cs = divmod(rem, 100)
        return f"{hours}:{minutes:02d}:{secs:02d}.{cs:02d}"

    header = textwrap.dedent(
        f"""\
        [Script Info]
        ScriptType: v4.00+
        PlayResX: {width}
        PlayResY: {height}
        ScaledBorderAndShadow: yes

        [V4+ Styles]
        Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
        Style: Default,Sans,34,&H00F8FAFC,&H00F8FAFC,&H99090D16,&H99090D16,0,0,0,0,100,100,0,0,3,14,0,2,96,96,34,1

        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        """
    )
    lines = [header.rstrip()]
    for start_s, end_s, chunk in expanded:
        escaped = (
            chunk.replace("\\", "\\\\")
            .replace("{", "\\{")
            .replace("}", "\\}")
            .replace("\n", "\\N")
        )
        lines.append(f"Dialogue: 0,{fmt_ass(start_s)},{fmt_ass(end_s)},Default,,0,0,0,,{escaped}")
    ass_path.write_text("\n".join(lines) + "\n", encoding="utf-8")


def _probe_has_audio_stream(media_path: Path) -> bool:
    """Return True if ``media_path`` contains at least one audio stream."""
    if not shutil.which("ffprobe"):
        raise RuntimeError("ffprobe is required to inspect audio streams")
    try:
        res = subprocess.run(
            [
                "ffprobe",
                "-v",
                "error",
                "-select_streams",
                "a:0",
                "-show_entries",
                "stream=codec_type",
                "-of",
                "default=noprint_wrappers=1:nokey=1",
                str(media_path),
            ],
            check=True,
            capture_output=True,
            text=True,
        )
    except subprocess.CalledProcessError as exc:
        detail = (exc.stderr or exc.stdout or "").strip()
        raise RuntimeError(f"ffprobe failed inspecting audio stream of {media_path}: {detail}") from exc
    return bool(res.stdout.strip())


def build_app_audio_gain_expression(
    cues: list[CaptionCue],
    *,
    scale: float = 1.0,
    ramp_seconds: float = DEFAULT_APP_AUDIO_RAMP_SECONDS,
    unity_mask: bool = False,
) -> str:
    """Build a flat O(1)-depth FFmpeg per-frame volume expression gating live app audio per beat.

    - ``app_audio_solo`` beats pass app audio at unity gain (1.0 * scale).
    - ``ducked_mix`` beats duck app audio by ``cue.app_audio_duck_db`` (default -24 dB) * scale.
    - ``narrator_only`` beats (and gaps between beats) mute app audio (0.0).
    - Uses half-open ``[start, end)`` windows summed flatly (O(1) parse depth even for 40+ beats)
      with a short linear edge ramp to prevent audible clicks at beat boundaries.
    """
    if not math.isfinite(scale) or scale < 0.0:
        raise ValueError(f"App audio gain scale must be finite and >= 0 (got {scale})")

    terms: list[str] = []
    for cue in cues:
        if cue.audio_mode not in ("app_audio_solo", "ducked_mix"):
            continue
        span = cue.end_seconds - cue.start_seconds
        if span <= 0.0:
            continue

        if unity_mask or cue.audio_mode == "app_audio_solo":
            base_gain = 1.0
        else:
            base_gain = 10.0 ** (float(cue.app_audio_duck_db) / 20.0)
        gain = round(base_gain * scale, 6)
        if gain <= 0.0:
            continue

        s = f"{cue.start_seconds:.3f}"
        e = f"{cue.end_seconds:.3f}"
        eff_ramp = min(max(0.0, float(ramp_seconds)), span / 4.0)
        if eff_ramp >= 0.001:
            r = f"{eff_ramp:.4f}"
            terms.append(
                f"gte(t,{s})*lt(t,{e})*{gain:.6f}*min(1,(t-{s})/{r})*min(1,({e}-t)/{r})"
            )
        else:
            terms.append(f"gte(t,{s})*lt(t,{e})*{gain:.6f}")

    if not terms:
        return "0"
    return "+".join(terms)


def _measure_active_app_audio_gain_scale(
    app_audio_source: Path,
    cues: list[CaptionCue],
    total_duration: float,
    target_lufs: float = -16.0,
) -> float:
    """Measure integrated loudness on active (solo/ducked) windows only and return a static linear scale.

    Trimming and gating before measurement guarantees that muted narrator-only audio and
    unused tail footage cannot bias loudness or trigger single-pass dynamic gain pumping.
    """
    mask_expr = build_app_audio_gain_expression(cues, scale=1.0, ramp_seconds=0.0, unity_mask=True)
    if mask_expr == "0":
        return 1.0

    filter_complex = (
        f"[0:a]aresample=48000:async=1:first_pts=0,aformat=channel_layouts=stereo,"
        f"apad=whole_dur={total_duration:.3f},atrim=0:{total_duration:.3f},"
        f"asetnsamples=n=1024:p=0,"
        f"volume='{mask_expr}':eval=frame,"
        f"loudnorm=I={target_lufs:.1f}:TP=-1.5:LRA=11:print_format=json"
    )
    try:
        proc = subprocess.run(
            [
                "ffmpeg",
                "-v",
                "info",
                "-vn",
                "-i",
                str(app_audio_source),
                "-filter_complex",
                filter_complex,
                "-f",
                "null",
                "-",
            ],
            check=True,
            capture_output=True,
            text=True,
        )
    except subprocess.CalledProcessError as exc:
        detail = (exc.stderr or exc.stdout or "").strip()
        raise RuntimeError(f"ffmpeg failed measuring app audio loudness for {app_audio_source}: {detail}") from exc

    # Extract the final JSON block emitted by loudnorm=print_format=json
    json_matches = re.findall(r"\{[^{}]*\"input_i\"[^{}]*\}", proc.stderr, flags=re.DOTALL)
    if not json_matches:
        return 1.0
    try:
        stats = json.loads(json_matches[-1])
        input_i = float(stats.get("input_i", "-inf"))
    except (json.JSONDecodeError, TypeError, ValueError):
        return 1.0

    if not math.isfinite(input_i) or input_i <= -60.0:
        return 1.0

    gain_db = max(-18.0, min(18.0, target_lufs - input_i))
    return round(10.0 ** (gain_db / 20.0), 6)


def assemble_narration_track(cues: list[CaptionCue], output_wav: Path, total_duration: float) -> Path:
    """Place each synthesized narration WAV at its exact cue start timestamp."""
    if not shutil.which("ffmpeg"):
        raise RuntimeError("ffmpeg is required to assemble narration audio")
    if not cues:
        raise ValueError("At least one cue is required")

    spoken_cues = [cue for cue in cues if cue.wav_path is not None]
    if not spoken_cues:
        # Pure app_audio_solo recording: emit silent narrator bed matching total_duration.
        try:
            subprocess.run(
                [
                    "ffmpeg",
                    "-y",
                    "-f",
                    "lavfi",
                    "-i",
                    "anullsrc=r=48000:cl=stereo",
                    "-t",
                    f"{max(0.1, total_duration):.3f}",
                    "-ar",
                    "48000",
                    "-ac",
                    "2",
                    "-c:a",
                    "pcm_s16le",
                    str(output_wav),
                ],
                check=True,
                capture_output=True,
                text=True,
            )
        except subprocess.CalledProcessError as exc:
            detail = (exc.stderr or exc.stdout or "").strip()
            raise RuntimeError(f"ffmpeg failed generating silent narrator track: {detail}") from exc
        return output_wav

    cmd: list[str] = ["ffmpeg", "-y"]
    for cue in spoken_cues:
        cmd.extend(["-i", str(cue.wav_path)])

    filter_parts: list[str] = []
    mix_labels: list[str] = []
    for idx, cue in enumerate(spoken_cues):
        delay_ms = max(0, int(round(cue.start_seconds * 1000)))
        label = f"a{idx}"
        filter_parts.append(f"[{idx}:a]adelay={delay_ms}|{delay_ms},aresample=48000[{label}]")
        mix_labels.append(f"[{label}]")

    mix_expr = (
        f"{''.join(mix_labels)}amix=inputs={len(spoken_cues)}:duration=longest:normalize=0,"
        f"apad=whole_dur={total_duration:.3f},atrim=0:{total_duration:.3f}[aout]"
    )
    filter_parts.append(mix_expr)

    cmd.extend(
        [
            "-filter_complex",
            ";".join(filter_parts),
            "-map",
            "[aout]",
            "-ar",
            "48000",
            "-ac",
            "2",
            "-c:a",
            "pcm_s16le",
            str(output_wav),
        ]
    )
    try:
        subprocess.run(cmd, check=True, capture_output=True, text=True)
    except subprocess.CalledProcessError as exc:
        detail = (exc.stderr or exc.stdout or "").strip()
        raise RuntimeError(f"ffmpeg failed assembling narration track: {detail}") from exc
    return output_wav


def mix_narrator_and_app_audio(
    narration_wav: Path,
    app_audio_source: Path,
    cues: list[CaptionCue],
    output_wav: Path,
    total_duration: float,
) -> Path:
    """Mix assembled narrator audio with PTS-aligned, loudness-normalized, per-beat gated app audio."""
    if not shutil.which("ffmpeg"):
        raise RuntimeError("ffmpeg is required to mix narrator and app audio")

    norm_scale = _measure_active_app_audio_gain_scale(
        app_audio_source=app_audio_source,
        cues=cues,
        total_duration=total_duration,
    )
    gain_expr = build_app_audio_gain_expression(cues, scale=norm_scale)
    filter_complex = ";".join(
        [
            f"[0:a]aresample=48000,aformat=channel_layouts=stereo,apad=whole_dur={total_duration:.3f},atrim=0:{total_duration:.3f}[narr]",
            (
                f"[1:a]aresample=48000:async=1:first_pts=0,aformat=channel_layouts=stereo,"
                f"apad=whole_dur={total_duration:.3f},atrim=0:{total_duration:.3f},"
                f"asetnsamples=n=1024:p=0,"
                f"volume='{gain_expr}':eval=frame[app]"
            ),
            "[narr][app]amix=inputs=2:duration=first:normalize=0,alimiter=limit=0.95[aout]",
        ]
    )
    try:
        subprocess.run(
            [
                "ffmpeg",
                "-y",
                "-i",
                str(narration_wav),
                "-vn",
                "-i",
                str(app_audio_source),
                "-filter_complex",
                filter_complex,
                "-map",
                "[aout]",
                "-ar",
                "48000",
                "-ac",
                "2",
                "-c:a",
                "pcm_s16le",
                str(output_wav),
            ],
            check=True,
            capture_output=True,
            text=True,
        )
    except subprocess.CalledProcessError as exc:
        detail = (exc.stderr or exc.stdout or "").strip()
        raise RuntimeError(f"ffmpeg failed mixing narrator and app audio: {detail}") from exc
    return output_wav


def probe_video(video_path: Path) -> VideoProbe:
    """Inspect final MP4 via ffprobe and compute SHA-256."""
    if not shutil.which("ffprobe"):
        raise RuntimeError("ffprobe is required to verify rendered MP4 output")

    result = subprocess.run(
        [
            "ffprobe",
            "-v",
            "error",
            "-show_streams",
            "-show_format",
            "-of",
            "json",
            str(video_path),
        ],
        check=True,
        capture_output=True,
        text=True,
    )
    data = json.loads(result.stdout)
    streams = data.get("streams", [])
    v_stream = next((s for s in streams if s.get("codec_type") == "video"), None)
    a_stream = next((s for s in streams if s.get("codec_type") == "audio"), None)
    if v_stream is None:
        raise RuntimeError(f"Rendered video {video_path} is missing a video stream")
    if a_stream is None:
        raise RuntimeError(f"Rendered video {video_path} is missing an audio stream")

    rate_str = str(v_stream.get("avg_frame_rate") or v_stream.get("r_frame_rate") or "0/1")
    num_str, _, den_str = rate_str.partition("/")
    den_val = _parse_duration(den_str or "1", fallback=1.0)
    fps = _parse_duration(num_str, fallback=0.0) / den_val if den_val > 0.0 else 0.0

    fmt_dur = _parse_duration(
        data.get("format", {}).get("duration"),
        fallback=_parse_duration(v_stream.get("duration"), fallback=0.0),
    )
    aud_dur = _parse_duration(a_stream.get("duration"), fallback=fmt_dur)

    digest = hashlib.sha256()
    with video_path.open("rb") as handle:
        for block in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(block)

    return VideoProbe(
        codec=str(v_stream.get("codec_name", "")),
        audio_codec=str(a_stream.get("codec_name", "")),
        width=int(v_stream.get("width", 0)),
        height=int(v_stream.get("height", 0)),
        fps=round(fps, 2),
        duration_seconds=round(fmt_dur, 3),
        audio_duration_seconds=round(aud_dur, 3),
        size_bytes=video_path.stat().st_size,
        sha256=digest.hexdigest(),
    )


def render_final_mp4(
    raw_video_path: Path,
    cues: list[CaptionCue],
    output_mp4: Path,
    work_dir: Path,
    width: int = DEFAULT_WIDTH,
    height: int = DEFAULT_HEIGHT,
    fps: int = DEFAULT_FPS,
    burn_captions: bool = True,
    app_audio_path: Path | None = None,
) -> VideoProbe:
    """Compose raw capture video + synchronized narration/app audio + captions into final H.264/AAC MP4."""
    if not shutil.which("ffmpeg"):
        raise RuntimeError("ffmpeg is required to render final MP4")
    if not shutil.which("ffprobe"):
        raise RuntimeError("ffprobe is required to inspect video duration and streams")

    work_dir = work_dir.resolve()
    raw_video_abs = raw_video_path.resolve()
    output_mp4_abs = output_mp4.resolve()
    work_dir.mkdir(parents=True, exist_ok=True)
    output_mp4_abs.parent.mkdir(parents=True, exist_ok=True)

    raw_duration = _probe_raw_duration(raw_video_abs)
    last_cue_end = max((c.end_seconds for c in cues), default=0.0)
    target_duration = max(raw_duration, last_cue_end + 0.6)

    narration_wav = work_dir / "narration_track.wav"
    assemble_narration_track(cues, narration_wav, total_duration=target_duration)

    uses_app_audio = any(c.audio_mode in ("app_audio_solo", "ducked_mix") for c in cues)
    audio_track_wav = narration_wav
    if uses_app_audio:
        resolved_app_audio: Path | None = None
        if app_audio_path is not None:
            candidate = app_audio_path.resolve()
            if not candidate.exists():
                raise FileNotFoundError(f"App audio sidecar not found: {candidate}")
            if not _probe_has_audio_stream(candidate):
                raise ValueError(f"App audio sidecar contains no audio stream: {candidate}")
            resolved_app_audio = candidate
        elif _probe_has_audio_stream(raw_video_abs):
            resolved_app_audio = raw_video_abs
        else:
            raise ValueError(
                "Scenario contains 'app_audio_solo' or 'ducked_mix' beats, but neither "
                "the input video nor --app-audio-wav contains an audio stream."
            )

        mixed_wav = work_dir / "mixed_audio_track.wav"
        audio_track_wav = mix_narrator_and_app_audio(
            narration_wav=narration_wav,
            app_audio_source=resolved_app_audio,
            cues=cues,
            output_wav=mixed_wav,
            total_duration=target_duration,
        )

    ass_filename = "captions.ass"
    ass_path = work_dir / ass_filename
    _write_ass_subtitles(cues, ass_path, width=width, height=height)

    vf_filters = [
        f"scale={width}:{height}:force_original_aspect_ratio=decrease",
        f"pad={width}:{height}:(ow-iw)/2:(oh-ih)/2:color=#0B0E14",
        f"fps={fps}",
    ]
    if raw_duration > 0.0 and target_duration > raw_duration + 0.05:
        pad_tail = round(target_duration - raw_duration, 3)
        vf_filters.append(f"tpad=stop_mode=clone:stop_duration={pad_tail}")
    elif raw_duration == 0.0:
        # Unknown WebM container duration: clone final frame safely up to target_duration
        vf_filters.append("tpad=stop_mode=clone:stop_duration=3.0")

    if burn_captions:
        # Execute ffmpeg with cwd=work_dir and a clean relative filename to avoid filter-escaping bugs
        vf_filters.append(f"ass={ass_filename}")

    cmd = [
        "ffmpeg",
        "-y",
        "-i",
        str(raw_video_abs),
        "-i",
        str(audio_track_wav),
        "-map",
        "0:v:0",
        "-map",
        "1:a:0",
        "-vf",
        ",".join(vf_filters),
        "-c:v",
        "libx264",
        "-preset",
        "medium",
        "-crf",
        "20",
        "-pix_fmt",
        "yuv420p",
        "-r",
        str(fps),
        "-c:a",
        "aac",
        "-b:a",
        "160k",
        "-ar",
        "48000",
        "-ac",
        "2",
        "-movflags",
        "+faststart",
        "-t",
        f"{target_duration:.3f}",
        str(output_mp4_abs),
    ]
    subprocess.run(cmd, cwd=str(work_dir), check=True, capture_output=True, text=True)
    return probe_video(output_mp4_abs)


def extract_review_frames(
    video_mp4: Path,
    cues: list[CaptionCue],
    frames_dir: Path,
    total_duration: float | None = None,
) -> list[Path]:
    """Extract one PNG frame at the midpoint of each narration cue for visual QA."""
    frames_dir.mkdir(parents=True, exist_ok=True)
    max_seek = max(0.0, (total_duration - 0.15)) if total_duration and total_duration > 0.2 else None
    extracted: list[Path] = []
    for cue in cues:
        midpoint = cue.start_seconds + max(0.25, (cue.end_seconds - cue.start_seconds) * 0.5)
        if max_seek is not None:
            midpoint = min(midpoint, max_seek)
        frame_path = frames_dir / f"scene_{cue.index + 1:02d}.png"
        subprocess.run(
            [
                "ffmpeg",
                "-y",
                "-ss",
                f"{midpoint:.3f}",
                "-i",
                str(video_mp4),
                "-frames:v",
                "1",
                str(frame_path),
            ],
            check=True,
            capture_output=True,
            text=True,
        )
        if frame_path.exists():
            extracted.append(frame_path)
    return extracted
