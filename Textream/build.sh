#!/bin/bash
set -euo pipefail

# Local universal macOS build script for Dante for Creators.
# For App Store distribution, use `fastlane mac release` or Xcode Archive (AppStore configuration).

SCHEME="Textream"
PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
BUILD_DIR="$PROJECT_DIR/build/release"
ARCHIVE_ARM="$BUILD_DIR/Dante-arm64.xcarchive"
ARCHIVE_X86="$BUILD_DIR/Dante-x86_64.xcarchive"
APP_NAME="Dante.app"
OUTPUT_DIR="$BUILD_DIR/universal"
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

echo "🔨 Building for Apple Silicon (arm64)…"
xcodebuild archive \
  "${ARCHIVE_COMMON_ARGS[@]}" \
  -archivePath "$ARCHIVE_ARM" \
  ARCHS=arm64 \
  ONLY_ACTIVE_ARCH=NO \
  SKIP_INSTALL=NO \
  BUILD_LIBRARY_FOR_DISTRIBUTION=YES \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  DEVELOPMENT_TEAM="" \
  -quiet

echo "🔨 Building for Intel (x86_64)…"
xcodebuild archive \
  "${ARCHIVE_COMMON_ARGS[@]}" \
  -archivePath "$ARCHIVE_X86" \
  ARCHS=x86_64 \
  ONLY_ACTIVE_ARCH=NO \
  SKIP_INSTALL=NO \
  BUILD_LIBRARY_FOR_DISTRIBUTION=YES \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  DEVELOPMENT_TEAM="" \
  -quiet

ARM_APP="$ARCHIVE_ARM/Products/Applications/$APP_NAME"
X86_APP="$ARCHIVE_X86/Products/Applications/$APP_NAME"

echo "🧬 Creating universal binary…"
cp -R "$ARM_APP" "$OUTPUT_APP"

has_both_architectures() {
  local architectures
  architectures=" $(lipo -archs "$1") "
  [[ "$architectures" == *" arm64 "* && "$architectures" == *" x86_64 "* ]]
}

# Find all Mach-O binaries and lipo them together
find "$ARM_APP" -type f | while read -r arm_file; do
  rel="${arm_file#"$ARM_APP"}"
  x86_file="$X86_APP$rel"
  out_file="$OUTPUT_APP$rel"

  if [ -f "$x86_file" ] && file "$arm_file" | grep -q "Mach-O"; then
    # Swift packages can embed prebuilt frameworks that are already universal.
    if has_both_architectures "$arm_file"; then
      continue
    fi
    lipo -create "$arm_file" "$x86_file" -output "$out_file"
    has_both_architectures "$out_file"
  fi
done

# Strip extended attributes / Finder metadata before signing so codesign & Gatekeeper stay clean
xattr -cr "$OUTPUT_APP"

sign_nested_code() {
  local identity="$1"
  shift
  if [ -d "$OUTPUT_APP/Contents/Frameworks" ]; then
    while IFS= read -r -d '' code; do
      if [ "$#" -gt 0 ]; then
        codesign --force --sign "$identity" "$@" "$code"
      else
        codesign --force --sign "$identity" "$code"
      fi
    done < <(find "$OUTPUT_APP/Contents/Frameworks" -depth \
      \( -type d -name '*.framework' -o -type f -name '*.dylib' \) -print0)
  fi
}

if [ -n "${SIGNING_IDENTITY:-}" ]; then
  echo "🖋️  Signing universal app with Developer ID…"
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
else
  echo "⚠️  SIGNING_IDENTITY is not set; creating a deeply ad-hoc signed build."
  sign_nested_code -
  codesign --force --sign - "$OUTPUT_APP"
  codesign --verify --deep --strict --verbose=2 "$OUTPUT_APP"
fi

# Staple the app before packaging it so both downloads work offline.
if [ -n "${SIGNING_IDENTITY:-}" ] && [ "${#NOTARY_ARGS[@]}" -gt 0 ]; then
  echo "🍎 Notarizing and stapling the universal app…"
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
