#!/bin/bash
# Builds TailscaleKit (libtailscale, Tailscale's own code as a library) into build/Tailscale, where
# the app finds it. Atelier then joins your tailnet by itself, with no Tailscale app installed. Without
# it Atelier still builds, and Settings ▸ Compute says how to add it. Needs Go (brew install go) and
# Xcode; takes a few minutes the first time.
# Usage: build-tailscale.sh [--update] [--with-test-control]
#   --update            first moves REVISION below to the head of libtailscale's main, the newest there
#                       is, and afterwards prints what to test. It doesn't commit. If the build fails,
#                       the old REVISION is put back.
#   --with-test-control also builds Tailscale's test control server, which --remote-tailnet-check uses
#                       to try real connections without a real sign-in.
# The revision built is recorded in build/Tailscale/revision. A release needs it to be REVISION, and
# REVISION to be the newest: Scripts/tailscale-version.sh checks both.

set -euo pipefail

# The revision of github.com/tailscale/libtailscale. BSD 3-Clause, compatible with Atelier's GPL-3.0.
REVISION=6e39932dde8ba75d13a79281cb0792d78e74e79f

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
cd "$PROJECT_ROOT"
source "$SCRIPT_DIR/tailscale-version.sh"
OUT="$PROJECT_ROOT/$TAILSCALE_BUILD"
SOURCE="$OUT/source"

UPDATE=false
TEST_CONTROL=false
for argument in "$@"; do
  case "$argument" in
    --update) UPDATE=true ;;
    --with-test-control) TEST_CONTROL=true ;;
    *)
      echo "usage: build-tailscale.sh [--update] [--with-test-control]" >&2
      exit 1
      ;;
  esac
done

# Homebrew's Go isn't on PATH in every shell. xcodebuild needs full Xcode.
export PATH="$PATH:/opt/homebrew/bin:/usr/local/go/bin"
if ! command -v go >/dev/null; then
  echo "error: Go isn't installed. Install it (brew install go) and run this again." >&2
  exit 1
fi
if [ -z "${DEVELOPER_DIR:-}" ] && ! xcodebuild -version >/dev/null 2>&1; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

set_pin() {
  sed -i '' "s/^REVISION=.*/REVISION=$1/" "$PROJECT_ROOT/Scripts/build-tailscale.sh"
}

OLD_REVISION="$REVISION"
if $UPDATE; then
  if ! REVISION="$(libtailscale_head)"; then
    echo "error: couldn't read the newest revision: no answer from $LIBTAILSCALE_URL. Nothing was changed." >&2
    exit 1
  fi
  if [ "$REVISION" = "$OLD_REVISION" ]; then
    echo "REVISION is already the head of libtailscale's main; building it."
  else
    trap 'set_pin "$OLD_REVISION"; echo "error: the update failed; REVISION is $OLD_REVISION again." >&2' EXIT
    set_pin "$REVISION"
  fi
fi

mkdir -p "$OUT"
if [ ! -d "$SOURCE/.git" ]; then
  tailscale_git clone --quiet "$LIBTAILSCALE_URL" "$SOURCE"
fi
tailscale_git -C "$SOURCE" fetch --quiet origin
git -C "$SOURCE" checkout --quiet --force "$REVISION"
# Upstream's Makefile never rebuilds a libtailscale.a that exists, whichever revision it's from.
git -C "$SOURCE" clean -ffdxq

cd "$SOURCE/swift"
make macos ios ios-sim
PRODUCTS="$SOURCE/swift/build/Build/Products"
rm -f "$PROJECT_ROOT/$TAILSCALE_RECORD"
rm -rf "$OUT/TailscaleKit.xcframework"
xcodebuild -create-xcframework \
  -framework "$PRODUCTS/Release/TailscaleKit.framework" \
  -framework "$PRODUCTS/Release-iphoneos/TailscaleKit.framework" \
  -framework "$PRODUCTS/Release-iphonesimulator/TailscaleKit.framework" \
  -output "$OUT/TailscaleKit.xcframework"

# Read by Config/Atelier.xcconfig when it's there: this is what makes `canImport(TailscaleKit)` true.
cat >"$OUT/Tailscale.xcconfig" <<'CONFIG'
// Written by Scripts/build-tailscale.sh.
ATELIER_TAILSCALEKIT = $(SRCROOT)/build/Tailscale/TailscaleKit.xcframework
FRAMEWORK_SEARCH_PATHS[sdk=macosx*] = $(inherited) $(ATELIER_TAILSCALEKIT)/macos-arm64
FRAMEWORK_SEARCH_PATHS[sdk=iphoneos*] = $(inherited) $(ATELIER_TAILSCALEKIT)/ios-arm64
FRAMEWORK_SEARCH_PATHS[sdk=iphonesimulator*] = $(inherited) $(ATELIER_TAILSCALEKIT)/ios-arm64_x86_64-simulator
OTHER_LDFLAGS = $(inherited) -framework AVKit -framework TailscaleKit
CONFIG

if $TEST_CONTROL; then
  cd "$SOURCE/tstestcontrol"
  go build -buildmode=c-shared -o "$OUT/libtstestcontrol.dylib"
  # The hardened runtime only loads libraries signed by the same team as the app.
  IDENTITY="$(sed -n 's/^CODE_SIGN_IDENTITY *= *//p' "$PROJECT_ROOT/Config/Local.xcconfig" 2>/dev/null || true)"
  codesign --force --sign "${IDENTITY:--}" "$OUT/libtstestcontrol.dylib"
fi

echo "$REVISION" >"$PROJECT_ROOT/$TAILSCALE_RECORD"
trap - EXIT
echo "Built $OUT/TailscaleKit.xcframework. Build Atelier again to include it."

if $UPDATE; then
  OLD_VERSION="$(tailscale_version_at "$SOURCE" "$OLD_REVISION" || true)"
  cat <<SUMMARY

libtailscale   $OLD_REVISION -> $REVISION
tailscale.com  ${OLD_VERSION:-unknown} -> $(tailscale_version_at "$SOURCE" "$REVISION")

Before committing Scripts/build-tailscale.sh, build the app and test it:
  Scripts/build.sh Release mac
  Scripts/build.sh Debug ipad-sim
  Scripts/test.sh --changed
  build/Atelier.app/Contents/MacOS/Atelier --remote-tailnet-check --quit   (needs --with-test-control)
  build/Atelier.app/Contents/MacOS/Atelier --remote-net-check --quit
  build/Atelier.app/Contents/MacOS/Atelier --remote-check --project remote-check-tailscale --quit
  build/Atelier.app/Contents/MacOS/Atelier --agent-net-check --project tailscale-check --quit
SUMMARY
fi
