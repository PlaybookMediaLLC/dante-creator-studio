#!/bin/bash
set -euo pipefail

# Local macOS build script for Dante for Creators (defaults to Apple Silicon arm64; set BUILD_ARCHS=universal for arm64+x86_64).
# For App Store distribution, use `fastlane mac release` or Xcode Archive (TextreamAppStore scheme, AppStore configuration).

SCHEME="Textream"
BUILD_ARCHS="${BUILD_ARCHS:-arm64}"
if [ "$BUILD_ARCHS" != "arm64" ] && [ "$BUILD_ARCHS" != "universal" ]; then
  echo "Unsupported BUILD_ARCHS='$BUILD_ARCHS' (expected 'arm64' or 'universal')." >&2
  exit 1
fi
PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
BUILD_DIR="$PROJECT_DIR/build/release"
ARCHIVE_ARM="$BUILD_DIR/Dante-arm64.xcarchive"
ARCHIVE_X86="$BUILD_DIR/Dante-x86_64.xcarchive"
APP_NAME="Dante.app"
OUTPUT_DIR="$BUILD_DIR/$BUILD_ARCHS"
OUTPUT_APP="$OUTPUT_DIR/$APP_NAME"
DMG_NAME="Dante-for-Creators.dmg"
DMG_PATH="$BUILD_DIR/$DMG_NAME"
DEVELOPER_ID_ENTITLEMENTS="$PROJECT_DIR/Textream/Textream-DeveloperID.entitlements"

NOTARY_ARGS=()
if [ -n "${APPLE_NOTARY_KEY_PATH:-}" ] && [ -n "${APPLE_NOTARY_KEY_ID:-}" ] && [ -n "${APPLE_NOTARY_ISSUER_ID:-}" ]; then
  NOTARY_ARGS=(--key "$APPLE_NOTARY_KEY_PATH" --key-id "$APPLE_NOTARY_KEY_ID" --issuer "$APPLE_NOTARY_ISSUER_ID")
elif [ -n "${APPLE_ID:-}" ] && [ -n "${APPLE_APP_PASSWORD:-}" ] && [ -n "${APPLE_TEAM_ID:-}" ]; then
  NOTARY_ARGS=(--apple-id "$APPLE_ID" --password "$APPLE_APP_PASSWORD" --team-id "$APPLE_TEAM_ID")
fi

if [ "${REQUIRE_NOTARIZATION:-0}" = 1 ]; then
  if [ -z "${SIGNING_IDENTITY:-}" ] || [ "$SIGNING_IDENTITY" = - ] || [ "${#NOTARY_ARGS[@]}" -eq 0 ]; then
    echo "Release requires a Developer ID signing identity and complete notarization credentials." >&2
    exit 1
  fi
fi

notarize() {
  local artifact="$1"
  local result="$artifact.notary.json"
  xcrun notarytool submit "$artifact" "${NOTARY_ARGS[@]}" --wait --output-format json > "$result"
  python3 - "$result" <<'PY'
import json, sys
with open(sys.argv[1]) as result:
    status = json.load(result).get("status")
if status != "Accepted":
    sys.exit(f"Notarization was not accepted ({status}); see {sys.argv[1]}")
PY
}

echo "🧹 Cleaning previous build…"
rm -rf "$BUILD_DIR"
mkdir -p "$BUILD_DIR" "$OUTPUT_DIR"

ARCHIVE_COMMON_ARGS=(
  -project "$PROJECT_DIR/Textream.xcodeproj"
  -scheme "$SCHEME"
  -configuration Release
  -destination "generic/platform=macOS"
)
if [ -n "${SPM_SOURCE_PACKAGES_DIR:-}" ]; then
  ARCHIVE_COMMON_ARGS+=(-clonedSourcePackagesDirPath "$SPM_SOURCE_PACKAGES_DIR")
fi
if [ -n "${DERIVED_DATA_PATH:-}" ]; then
  # Scrub staged archive product outputs while preserving compiled SwiftPM/object intermediates
  # so deleted resources or stale Info.plist files from an earlier archive can never leak in.
  rm -rf \
    "$DERIVED_DATA_PATH/Build/Intermediates.noindex/ArchiveIntermediates/$SCHEME/InstallationBuildProductsLocation" \
    "$DERIVED_DATA_PATH/Build/Intermediates.noindex/ArchiveIntermediates/$SCHEME/BuildProductsPath"
  ARCHIVE_COMMON_ARGS+=(-derivedDataPath "$DERIVED_DATA_PATH")
fi

echo "🔨 Building for Apple Silicon (arm64)…"
xcodebuild archive \
  "${ARCHIVE_COMMON_ARGS[@]}" \
  -archivePath "$ARCHIVE_ARM" \
  ARCHS=arm64 \
  ONLY_ACTIVE_ARCH=NO \
  SKIP_INSTALL=NO \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  DEVELOPMENT_TEAM="" \
  -quiet

ARM_APP="$ARCHIVE_ARM/Products/Applications/$APP_NAME"

has_architecture() {
  local architectures
  architectures=" $(lipo -archs "$1") "
  [[ "$architectures" == *" $2 "* ]]
}

has_both_architectures() {
  has_architecture "$1" "arm64" && has_architecture "$1" "x86_64"
}

if [ "$BUILD_ARCHS" = "universal" ]; then
  echo "🔨 Building for Intel (x86_64)…"
  xcodebuild archive \
    "${ARCHIVE_COMMON_ARGS[@]}" \
    -archivePath "$ARCHIVE_X86" \
    ARCHS=x86_64 \
    ONLY_ACTIVE_ARCH=NO \
    SKIP_INSTALL=NO \
    CODE_SIGNING_ALLOWED=NO \
    CODE_SIGNING_REQUIRED=NO \
    DEVELOPMENT_TEAM="" \
    -quiet

  X86_APP="$ARCHIVE_X86/Products/Applications/$APP_NAME"

  echo "🧬 Creating universal binary…"
  cp -R "$ARM_APP" "$OUTPUT_APP"

  # Find all Mach-O binaries and lipo them together
  while IFS= read -r -d '' arm_file; do
    rel="${arm_file#"$ARM_APP"}"
    x86_file="$X86_APP$rel"
    out_file="$OUTPUT_APP$rel"

    if [ -f "$x86_file" ]; then
      file_desc="$(file -b -- "$arm_file")"
      if [[ "$file_desc" == *"Mach-O"* ]]; then
        # Swift packages can embed prebuilt frameworks that are already universal.
        if has_both_architectures "$arm_file"; then
          continue
        fi
        lipo -create "$arm_file" "$x86_file" -output "$out_file"
        has_both_architectures "$out_file"
      fi
    fi
  done < <(find "$ARM_APP" -type f -print0)
else
  echo "📦 Staging Apple Silicon (arm64) app bundle…"
  cp -R "$ARM_APP" "$OUTPUT_APP"
fi

# Strip extended attributes / Finder metadata before signing so codesign & Gatekeeper stay clean
xattr -cr "$OUTPUT_APP"

if [ -n "${EXPECTED_MARKETING_VERSION:-}" ] || [ -n "${EXPECTED_BUILD_NUMBER:-}" ]; then
  python3 -B - "$OUTPUT_APP/Contents/Info.plist" "${EXPECTED_MARKETING_VERSION:-}" "${EXPECTED_BUILD_NUMBER:-}" <<'PY'
import pathlib, plistlib, sys
plist_path = pathlib.Path(sys.argv[1])
expected_short, expected_build = sys.argv[2], sys.argv[3]
if not plist_path.is_file():
    sys.exit(f"Missing Info.plist at {plist_path}")
info = plistlib.loads(plist_path.read_bytes())
if expected_short and str(info.get("CFBundleShortVersionString", "")) != expected_short:
    sys.exit(
        f"CFBundleShortVersionString mismatch: expected {expected_short!r}, got {info.get('CFBundleShortVersionString')!r}"
    )
if expected_build and str(info.get("CFBundleVersion", "")) != expected_build:
    sys.exit(
        f"CFBundleVersion mismatch: expected {expected_build!r}, got {info.get('CFBundleVersion')!r}"
    )
PY
fi

# Run full bundle compliance audit (GPL exclusion, Mach-O archs, PrivacyInfo, entitlements) before signing.
# Fail closed when REQUIRE_NOTARIZATION=1 and the compliance script is missing.
COMPLIANCE_SCRIPT="$PROJECT_DIR/../scripts/verify_bundle_compliance.py"
COMPLIANCE_ARCH_ARGS=(--require-arch arm64)
if [ "$BUILD_ARCHS" = "universal" ]; then
  COMPLIANCE_ARCH_ARGS=(--require-universal)
fi
if [ -f "$COMPLIANCE_SCRIPT" ]; then
  echo "🛡️  Verifying bundle compliance…"
  python3 -B "$COMPLIANCE_SCRIPT" \
    --app-bundle "$OUTPUT_APP" \
    --platform macos \
    "${COMPLIANCE_ARCH_ARGS[@]}" \
    --entitlements "$DEVELOPER_ID_ENTITLEMENTS" \
    --require-privacy-reason NSPrivacyAccessedAPICategoryUserDefaults:CA92.1 \
    --require-privacy-reason NSPrivacyAccessedAPICategorySystemBootTime:35F9.1 \
    --require-privacy-reason NSPrivacyAccessedAPICategoryDiskSpace:E174.1 \
    --require-privacy-reason NSPrivacyAccessedAPICategoryDiskSpace:85F4.1 \
    --require-privacy-reason NSPrivacyAccessedAPICategoryFileTimestamp:C617.1
elif [ "${REQUIRE_NOTARIZATION:-0}" = 1 ]; then
  echo "ERROR: Required bundle compliance script not found at $COMPLIANCE_SCRIPT" >&2
  exit 1
else
  # Standalone local ad-hoc fallback when build.sh is executed outside the full repo checkout.
  BAD_RESOURCES=()
  while IFS= read -r -d '' bad_entry; do
    BAD_RESOURCES+=("$bad_entry")
  done < <(find "$OUTPUT_APP" \( -iname '*luxtts*' -o -iname '*espeak*' \) -print0)
  if [ "${#BAD_RESOURCES[@]}" -gt 0 ]; then
    echo "ERROR: Forbidden copyleft/GPL resource(s) found inside $OUTPUT_APP:" >&2
    printf '  - %s\n' "${BAD_RESOURCES[@]}" >&2
    exit 1
  fi

  while IFS= read -r -d '' out_file; do
    file_desc="$(file -b -- "$out_file")"
    if [[ "$file_desc" == *"Mach-O"* ]]; then
      if [ "$BUILD_ARCHS" = "universal" ]; then
        if ! has_both_architectures "$out_file"; then
          echo "ERROR: Non-universal Mach-O binary inside $OUTPUT_APP: $out_file ($(lipo -archs "$out_file" 2>/dev/null || echo unknown))" >&2
          exit 1
        fi
      elif ! has_architecture "$out_file" "arm64"; then
        echo "ERROR: Mach-O binary missing arm64 inside $OUTPUT_APP: $out_file ($(lipo -archs "$out_file" 2>/dev/null || echo unknown))" >&2
        exit 1
      fi
    fi
  done < <(find "$OUTPUT_APP" -type f -print0)
fi

sign_code_item() {
  local identity="$1"
  local target="$2"
  shift 2
  if [ "$#" -gt 0 ]; then
    codesign --force --sign "$identity" "$@" "$target"
  else
    codesign --force --sign "$identity" "$target"
  fi
}

sign_nested_code() {
  local identity="$1"
  shift
  local frameworks_dir="$OUTPUT_APP/Contents/Frameworks"
  if [ -d "$frameworks_dir" ]; then
    # 1. Sign nested XPC services first (e.g. Sparkle Downloader.xpc, Installer.xpc).
    #    Sparkle 2.6+ requires preserving Downloader.xpc's sandbox/network entitlements.
    while IFS= read -r -d '' xpc; do
      if [[ "$xpc" == */Downloader.xpc ]]; then
        sign_code_item "$identity" "$xpc" --preserve-metadata=entitlements ${@+"$@"}
      else
        sign_code_item "$identity" "$xpc" ${@+"$@"}
      fi
    done < <(find "$frameworks_dir" -depth -type d -name '*.xpc' -print0)

    # 2. Sign Sparkle's standalone Autoupdate Mach-O helper
    while IFS= read -r -d '' helper; do
      sign_code_item "$identity" "$helper" ${@+"$@"}
    done < <(find "$frameworks_dir" -type f -path '*/Sparkle.framework/Versions/*/Autoupdate' -print0)

    # 3. Sign nested helper apps (e.g. Sparkle Updater.app)
    while IFS= read -r -d '' app; do
      sign_code_item "$identity" "$app" ${@+"$@"}
    done < <(find "$frameworks_dir" -depth -type d -name '*.app' -print0)

    # 4. Sign dylibs and enclosing frameworks depth-first (including Sparkle.framework)
    while IFS= read -r -d '' code; do
      sign_code_item "$identity" "$code" ${@+"$@"}
    done < <(find "$frameworks_dir" -depth \
      \( -type d -name '*.framework' -o -type f -name '*.dylib' \) -print0)
  fi
}

if [ -n "${SIGNING_IDENTITY:-}" ]; then
  echo "🖋️  Signing ${BUILD_ARCHS} app with Developer ID…"
  sign_nested_code "$SIGNING_IDENTITY" --options runtime --timestamp
  codesign \
    --force \
    --sign "$SIGNING_IDENTITY" \
    --options runtime \
    --timestamp \
    --generate-entitlement-der \
    --entitlements "$DEVELOPER_ID_ENTITLEMENTS" \
    "$OUTPUT_APP"

  codesign --verify --deep --strict --verbose=2 "$OUTPUT_APP"
  if [ -f "$COMPLIANCE_SCRIPT" ]; then
    echo "🛡️  Verifying signed embedded entitlements…"
    python3 -B "$COMPLIANCE_SCRIPT" \
      --app-bundle "$OUTPUT_APP" \
      --platform macos \
      --require-signed
  fi
else
  echo "⚠️  SIGNING_IDENTITY is not set; creating a deeply ad-hoc signed build."
  sign_nested_code -
  codesign --force --sign - "$OUTPUT_APP"
  codesign --verify --deep --strict --verbose=2 "$OUTPUT_APP"
fi

# Staple the app before packaging it so both downloads work offline.
if [ -n "${SIGNING_IDENTITY:-}" ] && [ "${#NOTARY_ARGS[@]}" -gt 0 ]; then
  echo "🍎 Notarizing and stapling the ${BUILD_ARCHS} app…"
  ditto -c -k --sequesterRsrc --keepParent "$OUTPUT_APP" "$BUILD_DIR/Dante-notary.zip"
  notarize "$BUILD_DIR/Dante-notary.zip"
  xcrun stapler staple "$OUTPUT_APP"
  xcrun stapler validate "$OUTPUT_APP"
  spctl --assess --type execute --verbose=2 "$OUTPUT_APP"
fi

echo "📦 Creating DMG…"
rm -f "$DMG_PATH"

DMG_STAGING="$BUILD_DIR/dmg_staging"
rm -rf "$DMG_STAGING"
mkdir -p "$DMG_STAGING"
ditto "$OUTPUT_APP" "$DMG_STAGING/$APP_NAME"
ln -s /Applications "$DMG_STAGING/Applications"

hdiutil create \
  -volname "Dante for Creators" \
  -srcfolder "$DMG_STAGING" \
  -ov \
  -format UDZO \
  "$DMG_PATH" \
  -quiet

if [ -n "${SIGNING_IDENTITY:-}" ]; then
  echo "🖋️  Signing DMG with Developer ID…"
  codesign \
    --force \
    --sign "$SIGNING_IDENTITY" \
    --timestamp \
    --identifier com.playbookinteractivemediallc.app.dmg \
    "$DMG_PATH"

  codesign --verify --strict --verbose=2 "$DMG_PATH"

  if [ "${#NOTARY_ARGS[@]}" -gt 0 ]; then
    echo "🍎 Notarizing and stapling the DMG…"
    notarize "$DMG_PATH"
    xcrun stapler staple "$DMG_PATH"
    xcrun stapler validate "$DMG_PATH"
    spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG_PATH"
  else
    echo "⚠️  Developer ID signed, but notarization credentials are not set; skipping notarytool."
  fi
fi

rm -rf "$DMG_STAGING"

echo ""
echo "✅ Done!"
echo "   App:  $OUTPUT_APP"
echo "   DMG:  $DMG_PATH"
echo ""
lipo -info "$OUTPUT_APP/Contents/MacOS/Dante"
