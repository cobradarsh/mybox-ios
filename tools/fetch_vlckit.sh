#!/bin/bash
# Downloads the official MobileVLCKit (VideoLAN's CocoaPods build) into Vendor/MobileVLCKit.framework, arm64 only.
set -euo pipefail
cd "$(dirname "$0")/.."
VER="${VLCKIT_VERSION:-3.6.0}"
OUT=Vendor
if [ -d "$OUT/MobileVLCKit.framework" ]; then echo "already there"; exit 0; fi
mkdir -p "$OUT" .vlc
# CocoaPods CDN shards specs by the first three hex digits of md5("MobileVLCKit").
MD5=$(printf '%s' MobileVLCKit | md5 -q 2>/dev/null || printf '%s' MobileVLCKit | md5sum | cut -c1-32)
SPEC="https://cdn.cocoapods.org/Specs/${MD5:0:1}/${MD5:1:1}/${MD5:2:1}/MobileVLCKit/$VER/MobileVLCKit.podspec.json"
echo "spec: $SPEC"
curl -fsSL "$SPEC" -o .vlc/spec.json
URL=$(python3 -c 'import json,sys;print(json.load(open(".vlc/spec.json"))["source"]["http"])')
echo "archive: $URL"
curl -fL --retry 3 "$URL" -o .vlc/vlckit.tar.xz
tar xf .vlc/vlckit.tar.xz -C .vlc
XC=$(find .vlc -maxdepth 4 -name 'MobileVLCKit.xcframework' -type d | head -1)
if [ -n "$XC" ]; then
  echo "xcframework: $XC"; ls "$XC"
  SLICE=$(ls -d "$XC"/ios-arm64* | grep -v simulator | head -1)
  cp -R "$SLICE/MobileVLCKit.framework" "$OUT/"
else
  FW=$(find .vlc -maxdepth 4 -name 'MobileVLCKit.framework' -type d | head -1)
  cp -R "$FW" "$OUT/"
fi
BIN="$OUT/MobileVLCKit.framework/MobileVLCKit"
lipo -info "$BIN"
if lipo -info "$BIN" | grep -q 'Architectures in the fat file'; then
  lipo "$BIN" -thin arm64 -output "$BIN.thin" && mv "$BIN.thin" "$BIN"
fi
file "$BIN"
ls "$OUT/MobileVLCKit.framework" "$OUT/MobileVLCKit.framework/Headers" | head -60
# Swift needs a module map to `import MobileVLCKit`.
if [ ! -f "$OUT/MobileVLCKit.framework/Modules/module.modulemap" ]; then
  mkdir -p "$OUT/MobileVLCKit.framework/Modules"
  cat > "$OUT/MobileVLCKit.framework/Modules/module.modulemap" <<'EOF'
framework module MobileVLCKit {
  umbrella header "MobileVLCKit.h"
  export *
  module * { export * }
}
EOF
fi
cat "$OUT/MobileVLCKit.framework/Modules/module.modulemap"
rm -rf .vlc
