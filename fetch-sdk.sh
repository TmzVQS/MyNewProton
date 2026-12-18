#!/bin/bash
# Fetches the Proton Drive SDK for Swift into Vendor/ and adapts its package so
# that `swift build` can use it from the command line.
#
# The "-rust" flavour is used on purpose: it embeds Proton's OpenPGP library
# (proton-crypto-ffi), which MyNewProton also calls to unlock the account keys.
#
# The upstream package resolves its static libraries through Xcode's BUILD_DIR
# and pulls a SwiftLint plugin; here the binary target points at the downloaded
# xcframework, the linker paths are absolute and the lint plugin is dropped.
# Our own extensions to the SDK (Sources/MyNewProtonExtensions.swift) are copied
# in so they can reach its internal request plumbing.
set -euo pipefail
cd "$(dirname "$0")"

VERSION="0.35.0-rust"
CHECKSUM="2b3dfc27981708965ffaa1521d18ad7a9e88bc6340f57728de8681d33be5e52f"
DEST="Vendor/sdk-swift"
STAMP="$DEST/.mynewproton-version"

if [ -f "$STAMP" ] && [ "$(cat "$STAMP")" = "$VERSION" ] && [ -d "$DEST/CProtonDriveSDK.xcframework" ]; then
    cp SDKExtensions/*.swift "$DEST/Sources/"
    exit 0
fi

echo "▸ SDK Proton Drive ${VERSION}…"
rm -rf "$DEST"
mkdir -p Vendor
git clone -q --depth 1 --branch "$VERSION" https://github.com/ProtonDriveApps/sdk-swift.git "$DEST"
rm -rf "$DEST/.git"

ZIP="Vendor/CProtonDriveSDK-$VERSION.zip"
if [ ! -f "$ZIP" ]; then
    curl -fL --progress-bar -o "$ZIP.part" \
        "https://github.com/ProtonDriveApps/sdk-swift/releases/download/$VERSION/CProtonDriveSDK.xcframework.zip"
    mv "$ZIP.part" "$ZIP"
fi
ACTUAL="$(shasum -a 256 "$ZIP" | cut -d' ' -f1)"
[ "$ACTUAL" = "$CHECKSUM" ] || { echo "✗ Somme de contrôle inattendue pour $ZIP"; rm -f "$ZIP"; exit 1; }
unzip -q -o "$ZIP" -d "$DEST"
# Only the macOS slice is used: drop the iOS ones (≈ 600 Mo).
rm -rf "$DEST/CProtonDriveSDK.xcframework/ios-"*
# The zip was checked above; the xcframework's own signature covers the removed
# slices, so it is dropped (SwiftPM would refuse the trimmed bundle otherwise).
rm -rf "$DEST/CProtonDriveSDK.xcframework/_CodeSignature"
/usr/libexec/PlistBuddy -c "Print :AvailableLibraries" "$DEST/CProtonDriveSDK.xcframework/Info.plist" >/dev/null

python3 -I - "$DEST/Package.swift" <<'PY'
import re, sys
path = sys.argv[1]
s = open(path).read()
s = re.sub(r'\.binaryTarget\(\s*name: "CProtonDriveSDK",\s*url: "[^"]*",\s*checksum: "[^"]*"\s*\)',
           '.binaryTarget(name: "CProtonDriveSDK", path: "CProtonDriveSDK.xcframework")', s)
s = re.sub(r'\s*\.package\(url: "https://github.com/SimplyDanny/SwiftLintPlugins"[^)]*\),', '', s)
s = re.sub(r'\s*plugins: \[[^\]]*\],?', '', s)
s = s.replace('"-L${BUILD_DIR}/../../SourcePackages/checkouts/sdk-swift/Resources",', '"-L" + sdkResources,')
s = s.replace('"-L${BUILD_DIR}/../../../../../SourcePackages/checkouts/sdk-swift/Resources",', '')
s = s.replace('import PackageDescription',
              'import PackageDescription\nimport Foundation\n\nlet sdkResources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Resources").path')
# The testing toolkit is iOS-only and not needed.
s = re.sub(r'\s*\.library\(\s*name: "ProtonDriveSDKTestingToolkit",\s*targets: \["ProtonDriveSDKTestingToolkit"\]\s*\),', '', s)
s = re.sub(r',\s*\.target\(\s*name: "ProtonDriveSDKTestingToolkit".*?\n        \)', '', s, flags=re.S)
open(path, "w").write(s)
PY
grep -q 'path: "CProtonDriveSDK.xcframework"' "$DEST/Package.swift" || { echo "✗ Package.swift du SDK non adapté"; exit 1; }
grep -q 'SwiftLint' "$DEST/Package.swift" && { echo "✗ SwiftLint encore présent dans Package.swift"; exit 1; }

cp SDKExtensions/*.swift "$DEST/Sources/"
echo "$VERSION" > "$STAMP"
echo "✓ SDK prêt dans $DEST"
