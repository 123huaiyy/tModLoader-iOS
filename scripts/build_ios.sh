#!/usr/bin/env bash
# Builds the tModLoader-iOS shell IPA (arm64, Mono 9 Interpreter + optional StikJIT)
# and exports TMLMono-dotnet-base.zip (BCL + TMLMono managed assemblies + TMLMono.Patcher).
# Copyrighted game content & tModLoader binaries are intentionally excluded and injected locally.
#
# Usage: scripts/build_ios.sh <mono-ios-dir> <harmony-out-dir> <deps-ios-dir> <out-dir>
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MONO_IOS="$(cd "$1" && pwd)"
HARMONY_DIR="$(cd "$2" && pwd)"
DEPS_DIR="$(cd "$3" && pwd)"
OUT_DIR="$(mkdir -p "$4" && cd "$4" && pwd)"

NET_VER="${NET_VERSION:-9.0.22}"
MIN_IOS="${MIN_IOS:-16.0}"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
CLANG="$(xcrun --sdk iphoneos -f clang)"
SWIFTC="$(xcrun --sdk iphoneos -f swiftc)"
SWIFT_TOOLCHAIN_LIB="$(dirname "$SWIFTC")/../lib/swift/iphoneos"

echo "::group::Download Microsoft.NETCore.App.Runtime.Mono.ios-arm64 $NET_VER"
NUPKG="$WORK/mono-ios-runtime.nupkg"
curl -fsSL --retry 5 -o "$NUPKG" \
    "https://api.nuget.org/v3-flatcontainer/microsoft.netcore.app.runtime.mono.ios-arm64/${NET_VER}/microsoft.netcore.app.runtime.mono.ios-arm64.${NET_VER}.nupkg"
mkdir -p "$WORK/rtpack"
unzip -q "$NUPKG" -d "$WORK/rtpack"
RTPACK_IOS="$WORK/rtpack/runtimes/ios-arm64"
RTPACK_NATIVE="$RTPACK_IOS/native"
RTPACK_LIB="$RTPACK_IOS/lib/net9.0"
MONO_INC="$RTPACK_NATIVE/include/mono-2.0"
[ -d "$MONO_INC" ] || MONO_INC="$RTPACK_NATIVE/include"
echo "::endgroup::"

echo "::group::Prepare managed assemblies & patcher"
DOTNET_STAGE="$WORK/dotnet"
mkdir -p "$DOTNET_STAGE"
cp "$RTPACK_LIB/"*.dll "$DOTNET_STAGE/"
if [ -f "$RTPACK_NATIVE/System.Private.CoreLib.dll" ]; then
    cp "$RTPACK_NATIVE/System.Private.CoreLib.dll" "$DOTNET_STAGE/System.Private.CoreLib.dll"
fi
if [ -f "$RTPACK_NATIVE/icudt.dat" ]; then
    cp "$RTPACK_NATIVE/icudt.dat" "$DOTNET_STAGE/icudt.dat"
fi

dotnet build "$ROOT/managed/TMLMono.GameFixes/TMLMono.GameFixes.csproj" -c Release -o "$WORK/fixes-out" --nologo
dotnet publish "$ROOT/managed/TMLMono.GameFixes/TMLMono.GameFixes.csproj" -c Release -o "$WORK/fixes-pub" --nologo
dotnet build "$ROOT/managed/TMLMono.Bootstrap/TMLMono.Bootstrap.csproj" -c Release -o "$WORK/boot-out" --nologo
dotnet publish "$ROOT/managed/TMLMono.Patcher/TMLMono.Patcher.csproj" -c Release -o "$WORK/patcher-out" --nologo

for f in TMLMono.GameFixes.dll Mono.Cecil.dll Mono.Cecil.Rocks.dll Mono.Cecil.Mdb.dll Mono.Cecil.Pdb.dll \
         MonoMod.Core.dll MonoMod.Utils.dll MonoMod.Backports.dll MonoMod.ILHelpers.dll; do
    [ -f "$WORK/fixes-out/$f" ] && cp "$WORK/fixes-out/$f" "$DOTNET_STAGE/$f"
done
cp "$WORK/boot-out/TMLMono.Bootstrap.dll" "$DOTNET_STAGE/TMLMono.Bootstrap.dll"
cp "$HARMONY_DIR/0Harmony.dll" "$DOTNET_STAGE/0Harmony.dll"
cp "$HARMONY_DIR/StS2Mono.Harmony.dll" "$DOTNET_STAGE/StS2Mono.Harmony.dll"
echo "::endgroup::"

echo "::group::AOT-compile System.Private.CoreLib.dll for ios-arm64"
AOT_CROSS="$MONO_IOS/cross/mono-aot-cross"
chmod +x "$AOT_CROSS" 2>/dev/null || true
xattr -cr "$AOT_CROSS" 2>/dev/null || true

if ! "$AOT_CROSS" --version >/dev/null 2>&1; then
    echo "Host $(uname -m) cannot run $AOT_CROSS directly; fetching NuGet osx-x64 -> ios-arm64 cross compiler ($NET_VER)..."
    AOT_NUPKG="$WORK/mono-aot-cross.nupkg"
    curl -fsSL --retry 5 -o "$AOT_NUPKG" \
        "https://api.nuget.org/v3-flatcontainer/microsoft.netcore.app.runtime.aot.osx-x64.cross.ios-arm64/${NET_VER}/microsoft.netcore.app.runtime.aot.osx-x64.cross.ios-arm64.${NET_VER}.nupkg"
    mkdir -p "$WORK/aotpack"
    unzip -q "$AOT_NUPKG" -d "$WORK/aotpack"
    AOT_CROSS="$(find "$WORK/aotpack" -name 'mono-aot-cross' -type f | head -n 1)"
    chmod +x "$AOT_CROSS"
    xattr -cr "$AOT_CROSS" 2>/dev/null || true
fi

CORE_AOT_ARGS="static,asmonly,direct-icalls,full,interp,mtriple=arm64-ios"
CORE_AOT_ARGS+=",ntrampolines=16384,nrgctx-trampolines=16384,nimt-trampolines=2048"
CORE_AOT_ARGS+=",ngsharedvt-trampolines=16384,nftnptr-arg-trampolines=8192,nunbox-arbitrary-trampolines=4096"
CORE_AOT_ARGS+=",outfile=$WORK/System.Private.CoreLib.s"

MONO_PATH="$DOTNET_STAGE" "$AOT_CROSS" --aot="$CORE_AOT_ARGS" "$DOTNET_STAGE/System.Private.CoreLib.dll"
"$CLANG" -isysroot "$SDK" -arch arm64 -miphoneos-version-min="$MIN_IOS" -O2 \
    -c "$WORK/System.Private.CoreLib.s" -o "$WORK/System.Private.CoreLib.o"
ls -lh "$WORK/System.Private.CoreLib.o"

mkdir -p "$WORK/aot_refs"
cp "$WORK/fixes-pub/"*.dll "$WORK/aot_refs/"
cp -f "$DOTNET_STAGE/"*.dll "$WORK/aot_refs/"

EXTRA_AOT_OBJS=()
EXTRA_AOT_MODS=(
    "TMLMono.GameFixes"
    "System.Collections"
    "System.Collections.Concurrent"
    "System.Linq"
    "System.Threading"
)
for mod in "${EXTRA_AOT_MODS[@]}"; do
    EXTRA_ARGS="static,asmonly,full,interp,mtriple=arm64-ios"
    EXTRA_ARGS+=",ntrampolines=2048,nrgctx-trampolines=2048,nimt-trampolines=512"
    EXTRA_ARGS+=",ngsharedvt-trampolines=2048,nftnptr-arg-trampolines=1024,nunbox-arbitrary-trampolines=512"
    EXTRA_ARGS+=",outfile=$WORK/${mod}.s"
    MONO_PATH="$WORK/aot_refs" "$AOT_CROSS" --aot="$EXTRA_ARGS" "$DOTNET_STAGE/${mod}.dll"
    "$CLANG" -isysroot "$SDK" -arch arm64 -miphoneos-version-min="$MIN_IOS" -O2 \
        -c "$WORK/${mod}.s" -o "$WORK/${mod}.o"
    ls -lh "$WORK/${mod}.o"
    EXTRA_AOT_OBJS+=("$WORK/${mod}.o")
done
echo "::endgroup::"

echo "::group::Generate static native_syms.c (BCL + SDL2 + FNA3D + FAudio + theorafile)"
BCL_LIBS=()
for lib in libSystem.Native.a libSystem.IO.Compression.Native.a libSystem.Security.Cryptography.Native.Apple.a \
           libSystem.Globalization.Native.a libSystem.Net.Security.Native.a; do
    if [ -f "$RTPACK_NATIVE/$lib" ]; then
        BCL_LIBS+=("$RTPACK_NATIVE/$lib")
    elif [ -f "$MONO_IOS/lib/$lib" ]; then
        BCL_LIBS+=("$MONO_IOS/lib/$lib")
    fi
done

python3 - <<'PY' "$WORK/native_syms.c" "${BCL_LIBS[@]}" "--" "$DEPS_DIR/lib/libSDL2.a" "--" "$DEPS_DIR/lib/libFNA3D.a" "--" "$DEPS_DIR/lib/libFAudio.a" "--" "$DEPS_DIR/lib/libtheorafile.a"
import re, subprocess, sys

out_c = sys.argv[1]
groups = [[], [], [], [], []]
gi = 0
for arg in sys.argv[2:]:
    if arg == "--":
        gi += 1
    else:
        groups[gi].append(arg)

patterns = [
    re.compile(r"^(SystemNative_|CompressionNative_|Brotli|AppleCryptoNative_|GlobalizationNative_|NetSecurityNative_)"),
    re.compile(r"^SDL_"),
    re.compile(r"^FNA3D_"),
    re.compile(r"^(FAudio|FACT|F3DAudio|FAPOBase|stb_vorbis|XNA_)"),
    re.compile(r"^tf_"),
]
c_ident = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*$")
blacklist = {"main", "SDL_main"}

def extract_syms(archives, pat):
    syms = set()
    for a in archives:
        out = subprocess.check_output(["nm", "-gU", a], text=True, errors="ignore")
        for line in out.splitlines():
            parts = line.strip().split()
            if len(parts) >= 3 and parts[-2] == "T":
                raw = parts[-1]
            elif len(parts) == 2 and parts[0] == "T":
                raw = parts[1]
            else:
                continue
            s = raw[1:] if raw.startswith("_") else raw
            if not c_ident.match(s) or s in blacklist:
                continue
            if pat.match(s):
                syms.add(s)
    return sorted(syms)

names = ["bcl", "sdl", "fna3d", "faudio", "theora"]
extracted = [extract_syms(g, pat) for g, pat in zip(groups, patterns)]
all_decls = sorted({s for lst in extracted for s in lst})

with open(out_c, "w", encoding="utf-8") as f:
    f.write("#include <stddef.h>\n\n")
    for s in all_decls:
        f.write(f"extern void {s}(void);\n")
    f.write("\ntypedef struct { const char *name; void *addr; } TMLNativeSym;\n\n")
    for tbl, lst in zip(names, extracted):
        f.write(f"const TMLNativeSym tml_{tbl}_syms[] = {{\n")
        for s in lst:
            f.write(f'    {{ "{s}", (void *)&{s} }},\n')
        if not lst:
            f.write("    { NULL, NULL }\n")
        f.write("};\n")
        f.write(f"const size_t tml_{tbl}_syms_count = {len(lst)};\n\n")

for tbl, lst in zip(names, extracted):
    print(f"native_syms: tml_{tbl}_syms = {len(lst)}")
PY
echo "::endgroup::"

echo "::group::Compile C / Objective-C native sources"
OBJ_DIR="$WORK/objs"
mkdir -p "$OBJ_DIR"
COMMON_CFLAGS=(
    -isysroot "$SDK" -arch arm64 -miphoneos-version-min="$MIN_IOS" -O2 -Wall
    -I"$ROOT/native"
    -I"$ROOT/native/ui"
    -I"$DEPS_DIR/include"
    -I"$DEPS_DIR/include/SDL2"
    -I"$DEPS_DIR/src"
    -I"$MONO_INC"
)

OBJS=("$WORK/System.Private.CoreLib.o" "${EXTRA_AOT_OBJS[@]}")

"$CLANG" "${COMMON_CFLAGS[@]}" -fobjc-arc -c "$ROOT/native/bridge.m" -o "$OBJ_DIR/bridge.o"
"$CLANG" "${COMMON_CFLAGS[@]}" -fobjc-arc -c "$ROOT/native/sdl_shim.m" -o "$OBJ_DIR/sdl_shim.o"
"$CLANG" "${COMMON_CFLAGS[@]}" -fobjc-arc -DSV_USE_LIBARCHIVE=1 -c "$ROOT/native/SVArchiveExtractor.m" -o "$OBJ_DIR/SVArchiveExtractor.o"
"$CLANG" "${COMMON_CFLAGS[@]}" -fobjc-arc -c "$ROOT/native/SVDownloader.m" -o "$OBJ_DIR/SVDownloader.o"
"$CLANG" "${COMMON_CFLAGS[@]}" -c "$ROOT/native/SVZipArchive.c" -o "$OBJ_DIR/SVZipArchive.o"
"$CLANG" "${COMMON_CFLAGS[@]}" -O3 -c "$ROOT/native/tml_fastpath.c" -o "$OBJ_DIR/tml_fastpath.o"
"$CLANG" "${COMMON_CFLAGS[@]}" -c "$DEPS_DIR/src/lz4.c" -o "$OBJ_DIR/lz4.o"
"$CLANG" "${COMMON_CFLAGS[@]}" -c "$ROOT/native/workshop/SwiftSteam/chunk_zip.c" -o "$OBJ_DIR/chunk_zip.o"
"$CLANG" "${COMMON_CFLAGS[@]}" -c "$ROOT/native/workshop/SwiftSteam/lzma_shim.c" -o "$OBJ_DIR/lzma_shim.o"
"$CLANG" "${COMMON_CFLAGS[@]}" -c "$ROOT/native/workshop/SwiftSteam/zstd_edu.c" -o "$OBJ_DIR/zstd_edu.o"
"$CLANG" -isysroot "$SDK" -arch arm64 -miphoneos-version-min="$MIN_IOS" -O2 -c "$WORK/native_syms.c" -o "$OBJ_DIR/native_syms.o"

OBJS+=(
    "$OBJ_DIR/bridge.o"
    "$OBJ_DIR/sdl_shim.o"
    "$OBJ_DIR/SVArchiveExtractor.o"
    "$OBJ_DIR/SVDownloader.o"
    "$OBJ_DIR/SVZipArchive.o"
    "$OBJ_DIR/tml_fastpath.o"
    "$OBJ_DIR/lz4.o"
    "$OBJ_DIR/chunk_zip.o"
    "$OBJ_DIR/lzma_shim.o"
    "$OBJ_DIR/zstd_edu.o"
    "$OBJ_DIR/native_syms.o"
)
echo "::endgroup::"

echo "::group::Compile SwiftUI HUD + Steam Workshop module"
SWIFT_SRCS=()
while IFS= read -r -d '' f; do
    SWIFT_SRCS+=("$f")
done < <(find "$ROOT/native/ui" "$ROOT/native/workshop" -name '*.swift' -print0 | sort -z)

"$SWIFTC" \
    -swift-version 5 \
    -target "arm64-apple-ios${MIN_IOS}" \
    -sdk "$SDK" \
    -O \
    -module-name TMLMonoSwift \
    -import-objc-header "$ROOT/native/TMLMono-Bridging-Header.h" \
    -I"$ROOT/native" -I"$ROOT/native/ui" -I"$ROOT/native/workshop" \
    -I"$DEPS_DIR/include" -I"$DEPS_DIR/include/SDL2" \
    -parse-as-library \
    -whole-module-optimization \
    -emit-object -o "$OBJ_DIR/TMLMonoSwift.o" \
    "${SWIFT_SRCS[@]}"
OBJS+=("$OBJ_DIR/TMLMonoSwift.o")
echo "::endgroup::"

echo "::group::Link Payload/tModLoader.app/tModLoader"
APP_BUNDLE="$WORK/Payload/tModLoader.app"
mkdir -p "$APP_BUNDLE/dotnet"
cp "$ROOT/native/Info.plist" "$APP_BUNDLE/Info.plist"
printf 'APPL????' > "$APP_BUNDLE/PkgInfo"
cp "$DOTNET_STAGE/"* "$APP_BUNDLE/dotnet/"

MONO_LIB="$MONO_IOS/lib"
MONO_ARCHIVE_LIBS=("$MONO_LIB/libmonosgen-2.0.a")
for comp in libmono-component-marshal-ilgen-static.a \
            libmono-component-hot_reload-stub-static.a \
            libmono-component-debugger-stub-static.a \
            libmono-component-diagnostics_tracing-stub-static.a; do
    [ -f "$MONO_LIB/$comp" ] && MONO_ARCHIVE_LIBS+=("$MONO_LIB/$comp")
done

"$CLANG" -isysroot "$SDK" -arch arm64 -miphoneos-version-min="$MIN_IOS" \
    -Wl,-pie -Wl,-export_dynamic -ObjC \
    "${OBJS[@]}" \
    "$DEPS_DIR/lib/libFNA3D.a" \
    "$DEPS_DIR/lib/libmojoshader.a" \
    "$DEPS_DIR/lib/libFAudio.a" \
    "$DEPS_DIR/lib/libtheorafile.a" \
    "$DEPS_DIR/lib/libSDL2.a" \
    "$DEPS_DIR/lib/libarchive.a" \
    "$DEPS_DIR/lib/liblzma.a" \
    "${MONO_ARCHIVE_LIBS[@]}" \
    "${BCL_LIBS[@]}" \
    -L"$SDK/usr/lib/swift" -L"$SWIFT_TOOLCHAIN_LIB" \
    -Wl,-rpath,/usr/lib/swift -Wl,-rpath,@executable_path/Frameworks \
    -framework Foundation -framework UIKit -framework SwiftUI -framework WebKit \
    -framework CoreFoundation -framework CoreGraphics -framework CoreMotion -framework CoreHaptics \
    -framework GameController -framework Metal -framework QuartzCore -framework OpenGLES \
    -framework AudioToolbox -framework CoreAudio -framework AVFoundation -framework CoreBluetooth \
    -framework Security -framework CryptoKit -framework SystemConfiguration -framework Network -framework GSS \
    -framework UniformTypeIdentifiers -framework CoreText -framework ImageIO -framework CoreServices \
    -lz -lbz2 -liconv -licucore -lc++ -lresolv \
    -o "$APP_BUNDLE/tModLoader"

nm -gU "$APP_BUNDLE/tModLoader" | grep -E ' _(main|mono_interp_redirect_method|tml_bridge_lightmap_blur|tml_bridge_decode_dxt3_to_rgba8|mono_aot_module_System_Private_CoreLib_info|mono_aot_module_TMLMono_GameFixes_info)$'
codesign --force --sign - "$APP_BUNDLE/tModLoader" || true
ls -lh "$APP_BUNDLE/tModLoader"
echo "::endgroup::"

echo "::group::Pack Shell IPA & TMLMono-dotnet-base.zip"
rm -f "$OUT_DIR/tModLoader-iOS-Shell-unsigned.ipa" "$OUT_DIR/TMLMono-dotnet-base.zip"
(cd "$WORK" && zip -qr -9 "$OUT_DIR/tModLoader-iOS-Shell-unsigned.ipa" Payload)

BASE_STAGE="$WORK/base_stage"
mkdir -p "$BASE_STAGE/dotnet" "$BASE_STAGE/patcher"
cp "$DOTNET_STAGE/"* "$BASE_STAGE/dotnet/"
cp -R "$WORK/patcher-out/"* "$BASE_STAGE/patcher/"
(cd "$BASE_STAGE" && zip -qr -9 "$OUT_DIR/TMLMono-dotnet-base.zip" dotnet patcher)

ls -lh "$OUT_DIR"
echo "::endgroup::"
