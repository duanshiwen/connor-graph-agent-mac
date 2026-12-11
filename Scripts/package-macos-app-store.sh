#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ACTION=archive
TEAM_ID="${CONNOR_APP_STORE_TEAM_ID:-}"
BUILD_ROOT="${CONNOR_APP_STORE_BUILD_DIR:-$ROOT_DIR/.build/app-store}"
ARCHIVE_PATH=""
UNSIGNED=0
VERSION=""
BUILD_NUMBER=""

usage() {
  cat <<'USAGE'
Usage: Scripts/package-macos-app-store.sh [archive|export|upload] [options]

  archive                  Build a universal AppStore .xcarchive (default).
  export                   Validate and export an existing signed archive locally.
  upload                   Validate and upload an existing signed archive to Apple.
  --team-id ID             Required for signed actions; use fuqiang duan's Team ID.
  --archive-path PATH      Default: .build/app-store/Connor.xcarchive.
  --version VERSION        Override marketing version when archiving.
  --build-number NUMBER    Override build number when archiving; increase per upload.
  --unsigned               Archive only, for compilation/structure checks without credentials.

Environment:
  CONNOR_APP_STORE_TEAM_ID  Team ID; never inferred from the old project's team.
  CONNOR_APP_COPYRIGHT      Copyright text with the actual rights holder (signed archive).
  CONNOR_APP_STORE_BUILD_DIR  Build/export directory (default: .build/app-store).

Unsigned archives cannot be exported, uploaded, or used as a signed runtime test.
No upload happens unless the upload action is explicitly selected.
USAGE
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    archive|export|upload) ACTION="$1"; shift ;;
    --team-id|--archive-path|--version|--build-number)
      [[ $# -ge 2 && -n "$2" && "$2" != --* ]] || { echo "error: missing value for $1" >&2; exit 2; }
      case "$1" in
        --team-id) TEAM_ID="$2" ;;
        --archive-path) ARCHIVE_PATH="$2" ;;
        --version) VERSION="$2" ;;
        --build-number) BUILD_NUMBER="$2" ;;
      esac
      shift 2 ;;
    --unsigned) UNSIGNED=1; shift ;;
    --help|-h) usage; exit 0 ;;
    *) echo "error: unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done
[[ -n "$ARCHIVE_PATH" ]] || ARCHIVE_PATH="$BUILD_ROOT/Connor.xcarchive"
if [[ "$UNSIGNED" == 1 && "$ACTION" != archive ]]; then
  echo "error: --unsigned is only supported for archive" >&2; exit 2
fi
if [[ "$UNSIGNED" == 0 && ! "$TEAM_ID" =~ ^[A-Z0-9]{10}$ ]]; then
  echo "error: supply the actual distribution team's 10-character Team ID with --team-id" >&2; exit 2
fi
if [[ "$ACTION" == archive ]]; then
  if [[ -e "$ARCHIVE_PATH" ]]; then
    echo "error: archive already exists; choose another --archive-path: $ARCHIVE_PATH" >&2; exit 2
  fi
  if [[ "$UNSIGNED" == 0 && -z "${CONNOR_APP_COPYRIGHT:-}" ]]; then
    echo "error: set CONNOR_APP_COPYRIGHT to the actual rights holder's copyright text" >&2; exit 2
  fi
  SETTINGS=("ARCHS=arm64 x86_64" ONLY_ACTIVE_ARCH=NO "DEVELOPMENT_TEAM=$TEAM_ID")
  [[ -z "$VERSION" ]] || SETTINGS+=("MARKETING_VERSION=$VERSION")
  [[ -z "$BUILD_NUMBER" ]] || SETTINGS+=("CURRENT_PROJECT_VERSION=$BUILD_NUMBER")
  SETTINGS+=("CONNOR_APP_COPYRIGHT=${CONNOR_APP_COPYRIGHT:-}")
  XCODE_ARGS=(-project "$ROOT_DIR/ConnorGraphAgentMac.xcodeproj"
    -scheme ConnorGraphAgentMacApp-AppStore -configuration AppStore
    -destination 'generic/platform=macOS'
    -derivedDataPath "$BUILD_ROOT/DerivedData" -archivePath "$ARCHIVE_PATH")
  if [[ "$UNSIGNED" == 1 ]]; then
    SETTINGS+=(CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO)
  else
    XCODE_ARGS+=(-allowProvisioningUpdates)
  fi
  mkdir -p "$BUILD_ROOT"
  # Tests are run separately; packaging never silently starts the Rust test suite.
  CONNOR_SEARCH_KERNEL_SKIP_TESTS=1 CONNOR_RUST_TARGET= CONNOR_CODESIGN_IDENTITY= \
    xcodebuild "${XCODE_ARGS[@]}" "${SETTINGS[@]}" archive
  CHECK_ARGS=("$ARCHIVE_PATH")
  [[ "$UNSIGNED" == 0 ]] || CHECK_ARGS+=(--allow-unsigned)
  python3 "$ROOT_DIR/Scripts/validate-app-store-archive.py" "${CHECK_ARGS[@]}"
  exit 0
fi

python3 "$ROOT_DIR/Scripts/validate-app-store-archive.py" "$ARCHIVE_PATH" --team-id "$TEAM_ID"
mkdir -p "$BUILD_ROOT"
EXPORT_OPTIONS="$(mktemp "$BUILD_ROOT/ExportOptions.XXXXXX")"
trap 'rm -f "$EXPORT_OPTIONS"' EXIT
cp "$ROOT_DIR/Configuration/ExportOptions-AppStore.plist" "$EXPORT_OPTIONS"
/usr/libexec/PlistBuddy -c "Add :teamID string $TEAM_ID" "$EXPORT_OPTIONS"
if [[ "$ACTION" == upload ]]; then
  /usr/libexec/PlistBuddy -c 'Set :destination upload' "$EXPORT_OPTIONS"
fi
xcodebuild -exportArchive -archivePath "$ARCHIVE_PATH" \
  -exportOptionsPlist "$EXPORT_OPTIONS" -exportPath "$BUILD_ROOT/export" \
  -allowProvisioningUpdates
