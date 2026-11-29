#!/usr/bin/env bash
# Builds libmcmetal.dylib for iOS (arm64) from the upstream sources and
# repacks the mod jar with it.  Runs on a macOS runner (Codemagic).
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
cd "$HERE"

REPO_URL="${REPO_URL:-https://github.com/GaelQuinta/minecraft-metal-shaders.git}"
REPO_REF="${REPO_REF:-}"
INPUT_JAR="${INPUT_JAR:-metal-shaders-2_0_1-alpha.jar}"
JAR_URL="${JAR_URL:-}"
MIN_IOS="${MIN_IOS:-18.0}"

WORK="$HERE/work"
DIST="$HERE/dist"
rm -rf "$WORK" "$DIST"
mkdir -p "$WORK/obj" "$DIST"

echo "== 1. Input jar"
if [ ! -f "$INPUT_JAR" ]; then
  if [ -n "$JAR_URL" ]; then
    curl -fL "$JAR_URL" -o "$INPUT_JAR"
  else
    echo "ERROR: $INPUT_JAR not found. Commit the jar next to codemagic.yaml or set JAR_URL." >&2
    exit 1
  fi
fi
unzip -p "$INPUT_JAR" natives/libmcmetal.dylib > "$WORK/original_macos.dylib"
echo "original dylib: $(wc -c < "$WORK/original_macos.dylib") bytes"

echo "== 2. Clone sources"
if [ -n "$REPO_REF" ]; then
  git clone --depth 1 --branch "$REPO_REF" "$REPO_URL" "$WORK/repo"
else
  git clone --depth 1 "$REPO_URL" "$WORK/repo"
fi

echo "== 3. Locate native sources"
MATCH="$(grep -rlE 'CVDisplayLink|NSScreen|NSView' "$WORK/repo" \
  --include='*.m' --include='*.mm' --include='*.c' --include='*.cpp' --include='*.cc' --include='*.h' \
  2>/dev/null | head -1 || true)"
if [ -z "$MATCH" ]; then
  echo "ERROR: could not find the native sources (no file mentions CVDisplayLink/NSScreen/NSView)." >&2
  echo "Directories containing Objective-C sources:" >&2
  find "$WORK/repo" \( -name '*.m' -o -name '*.mm' \) -exec dirname {} \; | sort -u >&2 || true
  exit 1
fi
NATIVE_DIR="${NATIVE_DIR:-$(dirname "$MATCH")}"
echo "native dir: $NATIVE_DIR"

# Work on a copy so the clone stays pristine
cp -R "$NATIVE_DIR" "$WORK/native"
NATIVE="$WORK/native"

echo "== 4. Strip macOS-only imports in the copy"
find "$NATIVE" \( -name '*.m' -o -name '*.mm' -o -name '*.h' -o -name '*.c' -o -name '*.cpp' \) -print0 |
  xargs -0 sed -i '' -E \
    -e 's@^[[:space:]]*#[[:space:]]*(import|include)[[:space:]]*<AppKit/[^>]*>.*$@// (iOS) AppKit import removed@' \
    -e 's@^[[:space:]]*#[[:space:]]*(import|include)[[:space:]]*<Cocoa/[^>]*>.*$@// (iOS) Cocoa import removed@' \
    -e 's@^[[:space:]]*#[[:space:]]*(import|include)[[:space:]]*<CoreVideo/CVDisplayLink.h>.*$@// (iOS) CVDisplayLink import removed@'

echo "== 5. Compile"
SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
CC="$(xcrun --sdk iphoneos --find clang)"
CXX="$(xcrun --sdk iphoneos --find clang++)"
COMMON=(-arch arm64 -isysroot "$SDK" -miphoneos-version-min="$MIN_IOS" -fobjc-arc -O2 -g0 -fPIC
        -Wno-deprecated-declarations -Wno-unguarded-availability-new -Wno-error
        -include "$HERE/ios_compat.h" -I"$HERE" -I"$NATIVE")
while IFS= read -r d; do COMMON+=("-I$d"); done < <(find "$NATIVE" -name '*.h' -exec dirname {} \; | sort -u)

OBJS=()
compile_one() {
  local src="$1" out="$WORK/obj/$(echo "$1" | md5 -q).o"
  case "$src" in
    *.m)        "$CC"  "${COMMON[@]}" -std=gnu17 -c "$src" -o "$out" ;;
    *.mm|*.cpp|*.cc) "$CXX" "${COMMON[@]}" -std=gnu++20 -c "$src" -o "$out" ;;
    *.c)        "$CC"  "${COMMON[@]}" -std=gnu17 -c "$src" -o "$out" ;;
  esac
  OBJS+=("$out")
}
while IFS= read -r f; do
  echo "  cc $f"
  compile_one "$f"
done < <(find "$NATIVE" \( -name '*.m' -o -name '*.mm' -o -name '*.c' -o -name '*.cpp' -o -name '*.cc' \) \
          -not -ipath '*/test*' -not -ipath '*/example*' | sort)

echo "  cc ios_compat.m"
compile_one "$HERE/ios_compat.m"

echo "== 6. Link"
OUT="$DIST/libmcmetal.dylib"
"$CXX" -arch arm64 -isysroot "$SDK" -miphoneos-version-min="$MIN_IOS" -dynamiclib \
  -install_name @rpath/libmcmetal.dylib "${OBJS[@]}" -o "$OUT" \
  -framework Foundation -framework UIKit -framework Metal -framework QuartzCore \
  -framework CoreVideo -framework CoreGraphics -framework CoreFoundation \
  -framework CoreMedia -framework VideoToolbox
codesign --force --sign - "$OUT"

echo "== 7. Validate"
otool -l "$OUT" | grep -A5 LC_BUILD_VERSION || true
if ! otool -l "$OUT" | grep -A2 LC_BUILD_VERSION | grep -q 'platform IOS$'; then
  echo "ERROR: dylib is not built for the iOS platform" >&2; exit 1
fi
if otool -L "$OUT" | grep -qE 'AppKit|Cocoa'; then
  echo "ERROR: dylib still links AppKit" >&2; exit 1
fi
if nm -u "$OUT" | grep -q 'CVDisplayLink'; then
  echo "ERROR: dylib still imports CVDisplayLink" >&2; exit 1
fi
# Every symbol exported by the macOS build must also be exported here
nm -gU "$WORK/original_macos.dylib" | awk '{print $3}' | sort -u > "$WORK/old.syms"
nm -gU "$OUT"                       | awk '{print $3}' | sort -u > "$WORK/new.syms"
MISSING="$(comm -23 "$WORK/old.syms" "$WORK/new.syms" || true)"
if [ -n "$MISSING" ]; then
  echo "ERROR: exports missing compared to the macOS build:" >&2
  echo "$MISSING" >&2
  exit 1
fi
echo "exports OK ($(wc -l < "$WORK/new.syms" | tr -d ' ') symbols)"

echo "== 8. Repack jar"
OUT_JAR="$DIST/$(basename "$INPUT_JAR" .jar)-ios.jar"
python3 - "$INPUT_JAR" "$OUT" "$OUT_JAR" <<'PY'
import sys, zipfile
src, dylib, dst = sys.argv[1:4]
new = open(dylib, 'rb').read()
zi = zipfile.ZipFile(src)
zo = zipfile.ZipFile(dst, 'w', zipfile.ZIP_DEFLATED)
for it in zi.infolist():
    data = new if it.filename == 'natives/libmcmetal.dylib' else zi.read(it.filename)
    zo.writestr(it, data)
zo.close()
print("wrote", dst)
PY
ls -la "$DIST"
echo "DONE"
