#!/bin/bash
# Builds dist/MyNewProton.app and signs it with the local certificate (the same one
# from build to build, so the Keychain keeps trusting the app and the session survives).
#   ./build.sh            release build
#   ./build.sh debug      debug build
set -euo pipefail
cd "$(dirname "$0")"

CONFIG="${1:-release}"
APP="dist/MyNewProton.app"
IDENTITY="TmzVQS Local Signing"

./fetch-sdk.sh

echo "▸ Compilation ($CONFIG)…"
swift build -c "$CONFIG" --product MyNewProton
swift build -c "$CONFIG" --product MyNewProtonFinder
BIN="$(swift build -c "$CONFIG" --show-bin-path)/MyNewProton"
FINDER_BIN="$(swift build -c "$CONFIG" --show-bin-path)/MyNewProtonFinder"

echo "▸ Assemblage…"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/MyNewProton"
strip -x "$APP/Contents/MacOS/MyNewProton" 2>/dev/null || true
cp Resources/AppIcon.icns "$APP/Contents/Resources/"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>                  <string>MyNewProton</string>
    <key>CFBundleDisplayName</key>           <string>MyNewProton</string>
    <key>CFBundleExecutable</key>            <string>MyNewProton</string>
    <key>CFBundleIdentifier</key>            <string>app.mynewproton</string>
    <key>CFBundleVersion</key>               <string>5</string>
    <key>CFBundleShortVersionString</key>    <string>1.1.0</string>
    <key>CFBundlePackageType</key>           <string>APPL</string>
    <key>CFBundleIconFile</key>              <string>AppIcon</string>
    <key>CFBundleDevelopmentRegion</key>     <string>fr</string>
    <key>LSMinimumSystemVersion</key>        <string>14.0</string>
    <key>LSApplicationCategoryType</key>     <string>public.app-category.productivity</string>
    <key>NSHighResolutionCapable</key>       <true/>
    <key>NSHumanReadableCopyright</key>      <string>Application tierce, non officielle, non prise en charge par Proton.</string>
    <key>NSFaceIDUsageDescription</key>      <string>Touch ID déverrouille MyNewProton.</string>
</dict>
</plist>
PLIST

echo "▸ Extension Finder…"
APPEX="$APP/Contents/PlugIns/MyNewProtonFinder.appex"
mkdir -p "$APPEX/Contents/MacOS"
cp "$FINDER_BIN" "$APPEX/Contents/MacOS/MyNewProtonFinder"
strip -x "$APPEX/Contents/MacOS/MyNewProtonFinder" 2>/dev/null || true
SHORT="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
BUILDNUM="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP/Contents/Info.plist")"
cat > "$APPEX/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>                  <string>MyNewProton</string>
    <key>CFBundleDisplayName</key>           <string>MyNewProton</string>
    <key>CFBundleIdentifier</key>            <string>app.mynewproton.finder</string>
    <key>CFBundleExecutable</key>            <string>MyNewProtonFinder</string>
    <key>CFBundlePackageType</key>           <string>XPC!</string>
    <key>CFBundleShortVersionString</key>    <string>$SHORT</string>
    <key>CFBundleVersion</key>               <string>$BUILDNUM</string>
    <key>LSMinimumSystemVersion</key>        <string>14.0</string>
    <key>NSExtension</key>
    <dict>
        <key>NSExtensionPointIdentifier</key>                 <string>com.apple.fileprovider-nonui</string>
        <key>NSExtensionPrincipalClass</key>                  <string>MyNewProtonFinder.FileProviderExtension</string>
        <key>NSExtensionFileProviderSupportsEnumeration</key> <true/>
        <key>NSExtensionFileProviderDocumentGroup</key>       <string>TmzVQS.app.mynewproton</string>
    </dict>
</dict>
</plist>
PLIST

echo "▸ Signature…"
if security find-identity -p codesigning | grep -q "$IDENTITY"; then
    codesign --force --options runtime --timestamp=none -s "$IDENTITY" -i app.mynewproton.finder \
        --entitlements Resources/Finder.entitlements "$APPEX"
    codesign --force --options runtime --timestamp=none -s "$IDENTITY" -i app.mynewproton "$APP"
else
    echo "  (certificat « $IDENTITY » absent : signature ad hoc — le Trousseau redemandera l'accès)"
    codesign --force -s - -i app.mynewproton.finder --entitlements Resources/Finder.entitlements "$APPEX"
    codesign --force -s - -i app.mynewproton "$APP"
fi
codesign --verify --strict --deep "$APP"
du -sh "$APP" | sed 's/^/  /'
echo "✓ $APP"
