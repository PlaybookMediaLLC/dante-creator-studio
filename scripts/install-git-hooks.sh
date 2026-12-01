#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(git rev-parse --show-toplevel)"
EXISTING_HOOKS_PATH="$(git -C "$REPO_ROOT" config --local --get core.hooksPath || true)"
if [ -n "$EXISTING_HOOKS_PATH" ] && [ "$EXISTING_HOOKS_PATH" != ".githooks" ]; then
  echo "[guardrails] Warning: replacing existing local core.hooksPath='$EXISTING_HOOKS_PATH' with '.githooks'." >&2
fi

chmod +x "$REPO_ROOT/.githooks/pre-commit" "$REPO_ROOT/.githooks/pre-push"
git -C "$REPO_ROOT" config core.hooksPath .githooks
echo "Installed Dante for Creators git guardrails hooks (.githooks/pre-commit, .githooks/pre-push)."
echo "Bypass in emergencies with DANTE_SKIP_GUARDRAILS=1."
