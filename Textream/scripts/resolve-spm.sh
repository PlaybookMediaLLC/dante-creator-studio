#!/bin/bash
set -euo pipefail

# Resilient SwiftPM package resolution wrapper for Xcode and SwiftPM CLI CI builds.
# Retries transient network / CDN errors (including GitHub release asset HTTP 618
# expired-JWT redirects and timeouts) with exponential backoff and self-heals
# corrupted cached SourcePackages / artifact directories.

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT="$SCRIPT_DIR/../Textream.xcodeproj"
SCHEME=""
SOURCE_PACKAGES_DIR="${SPM_SOURCE_PACKAGES_DIR:-}"
PACKAGE_PATH=""
CACHE_PATH="${SPM_CACHE_PATH:-}"
MAX_ATTEMPTS="${SPM_RESOLVE_MAX_ATTEMPTS:-5}"
INITIAL_DELAY="${SPM_RESOLVE_INITIAL_DELAY:-5}"
MAX_DELAY="${SPM_RESOLVE_MAX_DELAY:-60}"

usage() {
  cat <<'EOF' >&2
Usage:
  Xcode project mode:
    resolve-spm.sh --scheme <name> --source-packages-dir <dir> [options]

  Standalone SwiftPM package mode:
    resolve-spm.sh --package-path <dir> [--cache-path <dir>] [options]

Options:
  --project <path>              Path to .xcodeproj (default: Textream/Textream.xcodeproj)
  --scheme <name>               Xcode scheme to resolve packages for
  --source-packages-dir <dir>   Directory passed to -clonedSourcePackagesDirPath
                                (or set SPM_SOURCE_PACKAGES_DIR)
  --package-path <dir>          Standalone SwiftPM package directory containing Package.swift
  --cache-path <dir>            Optional SwiftPM shared cache directory (--cache-path)
                                (or set SPM_CACHE_PATH)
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
    --package-path)
      require_value "$1" "${2:-}"
      PACKAGE_PATH="$2"
      shift 2
      ;;
    --cache-path)
      require_value "$1" "${2:-}"
      CACHE_PATH="$2"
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

if [ -n "$PACKAGE_PATH" ] && [ -n "$SCHEME" ]; then
  echo "resolve-spm.sh: --package-path and --scheme are mutually exclusive" >&2
  exit 2
fi

MODE="xcode"
TARGET_LABEL=""

if [ -n "$PACKAGE_PATH" ]; then
  MODE="swiftpm"
  if [ ! -d "$PACKAGE_PATH" ] || [ ! -f "$PACKAGE_PATH/Package.swift" ]; then
    echo "resolve-spm.sh: --package-path must be an existing directory containing Package.swift (got: '${PACKAGE_PATH}')" >&2
    exit 2
  fi
  if [ -n "$CACHE_PATH" ] && ! is_safe_source_packages_dir "$CACHE_PATH"; then
    echo "resolve-spm.sh: --cache-path must be a safe, non-root directory path (got: '${CACHE_PATH}')" >&2
    exit 2
  fi
  TARGET_LABEL="package '${PACKAGE_PATH}'"
else
  if [ -z "$SCHEME" ]; then
    echo "resolve-spm.sh: --scheme (or --package-path) is required" >&2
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
  TARGET_LABEL="scheme '${SCHEME}'"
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
  if [ "$MODE" = "swiftpm" ]; then
    if [ -n "$CACHE_PATH" ]; then
      mkdir -p -- "$CACHE_PATH"
      echo "[resolve-spm] Attempt ${attempt}/${MAX_ATTEMPTS}: resolving SwiftPM dependencies for ${TARGET_LABEL} (cache: ${CACHE_PATH})"
    else
      echo "[resolve-spm] Attempt ${attempt}/${MAX_ATTEMPTS}: resolving SwiftPM dependencies for ${TARGET_LABEL}"
    fi

    set +e
    if [ -n "$CACHE_PATH" ]; then
      swift package resolve --package-path "$PACKAGE_PATH" --cache-path "$CACHE_PATH"
    else
      swift package resolve --package-path "$PACKAGE_PATH"
    fi
    status=$?
    set -e
  else
    mkdir -p -- "$SOURCE_PACKAGES_DIR"
    echo "[resolve-spm] Attempt ${attempt}/${MAX_ATTEMPTS}: resolving SwiftPM dependencies for ${TARGET_LABEL} (dir: ${SOURCE_PACKAGES_DIR})"

    set +e
    xcodebuild -resolvePackageDependencies \
      -project "$PROJECT" \
      -scheme "$SCHEME" \
      -clonedSourcePackagesDirPath "$SOURCE_PACKAGES_DIR"
    status=$?
    set -e
  fi

  if [ "$status" -eq 0 ]; then
    echo "[resolve-spm] Resolved SwiftPM dependencies on attempt ${attempt}/${MAX_ATTEMPTS}."
    exit 0
  fi

  if [ "$attempt" -ge "$MAX_ATTEMPTS" ]; then
    log_error "SwiftPM dependency resolution failed for ${TARGET_LABEL} after ${MAX_ATTEMPTS} attempts (last exit code: ${status})."
    exit "$status"
  fi

  log_warn "SwiftPM dependency resolution failed for ${TARGET_LABEL} on attempt ${attempt}/${MAX_ATTEMPTS} (exit code: ${status})."

  # After a failed retry (or before the final attempt when max-attempts == 2),
  # wipe cached artifacts/SourcePackages to recover from a stale or corrupted cache.
  if [ "$attempt" -eq 2 ] || { [ "$attempt" -eq 1 ] && [ "$MAX_ATTEMPTS" -eq 2 ]; }; then
    if [ "$MODE" = "swiftpm" ]; then
      echo "[resolve-spm] Clearing cached SwiftPM state before retry for ${TARGET_LABEL}" >&2
      rm -rf -- "$PACKAGE_PATH/.build/artifacts" "$PACKAGE_PATH/.build/checkouts" "$PACKAGE_PATH/.build/workspace-state.json"
      if [ -n "$CACHE_PATH" ]; then
        rm -rf -- "$CACHE_PATH"
      fi
    else
      echo "[resolve-spm] Clearing cached SourcePackages directory before retry: ${SOURCE_PACKAGES_DIR}" >&2
      rm -rf -- "$SOURCE_PACKAGES_DIR"
    fi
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
