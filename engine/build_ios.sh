#!/bin/bash
# Builds the torrent engine as a static library for iOS arm64: engine/out/libmbengine.a (+ .h).
# Needs Go and Xcode.
set -euo pipefail
cd "$(dirname "$0")"
MIN_IOS="${MIN_IOS:-16.0}"
SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
CLANG="$(xcrun --sdk iphoneos -f clang)"
CLANGXX="$(xcrun --sdk iphoneos -f clang++)"
mkdir -p out
export GOOS=ios GOARCH=arm64 CGO_ENABLED=1
export CC="$CLANG -arch arm64 -isysroot $SDK -miphoneos-version-min=$MIN_IOS"
export CXX="$CLANGXX -arch arm64 -isysroot $SDK -miphoneos-version-min=$MIN_IOS"
export CGO_CFLAGS="-O2 -fno-stack-check"
export CGO_LDFLAGS="-miphoneos-version-min=$MIN_IOS"
go version
go build -buildmode=c-archive -trimpath -ldflags "-s -w" -o out/libmbengine.a .
ls -la out
