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
  CODE_SIGNING_ALLOWED=NO

APP_BUNDLE="$ARCHIVE_PATH/Products/Applications/JMReader.app"
if [[ ! -d "$APP_BUNDLE" ]]; then
  echo "error: archived app bundle not found at $APP_BUNDLE" >&2
  exit 1
fi

mkdir -p "$STAGING_DIR/Payload"
cp -R "$APP_BUNDLE" "$STAGING_DIR/Payload/JMReader.app"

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
