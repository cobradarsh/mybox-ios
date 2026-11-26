#!/bin/bash
# Builds MyBox.ipa: the SwiftUI app (iOS 16.0+), the Go torrent engine and VideoLAN's MobileVLCKit,
# ad-hoc signed with the TrollStore entitlements. Needs Xcode; no project file.
# Run engine/build_ios.sh and tools/fetch_vlckit.sh first.
set -euo pipefail
cd "$(dirname "$0")"

OUT=build
APP="$OUT/Payload/MyBox.app"
MIN_IOS=16.0
rm -rf "$OUT"
mkdir -p "$APP/Frameworks"
[ -f engine/out/libmbengine.a ] || { echo "engine/out/libmbengine.a missing: run engine/build_ios.sh"; exit 1; }
[ -d Vendor/MobileVLCKit.framework ] || { echo "Vendor/MobileVLCKit.framework missing: run tools/fetch_vlckit.sh"; exit 1; }

SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
echo "== swift $(xcrun --sdk iphoneos swiftc --version 2>&1 | head -1)"
xcrun --sdk iphoneos swiftc \
    -target arm64-apple-ios$MIN_IOS -sdk "$SDK" \
    -swift-version 5 -O -wmo -parse-as-library \
    -module-name MyBox \
    -import-objc-header App/Bridging.h \
    -F Vendor -framework MobileVLCKit \
    -L engine/out -lmbengine -lresolv -lc++ \
    -framework Security -framework CoreFoundation -framework SystemConfiguration \
    -Xlinker -rpath -Xlinker @executable_path/Frameworks \
    -Xlinker -dead_strip \
    App/*.swift \
    -o "$APP/MyBox" 2>&1 | grep -v "^ld: warning: .*was built for newer iOS version" || true
[ -f "$APP/MyBox" ] || { echo "swiftc failed"; exit 1; }

echo "== MobileVLCKit"
cp -R Vendor/MobileVLCKit.framework "$APP/Frameworks/"
rm -rf "$APP/Frameworks/MobileVLCKit.framework/Headers" "$APP/Frameworks/MobileVLCKit.framework/Modules" \
       "$APP/Frameworks/MobileVLCKit.framework/PrivateHeaders"

echo "== asset catalog"
xcrun actool App/Assets.xcassets --compile "$APP" --platform iphoneos \
    --minimum-deployment-target "$MIN_IOS" --target-device iphone \
    --app-icon AppIcon --output-partial-info-plist "$OUT/assets-info.plist" \
    --errors --warnings --output-format human-readable-text

echo "== Info.plist"
cp App/Info.plist "$APP/Info.plist"
/usr/libexec/PlistBuddy -c "Merge $OUT/assets-info.plist" "$APP/Info.plist"
plutil -lint "$APP/Info.plist"
plutil -convert binary1 "$APP/Info.plist"
printf 'APPL????' > "$APP/PkgInfo"

echo "== sign (framework first, then the app with the TrollStore entitlements)"
codesign --force --sign - --timestamp=none "$APP/Frameworks/MobileVLCKit.framework"
codesign --force --sign - --timestamp=none --generate-entitlement-der --entitlements App/app.entitlements "$APP"

echo "== package"
(cd "$OUT" && zip -qry MyBox.ipa Payload)
ls -la "$OUT"
