#!/bin/zsh
# Builds Clicky.app (Buddy) with only the Command Line Tools: no Xcode and no
# Apple ID. The app is signed for this Mac only.
#
#   tools/build-without-xcode.sh            build into build/nox/Clicky.app
#   tools/build-without-xcode.sh --install  also copy it to ~/Applications
#
# Differences from an Xcode build:
# - Sparkle (auto-update) is replaced by a stub module. Buddy never starts
#   its updater (startSparkleUpdater() is commented out), so nothing is lost.
# - The asset catalog is not compiled; the app icon is built with iconutil.
# - macOS ties the permissions to the signature. If the Keychain has a
#   self-signed code signing certificate called "Buddy Local Signing", every
#   build is signed with it and should keep them. Without one the signature is
#   ad hoc, and macOS asks for the permissions again after each rebuild.
set -euo pipefail
cd "$(dirname "$0")/.."
PROJECT_DIR="$PWD"
SRC="$PROJECT_DIR/leanring-buddy"
OUT="$PROJECT_DIR/build/nox"
APP="$OUT/Clicky.app"
BUNDLE_ID="com.leowuhacohen.buddy"
TARGET="arm64-apple-macos14.2"
SDK="$(xcrun --show-sdk-path)"

rm -rf "$OUT"
mkdir -p "$OUT/stubs" "$APP/Contents/MacOS" "$APP/Contents/Resources"

echo "1/5 Sparkle stub module"
cat > "$OUT/stubs/Sparkle.swift" <<'EOF'
import Foundation
public final class SPUUpdater: NSObject { public func start() throws {} }
public final class SPUStandardUpdaterController: NSObject {
    public let updater = SPUUpdater()
    public init(startingUpdater: Bool, updaterDelegate: AnyObject?, userDriverDelegate: AnyObject?) { super.init() }
}
EOF
swiftc -sdk "$SDK" -target "$TARGET" -parse-as-library -emit-library -static \
    -emit-module -module-name Sparkle -o "$OUT/stubs/libSparkle.a" \
    -emit-module-path "$OUT/stubs/Sparkle.swiftmodule" "$OUT/stubs/Sparkle.swift"

echo "2/5 Compiling Swift sources"
swiftc -sdk "$SDK" -target "$TARGET" -swift-version 5 -O -wmo \
    -parse-as-library -module-name Clicky \
    -enable-upcoming-feature MemberImportVisibility \
    -I "$OUT/stubs" -L "$OUT/stubs" -lSparkle \
    -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
    -o "$APP/Contents/MacOS/Clicky" \
    "$SRC"/*.swift

echo "3/5 Info.plist"
cp "$SRC/Info.plist" "$APP/Contents/Info.plist"
P="$APP/Contents/Info.plist"
plutil -replace LocalVoiceServerDirectory -string "$PROJECT_DIR/tts-server" "$P"
plutil -insert CFBundleExecutable -string Clicky "$P"
plutil -insert CFBundleIdentifier -string "$BUNDLE_ID" "$P"
plutil -insert CFBundleName -string Buddy "$P"
plutil -insert CFBundleDisplayName -string Buddy "$P"
plutil -insert CFBundlePackageType -string APPL "$P"
plutil -insert CFBundleShortVersionString -string 1.0 "$P"
plutil -insert CFBundleVersion -string 1 "$P"
plutil -insert CFBundleInfoDictionaryVersion -string 6.0 "$P"
plutil -insert CFBundleIconFile -string AppIcon "$P"
plutil -insert LSMinimumSystemVersion -string 14.2 "$P"
plutil -insert NSPrincipalClass -string NSApplication "$P"
plutil -insert NSHighResolutionCapable -bool true "$P"

echo "4/5 Resources and icon"
cp "$SRC"/ClickyBoard/* "$APP/Contents/Resources/"
ICONSET="$OUT/AppIcon.iconset"; mkdir -p "$ICONSET"
I="$SRC/Assets.xcassets/AppIcon.appiconset"
cp "$I/16-mac.png" "$ICONSET/icon_16x16.png"
cp "$I/32-mac.png" "$ICONSET/icon_16x16@2x.png"
cp "$I/32-mac.png" "$ICONSET/icon_32x32.png"
cp "$I/64-mac.png" "$ICONSET/icon_32x32@2x.png"
cp "$I/128-mac.png" "$ICONSET/icon_128x128.png"
cp "$I/256-mac.png" "$ICONSET/icon_128x128@2x.png"
cp "$I/256-mac.png" "$ICONSET/icon_256x256.png"
cp "$I/512-mac.png" "$ICONSET/icon_256x256@2x.png"
cp "$I/512-mac.png" "$ICONSET/icon_512x512.png"
cp "$I/1024-mac.png" "$ICONSET/icon_512x512@2x.png"
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

SIGNING_IDENTITY="$(security find-identity -p codesigning | awk '/"Buddy Local Signing"/ {print $2; exit}')"
echo "5/5 Signing (certificate: ${SIGNING_IDENTITY:-none, ad hoc})"
codesign --force --sign "${SIGNING_IDENTITY:--}" --options runtime \
    --entitlements "$SRC/leanring-buddy.entitlements" \
    --identifier "$BUNDLE_ID" "$APP"
codesign --verify --strict "$APP"
echo "Built $APP"

if [[ "${1:-}" == "--install" ]]; then
    mkdir -p "$HOME/Applications"
    rm -rf "$HOME/Applications/Clicky.app"
    cp -R "$APP" "$HOME/Applications/Clicky.app"
    echo "Installed to ~/Applications/Clicky.app"
fi
