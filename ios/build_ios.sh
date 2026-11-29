#!/bin/bash
# Builds libmcmetal.dylib for iOS (arm64) and repacks it into the mod jar.
set -euo pipefail
cd "$(dirname "$0")/.."
SRC=metal/src/main/native
OUT=build-ios
mkdir -p "$OUT/natives"
SDK=$(xcrun --sdk iphoneos --show-sdk-path)
xcrun --sdk iphoneos clang -fno-objc-arc -O2 -Wall -Wno-error \
  -arch arm64 -isysroot "$SDK" -miphoneos-version-min=16.0 \
  -dynamiclib -install_name @rpath/libmcmetal.dylib \
  -framework UIKit -framework CoreGraphics -framework CoreVideo -framework Foundation -framework Metal -framework QuartzCore \
  -o "$OUT/natives/libmcmetal.dylib" \
  $SRC/mcmetal.m $SRC/mclod.m $SRC/lodseam.m $SRC/lodmesh.c $SRC/lodnoise.c $SRC/rec.m $SRC/mcown.m $SRC/mccap.m \
  $SRC/mcshade.m $SRC/mcshadow.m $SRC/mcwater.m $SRC/mcvl.m $SRC/mctaa.m $SRC/mcdynlight.m $SRC/mcxdr.m $SRC/mcclouds.m $SRC/mccompile.m
file "$OUT/natives/libmcmetal.dylib"
vtool -show-build "$OUT/natives/libmcmetal.dylib" || true
# repack: the same jar with the iOS dylib in place of the macOS one
cp base/metal-shaders-2.0.1-alpha.jar "$OUT/metal-shaders-2.0.1-alpha-ios.jar"
(cd "$OUT" && zip -u metal-shaders-2.0.1-alpha-ios.jar natives/libmcmetal.dylib)
