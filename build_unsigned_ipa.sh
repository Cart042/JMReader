#!/usr/bin/env bash
set -euo pipefail

if ! xcodebuild -version >/dev/null 2>&1; then
  if [[ -d "/Applications/Xcode.app/Contents/Developer" ]]; then
    export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
  fi
fi

if ! xcodebuild -version >/dev/null 2>&1; then
  echo "error: xcodebuild is unavailable; install Xcode or set DEVELOPER_DIR." >&2
  exit 1
fi

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ARCHIVE_PATH="$ROOT_DIR/build/JMReader.xcarchive"
DERIVED_DATA_PATH="$ROOT_DIR/build/ArchiveDerivedData"
STAGING_DIR="$ROOT_DIR/build/ipa-staging"
IPA_OUTPUT="${1:-$ROOT_DIR/JMReader-unsigned.ipa}"
if [[ "$IPA_OUTPUT" != /* ]]; then
  IPA_OUTPUT="$(pwd)/$IPA_OUTPUT"
fi

# Clean only archive/staging/output paths so concurrent simulator builds in build/SimDerivedData stay untouched.
rm -rf "$ARCHIVE_PATH" "$STAGING_DIR" "$IPA_OUTPUT"
mkdir -p "$ROOT_DIR/build"

XCODEBUILD_EXTRA_ARGS=()
if [[ -n "${MARKETING_VERSION:-}" ]]; then
  XCODEBUILD_EXTRA_ARGS+=("MARKETING_VERSION=${MARKETING_VERSION}")
fi
if [[ -n "${CURRENT_PROJECT_VERSION:-}" ]]; then
  XCODEBUILD_EXTRA_ARGS+=("CURRENT_PROJECT_VERSION=${CURRENT_PROJECT_VERSION}")
fi

xcodebuild archive \
  -project "$ROOT_DIR/JMReader.xcodeproj" \
  -scheme JMReader \
  -configuration Release \
  -sdk iphoneos \
  -destination "generic/platform=iOS" \
  -archivePath "$ARCHIVE_PATH" \
  -derivedDataPath "$DERIVED_DATA_PATH" \
  CODE_SIGN_IDENTITY="" \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGNING_ALLOWED=NO \
  ${XCODEBUILD_EXTRA_ARGS[@]+"${XCODEBUILD_EXTRA_ARGS[@]}"}

APP_BUNDLE="$ARCHIVE_PATH/Products/Applications/JMReader.app"
if [[ ! -d "$APP_BUNDLE" ]]; then
  echo "error: archived app bundle not found at $APP_BUNDLE" >&2
  exit 1
fi

mkdir -p "$STAGING_DIR/Payload"
cp -R "$APP_BUNDLE" "$STAGING_DIR/Payload/JMReader.app"

INFO_PLIST="$STAGING_DIR/Payload/JMReader.app/Info.plist"
BUILT_SHORT_VERSION=""
BUILT_BUNDLE_VERSION=""
if [[ -f "$INFO_PLIST" ]]; then
  if [[ -x "/usr/libexec/PlistBuddy" ]]; then
    BUILT_SHORT_VERSION="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$INFO_PLIST" 2>/dev/null || true)"
    BUILT_BUNDLE_VERSION="$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$INFO_PLIST" 2>/dev/null || true)"
  elif command -v plutil >/dev/null 2>&1; then
    BUILT_SHORT_VERSION="$(plutil -extract CFBundleShortVersionString raw -o - "$INFO_PLIST" 2>/dev/null || true)"
    BUILT_BUNDLE_VERSION="$(plutil -extract CFBundleVersion raw -o - "$INFO_PLIST" 2>/dev/null || true)"
  fi
fi

mkdir -p "$(dirname "$IPA_OUTPUT")"
(
  cd "$STAGING_DIR"
  COPYFILE_DISABLE=1 zip -r -y -q "$IPA_OUTPUT" Payload
)

rm -rf "$STAGING_DIR"

if [[ ! -s "$IPA_OUTPUT" ]]; then
  echo "error: generated IPA is missing or empty at $IPA_OUTPUT" >&2
  exit 1
fi

IPA_CONTENTS="$(unzip -l "$IPA_OUTPUT")"
if ! grep -Fq "Payload/JMReader.app/JMReader" <<< "$IPA_CONTENTS"; then
  echo "error: Payload/JMReader.app/JMReader missing from $IPA_OUTPUT" >&2
  exit 1
fi

echo "Created unsigned IPA: $IPA_OUTPUT"
if [[ -n "$BUILT_SHORT_VERSION" || -n "$BUILT_BUNDLE_VERSION" ]]; then
  echo "Packaged version: CFBundleShortVersionString=${BUILT_SHORT_VERSION:-<unknown>}, CFBundleVersion=${BUILT_BUNDLE_VERSION:-<unknown>}"
fi
