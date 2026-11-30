"""Production web bundle size, font weight, and static asset weight guardrail enforcer."""

from __future__ import annotations

import gzip
from pathlib import Path
from typing import Any

from .static_guardrails import BUDGETS_PATH, REPO_ROOT, load_budgets

IMAGE_EXTENSIONS: frozenset[str] = frozenset({".png", ".jpg", ".jpeg", ".webp", ".avif", ".gif", ".svg"})


def _measure_files(root: Path, suffixes: tuple[str, ...]) -> dict[str, Any]:
    if not root.is_dir():
        return {
            "file_count": 0,
            "total_raw_kb": 0.0,
            "total_gzip_kb": 0.0,
            "largest_file": None,
            "largest_raw_kb": 0.0,
            "largest_gzip_kb": 0.0,
        }
    files = sorted(
        f for f in root.rglob("*") if f.is_file() and f.suffix.lower() in suffixes
    )
    total_raw = 0
    total_gz = 0
    largest_file: str | None = None
    largest_raw = 0
    largest_gz = 0
    for f in files:
        raw_bytes = f.read_bytes()
        gz_bytes = gzip.compress(raw_bytes, compresslevel=6)
        raw_len = len(raw_bytes)
        gz_len = len(gz_bytes)
        total_raw += raw_len
        total_gz += gz_len
        if gz_len > largest_gz:
            largest_gz = gz_len
            largest_raw = raw_len
            largest_file = f.relative_to(root).as_posix()
    return {
        "file_count": len(files),
        "total_raw_kb": round(total_raw / 1024.0, 2),
        "total_gzip_kb": round(total_gz / 1024.0, 2),
        "largest_file": largest_file,
        "largest_raw_kb": round(largest_raw / 1024.0, 2),
        "largest_gzip_kb": round(largest_gz / 1024.0, 2),
    }


def check_web_bundle_budgets(
    repo_root: Path = REPO_ROOT,
    budgets_path: Path = BUDGETS_PATH,
) -> dict[str, Any]:
    """Verify web/dist build output, fonts, and all web/public images stay within budgets."""
    budgets = load_budgets(budgets_path).get("web_bundle_budgets", {})
    web_root = repo_root / "web"
    dist_client = web_root / "dist" / "client"
    dist_server = web_root / "dist" / "server"
    public_dir = web_root / "public"

    errors: list[str] = []
    if not dist_client.is_dir() or not dist_server.is_dir():
        return {
            "suite": "web_bundle_budgets",
            "passed": False,
            "errors": [
                "web/dist build output is missing. Run `npm --prefix web run build` before checking bundle budgets."
            ],
            "metrics": {},
            "budgets": budgets,
        }

    client_js = _measure_files(dist_client, (".js", ".mjs", ".cjs"))
    client_css = _measure_files(dist_client, (".css",))
    client_fonts = _measure_files(dist_client, (".woff2", ".woff"))
    server_js = _measure_files(dist_server, (".js", ".mjs", ".cjs"))

    image_files = (
        sorted(f for f in public_dir.rglob("*") if f.is_file() and f.suffix.lower() in IMAGE_EXTENSIONS)
        if public_dir.is_dir()
        else []
    )
    total_img_kb = round(sum(f.stat().st_size for f in image_files) / 1024.0, 2)
    largest_img_name: str | None = None
    largest_img_kb = 0.0
    for f in image_files:
        sz_kb = round(f.stat().st_size / 1024.0, 2)
        if sz_kb > largest_img_kb:
            largest_img_kb = sz_kb
            largest_img_name = f.relative_to(public_dir).as_posix()

    if client_js["file_count"] == 0:
        errors.append("web/dist/client contains zero .js bundles.")
    if server_js["file_count"] == 0:
        errors.append("web/dist/server contains zero .js bundles.")

    checks = [
        ("client_js_total_raw_kb", client_js["total_raw_kb"], "Total client JS (raw)"),
        ("client_js_total_gzip_kb", client_js["total_gzip_kb"], "Total client JS (gzip)"),
        ("client_js_largest_chunk_gzip_kb", client_js["largest_gzip_kb"], f"Largest client JS chunk ({client_js['largest_file']}) gzip"),
        ("client_css_total_raw_kb", client_css["total_raw_kb"], "Total client CSS (raw)"),
        ("client_css_total_gzip_kb", client_css["total_gzip_kb"], "Total client CSS (gzip)"),
        ("client_fonts_total_kb", client_fonts["total_raw_kb"], "Total self-hosted client fonts (.woff2)"),
        ("server_js_total_raw_kb", server_js["total_raw_kb"], "Total Cloudflare Worker JS (raw)"),
        ("server_js_total_gzip_kb", server_js["total_gzip_kb"], "Total Cloudflare Worker JS (gzip)"),
        ("public_images_total_kb", total_img_kb, "Total web/public image weight"),
        ("public_image_single_max_kb", largest_img_kb, f"Largest single public image ({largest_img_name})"),
    ]

    comparisons: list[dict[str, Any]] = []
    for key, actual, label in checks:
        limit = float(budgets[key])
        ok = actual <= limit
        comparisons.append(
            {
                "metric": key,
                "label": label,
                "actual_kb": actual,
                "budget_kb": limit,
                "passed": ok,
            }
        )
        if not ok:
            errors.append(f"Bundle budget exceeded for {label}: {actual:.2f} KB > {limit:.2f} KB limit.")

    return {
        "suite": "web_bundle_budgets",
        "passed": len(errors) == 0,
        "errors": errors,
        "comparisons": comparisons,
        "metrics": {
            "client_js": client_js,
            "client_css": client_css,
            "client_fonts": client_fonts,
            "server_js": server_js,
            "public_images": {
                "file_count": len(image_files),
                "total_kb": total_img_kb,
                "largest_file": largest_img_name,
                "largest_kb": largest_img_kb,
            },
        },
        "budgets": budgets,
    }
