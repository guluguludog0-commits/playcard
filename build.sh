#!/bin/zsh
# Builds PlayCard.app with only the Xcode Command Line Tools (no Xcode, no cmake).
#
#   ./build.sh             build build/PlayCard.app (signed with a local certificate)
#   ./build.sh --install   build, copy to /Applications and (re)start it
#   ./build.sh --release   universal, ad-hoc signed build + zip for GitHub Releases
set -euo pipefail
cd "${0:A:h}"

VERSION=1.0.0
ROOT=$PWD
ADAPTER=$ROOT/vendor/mediaremote-adapter
OUT=$ROOT/build
APP=$OUT/PlayCard.app
MODE=${1:-}

if [[ ! -d $ADAPTER ]]; then
  git clone -q --depth 1 --branch v0.9.1 https://github.com/ungive/mediaremote-adapter.git "$ADAPTER"
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

# 1. MediaRemoteAdapter.framework (loaded by /usr/bin/perl, see README)
FW=$APP/Contents/Resources/MediaRemoteAdapter.framework
mkdir -p "$FW/Versions/A/Resources"
( cd "$ADAPTER" && clang -arch arm64 -arch x86_64 -mmacosx-version-min=14.0 \
    -dynamiclib -fobjc-arc -fvisibility=default -O2 \
    -Iinclude -Isrc src/adapter/*.m src/private/MediaRemote.m src/utility/*.m \
    -framework Foundation -framework AppKit -framework UniformTypeIdentifiers \
    -install_name @rpath/MediaRemoteAdapter.framework/Versions/A/MediaRemoteAdapter \
    -o "$FW/Versions/A/MediaRemoteAdapter" )
ln -sfh A "$FW/Versions/Current"
ln -sfh Versions/Current/MediaRemoteAdapter "$FW/MediaRemoteAdapter"
ln -sfh Versions/Current/Resources "$FW/Resources"
cat > "$FW/Versions/A/Resources/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>MediaRemoteAdapter</string>
<key>CFBundleIdentifier</key><string>com.vandenbe.MediaRemoteAdapter</string>
<key>CFBundlePackageType</key><string>FMWK</string>
<key>CFBundleShortVersionString</key><string>0.9.1</string>
<key>CFBundleVersion</key><string>0.9.1</string>
</dict></plist>
EOF
cp "$ADAPTER/bin/mediaremote-adapter.pl" "$APP/Contents/Resources/"
cp "$ADAPTER/LICENSE" "$APP/Contents/Resources/mediaremote-adapter-LICENSE.txt"
cp "$ROOT/LICENSE" "$APP/Contents/Resources/LICENSE.txt"

# 2. The app (universal: Apple silicon + Intel)
for arch in arm64 x86_64; do
  swiftc -O -target $arch-apple-macos14.0 -o "$OUT/PlayCard-$arch" src/main.swift
done
lipo -create "$OUT/PlayCard-arm64" "$OUT/PlayCard-x86_64" -output "$APP/Contents/MacOS/PlayCard"
rm -f "$OUT/PlayCard-arm64" "$OUT/PlayCard-x86_64"

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>PlayCard</string>
<key>CFBundleDisplayName</key><string>PlayCard</string>
<key>CFBundleExecutable</key><string>PlayCard</string>
<key>CFBundleIdentifier</key><string>local.playcard.desktop</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$VERSION</string>
<key>CFBundleVersion</key><string>$VERSION</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSUIElement</key><true/>
<key>NSHighResolutionCapable</key><true/>
<key>NSHumanReadableCopyright</key><string>MIT License</string>
</dict></plist>
EOF

# 3. Signing. macOS ties the Accessibility permission to the app's signature; an ad-hoc
# signature changes on every build, so local builds use a self-signed certificate kept
# in signing/ (created on first build, never committed). Releases are ad-hoc signed.
KC=$ROOT/signing/playcard.keychain-db
if [[ $MODE != --release && ! -f $KC ]]; then
  "$ROOT/scripts/create-signing-cert.sh" || true
fi
if [[ $MODE != --release && -f $KC ]] && security unlock-keychain -p playcard "$KC" 2>/dev/null; then
  codesign --force --deep --keychain "$KC" -s "PlayCard Local Signing" "$APP"
else
  codesign --force --deep --sign - "$APP"
fi
echo "Built $APP ($(lipo -archs "$APP/Contents/MacOS/PlayCard"))"

case $MODE in
  --release)
    ZIP=$OUT/PlayCard-$VERSION-universal.zip
    rm -f "$ZIP"
    ditto -c -k --keepParent "$APP" "$ZIP"
    shasum -a 256 "$ZIP" | tee "$ZIP.sha256"
    ;;
  --install)
    osascript -e 'tell application id "local.playcard.desktop" to quit' 2>/dev/null || true
    sleep 1
    rm -rf /Applications/PlayCard.app
    ditto "$APP" /Applications/PlayCard.app
    open /Applications/PlayCard.app
    echo "Installed and started /Applications/PlayCard.app"
    ;;
esac
