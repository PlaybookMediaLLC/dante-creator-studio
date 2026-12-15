#!/usr/bin/env bash
set -euo pipefail

# Resolves a Python >= 3.10 interpreter that has PyYAML available for repository guardrails.
# Preserves active virtualenvs / pyenv / uv / conda / CI toolchains ahead of Homebrew
# while still discovering Homebrew Python on macOS GUI git clients with minimal PATH.

export PATH="$PATH:/opt/homebrew/bin:/usr/local/bin"

check_python() {
  local bin="$1"
  [ -n "$bin" ] && [ -x "$bin" ] && "$bin" -c 'import sys, yaml; sys.exit(0 if sys.version_info >= (3, 10) else 1)' >/dev/null 2>&1
}

# If DANTE_GUARDRAILS_PYTHON is explicitly set, validate it and fail fast if unusable.
if [ -n "${DANTE_GUARDRAILS_PYTHON:-}" ]; then
  explicit="$(command -v "$DANTE_GUARDRAILS_PYTHON" 2>/dev/null || true)"
  if check_python "$explicit"; then
    printf '%s\n' "$explicit"
    exit 0
  fi
  echo "[guardrails] ERROR: DANTE_GUARDRAILS_PYTHON='$DANTE_GUARDRAILS_PYTHON' is not an executable Python >= 3.10 with PyYAML installed." >&2
  exit 1
fi

candidates=()
if [ -n "${VIRTUAL_ENV:-}" ]; then
  candidates+=("${VIRTUAL_ENV}/bin/python3")
fi
candidates+=(
  "python3"
  "python3.12"
  "python3.13"
  "python3.11"
  "python3.10"
  "/opt/homebrew/bin/python3.12"
  "/opt/homebrew/bin/python3.13"
  "/opt/homebrew/bin/python3"
  "/usr/local/bin/python3"
  "/usr/bin/python3"
)

seen_paths=""
for cand in "${candidates[@]}"; do
  resolved="$(command -v "$cand" 2>/dev/null || true)"
  if [ -z "$resolved" ] || [ ! -x "$resolved" ]; then
    continue
  fi
  case "$seen_paths" in
    *"|${resolved}|"*)
      continue
      ;;
  esac
  seen_paths="${seen_paths}|${resolved}|"
  if check_python "$resolved"; then
    printf '%s\n' "$resolved"
    exit 0
  fi
done

echo "[guardrails] ERROR: Could not find a Python >= 3.10 interpreter with PyYAML installed." >&2
echo "[guardrails] Install PyYAML (e.g. 'python3 -m pip install pyyaml' or 'brew install python@3.12') or set DANTE_GUARDRAILS_PYTHON." >&2
exit 1
