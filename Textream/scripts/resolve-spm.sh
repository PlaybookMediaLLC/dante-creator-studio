#!/bin/bash
set -euo pipefail

# Resilient SwiftPM package resolution wrapper for Xcode CI builds.
# Retries transient network / CDN timeouts (such as GitHub release asset
# downloads for binary targets) with exponential backoff and self-heals
# corrupted cached SourcePackages directories.

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT="$SCRIPT_DIR/../Textream.xcodeproj"
SCHEME=""
SOURCE_PACKAGES_DIR="${SPM_SOURCE_PACKAGES_DIR:-}"
MAX_ATTEMPTS="${SPM_RESOLVE_MAX_ATTEMPTS:-5}"
INITIAL_DELAY="${SPM_RESOLVE_INITIAL_DELAY:-5}"
MAX_DELAY="${SPM_RESOLVE_MAX_DELAY:-60}"

usage() {
  cat <<'EOF' >&2
Usage: resolve-spm.sh --scheme <name> --source-packages-dir <dir> [options]

Options:
  --project <path>              Path to .xcodeproj (default: Textream/Textream.xcodeproj)
  --scheme <name>               Xcode scheme to resolve packages for (required)
  --source-packages-dir <dir>   Directory passed to -clonedSourcePackagesDirPath
                                (or set SPM_SOURCE_PACKAGES_DIR)
  --max-attempts <N>            Maximum resolution attempts (default: 5)
  --initial-delay <seconds>     Initial backoff delay in seconds (default: 5)
  --max-delay <seconds>         Maximum backoff delay in seconds (default: 60)
  -h, --help                    Show this help message
EOF
}

require_value() {
  local flag="$1"
  local value="${2:-}"
  if [ -z "$value" ]; then
    echo "resolve-spm.sh: missing value for $flag" >&2
    exit 2
  fi
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --project)
      require_value "$1" "${2:-}"
      PROJECT="$2"
      shift 2
      ;;
    --scheme)
      require_value "$1" "${2:-}"
      SCHEME="$2"
      shift 2
      ;;
    --source-packages-dir)
      require_value "$1" "${2:-}"
      SOURCE_PACKAGES_DIR="$2"
      shift 2
      ;;
    --max-attempts)
      require_value "$1" "${2:-}"
      MAX_ATTEMPTS="$2"
      shift 2
      ;;
    --initial-delay)
      require_value "$1" "${2:-}"
      INITIAL_DELAY="$2"
      shift 2
      ;;
    --max-delay)
      require_value "$1" "${2:-}"
      MAX_DELAY="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "resolve-spm.sh: unknown argument: $1" >&2
      usage
      exit 2
      ;;
  esac
done

is_non_negative_int() {
  case "$1" in
    ''|*[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

normalize_dir_path() {
  local dir="$1"
  local slash2='//'
  local slash1='/'
  while [ "${dir#*"$slash2"}" != "$dir" ]; do
    dir="${dir//$slash2/$slash1}"
  done
  while [ "${#dir}" -gt 1 ] && [ "${dir%/}" != "$dir" ]; do
    dir="${dir%/}"
  done
  printf '%s' "$dir"
}

is_safe_source_packages_dir() {
  local raw="$1"
  if [ -z "$raw" ]; then
    return 1
  fi
  case "$raw" in
    -*|*//*)
      return 1
      ;;
  esac
  local dir
  dir="$(normalize_dir_path "$raw")"
  if [ -z "$dir" ]; then
    return 1
  fi
  case "$dir" in
    /|.|..|/tmp|/var|/private/tmp|/private/var|/Users|/home)
      return 1
      ;;
    ./*|../*|*/.|*/..|*/./*|*/../*)
      return 1
      ;;
  esac
  if [ -n "${HOME:-}" ] && [ "$dir" = "$(normalize_dir_path "$HOME")" ]; then
    return 1
  fi
  # Refuse single-component top-level paths like /foo
  case "$dir" in
    /*/*) return 0 ;;
    /*) return 1 ;;
    *) return 0 ;;
  esac
}

if [ -z "$SCHEME" ]; then
  echo "resolve-spm.sh: --scheme is required" >&2
  exit 2
fi

if [ ! -d "$PROJECT" ]; then
  echo "resolve-spm.sh: --project directory does not exist: '${PROJECT}'" >&2
  exit 2
fi

if [ -z "$SOURCE_PACKAGES_DIR" ] || ! is_safe_source_packages_dir "$SOURCE_PACKAGES_DIR"; then
  echo "resolve-spm.sh: --source-packages-dir must be a safe, non-root directory path (got: '${SOURCE_PACKAGES_DIR}')" >&2
  exit 2
fi

if ! is_non_negative_int "$MAX_ATTEMPTS"; then
  echo "resolve-spm.sh: --max-attempts must be an integer >= 1 (got: '${MAX_ATTEMPTS}')" >&2
  exit 2
fi
MAX_ATTEMPTS=$((10#$MAX_ATTEMPTS))
if [ "$MAX_ATTEMPTS" -lt 1 ]; then
  echo "resolve-spm.sh: --max-attempts must be an integer >= 1 (got: '${MAX_ATTEMPTS}')" >&2
  exit 2
fi

if ! is_non_negative_int "$INITIAL_DELAY"; then
  echo "resolve-spm.sh: --initial-delay must be a non-negative integer (got: '${INITIAL_DELAY}')" >&2
  exit 2
fi
INITIAL_DELAY=$((10#$INITIAL_DELAY))

if ! is_non_negative_int "$MAX_DELAY"; then
  echo "resolve-spm.sh: --max-delay must be a non-negative integer (got: '${MAX_DELAY}')" >&2
  exit 2
fi
MAX_DELAY=$((10#$MAX_DELAY))

log_warn() {
  local msg="$1"
  echo "[resolve-spm] WARNING: $msg" >&2
  if [ "${GITHUB_ACTIONS:-false}" = "true" ]; then
    echo "::warning::$msg"
  fi
}

log_error() {
  local msg="$1"
  echo "[resolve-spm] ERROR: $msg" >&2
  if [ "${GITHUB_ACTIONS:-false}" = "true" ]; then
    echo "::error::$msg"
  fi
}

delay="$INITIAL_DELAY"
if [ "$MAX_DELAY" -gt 0 ] && [ "$delay" -gt "$MAX_DELAY" ]; then
  delay="$MAX_DELAY"
fi
attempt=1

while [ "$attempt" -le "$MAX_ATTEMPTS" ]; do
  mkdir -p -- "$SOURCE_PACKAGES_DIR"
  echo "[resolve-spm] Attempt ${attempt}/${MAX_ATTEMPTS}: resolving SwiftPM dependencies for scheme '${SCHEME}' (dir: ${SOURCE_PACKAGES_DIR})"

  set +e
  xcodebuild -resolvePackageDependencies \
    -project "$PROJECT" \
    -scheme "$SCHEME" \
    -clonedSourcePackagesDirPath "$SOURCE_PACKAGES_DIR"
  status=$?
  set -e

  if [ "$status" -eq 0 ]; then
    echo "[resolve-spm] Resolved SwiftPM dependencies on attempt ${attempt}/${MAX_ATTEMPTS}."
    exit 0
  fi

  if [ "$attempt" -ge "$MAX_ATTEMPTS" ]; then
    log_error "SwiftPM dependency resolution failed for scheme '${SCHEME}' after ${MAX_ATTEMPTS} attempts (last exit code: ${status})."
    exit "$status"
  fi

  log_warn "SwiftPM dependency resolution failed for scheme '${SCHEME}' on attempt ${attempt}/${MAX_ATTEMPTS} (exit code: ${status})."

  # After a failed retry (or before the final attempt when max-attempts == 2),
  # wipe the SourcePackages directory to recover from a stale or corrupted cache.
  if [ "$attempt" -eq 2 ] || { [ "$attempt" -eq 1 ] && [ "$MAX_ATTEMPTS" -eq 2 ]; }; then
    echo "[resolve-spm] Clearing cached SourcePackages directory before retry: ${SOURCE_PACKAGES_DIR}" >&2
    rm -rf -- "$SOURCE_PACKAGES_DIR"
  fi

  if [ "$delay" -gt 0 ]; then
    echo "[resolve-spm] Waiting ${delay}s before retry $((attempt + 1))/${MAX_ATTEMPTS}..." >&2
    sleep "$delay"
    next_delay=$((delay * 2))
    if [ "$MAX_DELAY" -gt 0 ] && [ "$next_delay" -gt "$MAX_DELAY" ]; then
      delay="$MAX_DELAY"
    else
      delay="$next_delay"
    fi
  fi

  attempt=$((attempt + 1))
done
