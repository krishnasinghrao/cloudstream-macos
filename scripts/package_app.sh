#!/usr/bin/env bash
#
# CloudStream macOS — release packaging.
#
# Pipeline: daemon fat jar -> jlink runtime + AppCDS -> verified media
# closure -> Xcode Release archive -> private candidate -> nested ad-hoc
# signing -> verification (signatures, native closure, minimum macOS, entry
# points) -> DMG of that exact candidate -> one publication into dist through
# publish_artifact.sh.
#
# Every DMG may be installed on another Mac, so it must load only from its own
# bundle. CS_ALLOW_NOT_PORTABLE=1 builds one for this Mac alone; do not
# distribute it. Nothing is written to dist until the candidate has passed
# every check, and a failed run leaves the previously published generation in
# place.
#
# Prints `generation=<path>`, `dmg=<path>` for callers (CI uploads that DMG).
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CLIENT_DIR="$REPO_ROOT/client"
APP_NAME="CloudStream"
BUILD_DIR="$CLIENT_DIR/build/Release"
[[ $# -eq 0 ]] || { echo "usage: $0" >&2; exit 2; }
REACH="portable"
if [[ "${CS_ALLOW_NOT_PORTABLE:-0}" == "1" ]]; then REACH="local"; else export CS_PORTABLE=1; fi

step() { echo "==> $1"; }
# shellcheck source=lib_artifact.sh
source "$REPO_ROOT/scripts/lib_artifact.sh"

# --- 1. Daemon jar, runtime, media ----------------------------------------------
step "Building daemon fat jar (:engine:jar)"
( cd "$REPO_ROOT" && ./gradlew :engine:jar :engine:sbom --console=plain -q )

step "Bundling minimal runtime (jlink + AppCDS)"
# A self-contained JDK, so the runtime runs on every supported Mac. CI and
# CS_RUNTIME_JDK provide their own.
[[ -n "${CI:-}" || -n "${CS_RUNTIME_JDK:-}" ]] || "$REPO_ROOT/scripts/fetch_vendor_jdk.sh"
"$REPO_ROOT/scripts/bundle_runtime.sh" "$REPO_ROOT/engine/build/libs/daemon.jar"

step "Preparing media binaries"
prepare_media "$REACH"

# --- 2. Xcode Release archive ---------------------------------------------------
step "Generating Xcode project (xcodegen)"
( cd "$CLIENT_DIR" && xcodegen generate )

step "Building Xcode Release archive"
BUILD_ID="$(date -u +%Y%m%dT%H%M%SZ)-$(git -C "$REPO_ROOT" rev-parse --short HEAD 2>/dev/null || echo nogit)"
ARCHIVE_PATH="$BUILD_DIR/${APP_NAME}-$BUILD_ID.xcarchive"
CANDIDATE_DIR="$BUILD_DIR/candidate-$BUILD_ID"
cleanup() { rm -rf "$CANDIDATE_DIR" "$ARCHIVE_PATH"; }
trap cleanup EXIT
mkdir -p "$BUILD_DIR/logs"
"$REPO_ROOT/scripts/run_logged.sh" "$BUILD_DIR/logs/archive-$BUILD_ID.log" \
    xcodebuild -project "$CLIENT_DIR/CloudStreamMac.xcodeproj" \
    -scheme CloudStreamMac \
    -configuration Release \
    -derivedDataPath "$BUILD_DIR/DerivedData" \
    archive -archivePath "$ARCHIVE_PATH" CS_ENGINE_PREPARED=1 > /dev/null || {
    status=$?
    grep -F "error:" "$BUILD_DIR/logs/archive-$BUILD_ID.log" | sort -u >&2 || true
    exit "$status"
}
[[ -d "$ARCHIVE_PATH/Products/Applications/${APP_NAME}.app" ]] || { echo "error: the archive has no app" >&2; exit 1; }

# --- 3. Private candidate ---------------------------------------------------------
# Everything below works on this copy. The archive is not modified and
# dist is not touched until the end.
rm -rf "$CANDIDATE_DIR"
mkdir -p "$CANDIDATE_DIR/dmg-root"
APP="$CANDIDATE_DIR/dmg-root/${APP_NAME}.app"
ditto "$ARCHIVE_PATH/Products/Applications/${APP_NAME}.app" "$APP"

# Load-command edits come first; nothing changes the bundle after signing.
step "Staging frameworks"
bash "$REPO_ROOT/scripts/stage_frameworks.sh" "$APP/Contents"
step "Recording the engine's class archive"
record_archive "$APP"

step "Signing (ad-hoc)"
sign_bundle "$APP"

step "Verifying the candidate"
verify_bundle "$APP" "$REACH"
selftest_bundle "$APP"
# native-inventory.json sits beside the app during verification; it is not
# part of the disk image.
mv "$CANDIDATE_DIR/dmg-root/native-inventory.json" "$CANDIDATE_DIR/native-inventory.json" 2>/dev/null || true

# --- 4. DMG of the verified candidate -------------------------------------------
step "Creating DMG"
DMG_PATH="$CANDIDATE_DIR/${APP_NAME}.dmg"
# hdiutil fills a mounted image and unmounts it, then the image is verified.
# Creating says "Resource busy" while macOS is still scanning the new files, and
# verifying has failed on GitHub's Macs too. An image that doesn't verify is made
# anew, and only a verified one gets past here. Any other error stops at once.
HDIUTIL_LOG="$CANDIDATE_DIR/hdiutil.log"
for attempt in 1 2 3 4 5; do
    if hdiutil create -volname "$APP_NAME" -srcfolder "$CANDIDATE_DIR/dmg-root" -ov -format ULMO "$DMG_PATH" \
        > /dev/null 2> "$HDIUTIL_LOG"; then
        if hdiutil verify "$DMG_PATH" > "$HDIUTIL_LOG" 2>&1; then break; fi
        echo "error: the disk image could not be verified:" >&2
        cat "$HDIUTIL_LOG" >&2
    else
        echo "error: the disk image could not be created:" >&2
        cat "$HDIUTIL_LOG" >&2
        grep -q "Resource busy" "$HDIUTIL_LOG" || exit 1
    fi
    [[ "$attempt" != 5 ]] || exit 1
    echo "    trying the disk image again"
    sleep $((attempt * 5))
done

# --- 5. Publish once --------------------------------------------------------------
step "Publishing to dist"
# The publisher looks for the inventory beside the app.
cp "$CANDIDATE_DIR/native-inventory.json" "$CANDIDATE_DIR/dmg-root/native-inventory.json" 2>/dev/null || true
ATTACH=()
while IFS= read -r line; do ATTACH+=("$line"); done < <(provenance_arguments "$APP")
PUBLISHED="$("$REPO_ROOT/scripts/publish_artifact.sh" --app "$APP" --dmg "$DMG_PATH" \
    --closure "$NATIVE_CLOSURE" --build-id "$BUILD_ID" ${ATTACH[@]+"${ATTACH[@]}"})"
GENERATION="$(sed -n 's/^generation=//p' <<<"$PUBLISHED")"
[[ -f "$GENERATION/${APP_NAME}.dmg" ]] || { echo "error: the publisher did not report a generation with a DMG" >&2; exit 1; }

echo
echo "Published: $GENERATION/${APP_NAME}.dmg ($(du -h "$GENERATION/${APP_NAME}.dmg" | cut -f1))"
echo "Budget check (Rules.md §3: <180 MB uncompressed / <95 MB DMG; CI enforces it with check_package_size.py):"
du -sh "$GENERATION/${APP_NAME}.app" 2>/dev/null || true
du -sh "$GENERATION/${APP_NAME}.app/Contents/Resources/runtime" "$GENERATION/${APP_NAME}.app/Contents/Resources/Binaries" \
    "$GENERATION/${APP_NAME}.app/Contents/Resources/tools" 2>/dev/null || true
echo "generation=$GENERATION"
echo "dmg=$GENERATION/${APP_NAME}.dmg"
