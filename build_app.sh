#!/bin/zsh
# Builds ClaudeHub.app into ./build
#   ./build_app.sh             build only
#   ./build_app.sh --install   build + update /Applications/ClaudeHub.app
#   ./build_app.sh --beta      build + update "/Applications/ClaudeHub Beta.app"
#                              (own bundle id, runs beside the stable app)
set -e
cd "$(dirname "$0")"

swift build -c release

if [[ ! -f Resources/AppIcon.icns ]]; then
    swift Resources/gen_icon.swift
fi

NAME=ClaudeHub
EXECUTABLE=ClaudeHub
BUNDLE_ID=be.optimize.claudehub
if [[ "$1" == "--beta" ]]; then
    NAME="ClaudeHub Beta"
    EXECUTABLE=ClaudeHubBeta
    BUNDLE_ID=be.optimize.claudehub.beta
fi

APP="build/$NAME.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/ClaudeHub "$APP/Contents/MacOS/$EXECUTABLE"
cp Resources/Info.plist "$APP/Contents/"
cp Resources/AppIcon.icns "$APP/Contents/Resources/" 2>/dev/null || true
# The web app a phone gets from Remote Access.
mkdir -p "$APP/Contents/Resources/remote"
cp Resources/remote/index.html Resources/remote/sw.js "$APP/Contents/Resources/remote/"
plutil -replace CFBundleExecutable -string "$EXECUTABLE" "$APP/Contents/Info.plist"
plutil -replace CFBundleIdentifier -string "$BUNDLE_ID" "$APP/Contents/Info.plist"
plutil -replace CFBundleName -string "$NAME" "$APP/Contents/Info.plist"
plutil -replace CFBundleDisplayName -string "$NAME" "$APP/Contents/Info.plist"

# Sign with a real identity when there is one. Ad hoc signing differs with
# every build, so to the keychain each build is a new app: every saved account
# token asked for the login password again after each update, "Always Allow"
# or not. A stable identity keeps that answer. CLAUDEHUB_SIGN_IDENTITY picks
# one; without it the first Apple Development or Developer ID identity found
# is used, else ad hoc as before.
SIGN_IDENTITY="${CLAUDEHUB_SIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null \
    | awk -F'"' '/Developer ID Application|Apple Development/ {print $2; exit}')}"
SIGN_IDENTITY="${SIGN_IDENTITY:--}"

# What sudo runs for a password inside a session: it asks ClaudeHub, which
# asks you (see Sources/ClaudeHub/SudoAsk.swift).
mkdir -p "$APP/Contents/Resources/bin"
cp .build/release/ClaudeHubAskpass "$APP/Contents/Resources/bin/claudehub-askpass"
codesign --force -s "$SIGN_IDENTITY" "$APP/Contents/Resources/bin/claudehub-askpass"
# gpg-agent's pinentry: a card PIN asked the same way, once gpg-agent.conf
# points at it (see README).
cp .build/release/ClaudeHubPinentry "$APP/Contents/Resources/bin/claudehub-pinentry"
codesign --force -s "$SIGN_IDENTITY" "$APP/Contents/Resources/bin/claudehub-pinentry"

# Bundled zoetrope (MIT, https://github.com/furkankly/zoetrope) — the session
# flow graph. Vendor/zoetrope holds the universal binary assembled from the
# official v0.1.0 release archives (checksums in PROVENANCE).
if [[ -f Vendor/zoetrope/zoe ]]; then
    mkdir -p "$APP/Contents/Resources/bin"
    cp Vendor/zoetrope/zoe "$APP/Contents/Resources/bin/"
    cp Vendor/zoetrope/LICENSE "$APP/Contents/Resources/zoetrope-LICENSE"
    cp Vendor/zoetrope/PROVENANCE "$APP/Contents/Resources/zoetrope-PROVENANCE"
    codesign --force -s "$SIGN_IDENTITY" "$APP/Contents/Resources/bin/zoe"
fi
# License texts travel with the app: ours, and the ones the bundled
# software requires.
cp LICENSE "$APP/Contents/Resources/LICENSE"
cp NOTICE "$APP/Contents/Resources/NOTICE"
cp .build/checkouts/SwiftTerm/LICENSE "$APP/Contents/Resources/SwiftTerm-LICENSE" 2>/dev/null || true
codesign --force -s "$SIGN_IDENTITY" "$APP"
echo "Built $APP (signed: ${SIGN_IDENTITY/#-/ad hoc})"

if [[ "$1" == "--install" || "$1" == "--beta" ]]; then
    rm -rf "/Applications/$NAME.app"
    cp -R "$APP" /Applications/
    # Re-register with LaunchServices; a stale registration makes `open` fail silently
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "/Applications/$NAME.app"
    echo "Installed to /Applications/$NAME.app"
fi
