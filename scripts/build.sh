#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_DIR="${BUILD_DIR:-$ROOT/build}"
APP="$BUILD_DIR/Just Aloud.app"
CONTENTS="$APP/Contents"
MACOS="$CONTENTS/MacOS"
RESOURCES="$CONTENTS/Resources"
. "$ROOT/scripts/version.sh"
VERSION="${VERSION:-$JUST_ALOUD_RELEASE_VERSION}"
BUILD_NUMBER="${BUILD_NUMBER:-$JUST_ALOUD_RELEASE_BUILD}"
SWIFT_CACHE="${SWIFT_CACHE:-$BUILD_DIR/swift-module-cache}"

case "$APP" in
    ""|"/"|"$HOME"|"$ROOT") printf 'Refusing unsafe build target: %s\n' "$APP" >&2; exit 1 ;;
esac
if [ -d "$APP" ]; then
    /bin/rm -rf "$APP"
fi
mkdir -p "$MACOS" "$RESOURCES" "$SWIFT_CACHE"
SPARKLE=$("$ROOT/scripts/sparkle.sh" "${SPARKLE_CACHE:-$BUILD_DIR/sparkle}")
for arch in arm64 x86_64; do
    xcrun swiftc -target "$arch-apple-macos13.0" -module-cache-path "$SWIFT_CACHE" "${SWIFT_OPTIMIZATION:--Osize}" \
        -F "$SPARKLE" -framework Sparkle -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
        "$ROOT/JustAloud.swift" -o "$BUILD_DIR/JustAloud-$arch"
    xcrun swiftc -target "$arch-apple-macos13.0" -module-cache-path "$SWIFT_CACHE" "${SWIFT_OPTIMIZATION:--O}" \
        "$ROOT/just-aloud-audio.swift" -o "$BUILD_DIR/just-aloud-audio-$arch"
done
xcrun lipo -create "$BUILD_DIR/JustAloud-arm64" "$BUILD_DIR/JustAloud-x86_64" -output "$MACOS/JustAloud"
xcrun lipo -create "$BUILD_DIR/just-aloud-audio-arm64" "$BUILD_DIR/just-aloud-audio-x86_64" -output "$RESOURCES/just-aloud-audio"

mkdir -p "$CONTENTS/Frameworks"
ditto --norsrc --noextattr "$SPARKLE/Sparkle.framework" "$CONTENTS/Frameworks/Sparkle.framework"
SPARKLE_FRAMEWORK="$CONTENTS/Frameworks/Sparkle.framework"
rm -rf "$SPARKLE_FRAMEWORK/Versions/B/XPCServices" "$SPARKLE_FRAMEWORK/XPCServices"
cp "$SPARKLE/LICENSE" "$RESOURCES/Sparkle-LICENSE.txt"

cp "$ROOT/just-aloud.sh" "$RESOURCES/just-aloud"
cp "$ROOT/speech-backend.sh" "$RESOURCES/speech-backend.sh"
cp "$ROOT/normalize.py" "$RESOURCES/just-aloud-normalize.py"
cp "$ROOT/tts_server.py" "$RESOURCES/just-aloud-tts-server.py"
cp "$ROOT/install-local.sh" "$RESOURCES/just-aloud-install-local"
cp "$ROOT/uninstall.command" "$RESOURCES/uninstall.command"
mkdir -p "$RESOURCES/Provider_Kit/example"
cp "$ROOT/Provider_Kit/README.md" "$ROOT/Provider_Kit/AGENT_PROMPT.txt" "$RESOURCES/Provider_Kit/"
cp "$ROOT/Provider_Kit/example/name.txt" "$ROOT/Provider_Kit/example/synthesize" "$RESOURCES/Provider_Kit/example/"
cp "$ROOT/Assets.xcassets/MenuBarIcon.imageset/menu-bar-template.svg" "$RESOURCES/menu-bar-template.svg"
# Reuse the shipped icon artwork for the welcome window’s own color scheme.
sips -Z 192 "$ROOT/Design/Icon/Previews/icon-composer-Default.png" --out "$RESOURCES/WelcomeIconLight.png" >/dev/null
sips -Z 192 "$ROOT/Design/Icon/Previews/icon-composer-Dark.png" --out "$RESOURCES/WelcomeIconDark.png" >/dev/null
for file in LICENSE ATTRIBUTION.md LICENSING.md BRAND.md THIRD_PARTY_NOTICES.md CHANGES.md; do
    cp "$ROOT/$file" "$RESOURCES/$file"
done
chmod 755 "$MACOS/JustAloud" "$RESOURCES/just-aloud" "$RESOURCES/just-aloud-audio" \
    "$RESOURCES/just-aloud-install-local" "$RESOURCES/uninstall.command"

cat > "$CONTENTS/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleDisplayName</key><string>Just Aloud</string>
  <key>CFBundleExecutable</key><string>JustAloud</string>
  <key>CFBundleIconFile</key><string>JustAloud</string>
  <key>CFBundleIconName</key><string>JustAloud</string>
  <key>CFBundleIdentifier</key><string>space.exlumina.justaloud</string>
  <key>CFBundleName</key><string>Just Aloud</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD_NUMBER</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
  <key>SUFeedURL</key><string>https://raw.githubusercontent.com/Kian-hdr/just-aloud/main/appcast.xml</string>
  <key>SUPublicEDKey</key><string>tAdS0AizA7tcWYVpRJOI0MGAznDvnFkZUX7rx1Q3ThM=</string>
  <key>SUEnableAutomaticChecks</key><true/>
  <key>SUAutomaticallyUpdate</key><false/>
  <key>SUAllowsAutomaticUpdates</key><false/>
  <key>SUVerifyUpdateBeforeExtraction</key><true/>
  <key>SURequireSignedFeed</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSHumanReadableCopyright</key><string>© 2026 Kian Konrad. Just Aloud brand artwork reserved.</string>
</dict></plist>
PLIST

# Compile the Icon Composer document into an appearance-aware Assets.car. The
# same command also generates the .icns fallback used on older macOS releases.
ICON_PARTIAL="$BUILD_DIR/icon-partial.plist"
xcrun actool \
    --compile "$RESOURCES" \
    --platform macosx \
    --minimum-deployment-target 13.0 \
    --app-icon JustAloud \
    --output-partial-info-plist "$ICON_PARTIAL" \
    "$ROOT/Design/Icon/JustAloud.icon" >/dev/null
/usr/libexec/PlistBuddy -c 'Set :CFBundleIconFile JustAloud' "$CONTENTS/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleIconName JustAloud' "$CONTENTS/Info.plist"

plutil -lint "$CONTENTS/Info.plist"
# Cloud-backed source folders can attach Finder/File Provider metadata to copied
# build products. Strip only the generated bundle before Developer ID signing.
xattr -cr "$APP"
printf 'Built %s\n' "$APP"
