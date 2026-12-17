#!/usr/bin/env bash
# Builds static iOS arm64 SDL2, FNA3D (OpenGL ES 3.0 + MojoShader), FAudio,
# libtheorafile, liblzma, libarchive, and fetches LZ4 source for TMLMono.
# Usage: scripts/build_deps_ios.sh <output_dir>
set -euo pipefail

OUT="$(mkdir -p "$1" && cd "$1" && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

MIN_IOS="${MIN_IOS:-16.0}"
SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
CC="$(xcrun --sdk iphoneos -f clang)"
AR="$(xcrun --sdk iphoneos -f ar)"
export CMAKE_POLICY_VERSION_MINIMUM=3.5

mkdir -p "$OUT/lib" "$OUT/include/SDL2" "$OUT/include/FNA3D" "$OUT/include/FAudio" "$OUT/src"

echo "::group::Build SDL2 2.30.11 (iOS arm64 static)"
git clone --quiet --depth 1 --branch release-2.30.11 https://github.com/libsdl-org/SDL.git "$WORK/sdl"
# Allow multiple concurrent playback SDL_OpenAudioDevice calls on iOS CoreAudio
# (FNA opens separate FAudio devices for SoundEffect and FACT AudioEngine).
python3 - <<'PY' "$WORK/sdl/src/audio/SDL_audio.c"
import sys
p = sys.argv[1]
txt = open(p, "r", encoding="utf-8").read()
old = """    } else if ((!iscapture) && (current_audio.impl.OnlyHasDefaultOutputDevice)) {
        if ((devname) && (SDL_strcmp(devname, DEFAULT_OUTPUT_DEVNAME) != 0)) {
            SDL_SetError("No such device");
            return 0;
        }
        devname = NULL;

        SDL_LockMutex(current_audio.detectionLock);
        for (i = 0; i < SDL_arraysize(open_devices); i++) {
            if ((open_devices[i]) && (!open_devices[i]->iscapture)) {
                SDL_UnlockMutex(current_audio.detectionLock);
                SDL_SetError("Audio device already open");
                return 0;
            }
        }
        SDL_UnlockMutex(current_audio.detectionLock);"""
new = """    } else if ((!iscapture) && (current_audio.impl.OnlyHasDefaultOutputDevice)) {
        if ((devname) && (SDL_strcmp(devname, DEFAULT_OUTPUT_DEVNAME) != 0)) {
            SDL_SetError("No such device");
            return 0;
        }
        devname = NULL;"""
assert old in txt, "Expected OnlyHasDefaultOutputDevice guard not found in SDL_audio.c"
open(p, "w", encoding="utf-8").write(txt.replace(old, new, 1))
print("Patched SDL_audio.c to allow multiple concurrent CoreAudio playback streams")
PY
# Ensure SDL_GetWindowSizeInPixels matches SDL_uikitopenglview's actual EAGL backing dimensions
# when contentScaleFactor is locked below nativeScale (e.g., 1080p/720p render scaling); otherwise
# FNA3D creates a faux backbuffer and glBlitFramebuffers into a 2868x1320 dst rect on a smaller RBO.
python3 - <<'PY' "$WORK/sdl/src/video/uikit/SDL_uikitwindow.m"
import sys
p = sys.argv[1]
txt = open(p, "r", encoding="utf-8").read()
old = """void UIKit_GetWindowSizeInPixels(_THIS, SDL_Window * window, int *w, int *h)
{ @autoreleasepool
{
    SDL_WindowData *windata = (__bridge SDL_WindowData *) window->driverdata;
    UIView *view = windata.viewcontroller.view;
    CGSize size = view.bounds.size;"""
new = """void UIKit_GetWindowSizeInPixels(_THIS, SDL_Window * window, int *w, int *h)
{ @autoreleasepool
{
    SDL_WindowData *windata = (__bridge SDL_WindowData *) window->driverdata;
    UIView *view = windata.viewcontroller.view;
#if defined(SDL_VIDEO_OPENGL_ES) || defined(SDL_VIDEO_OPENGL_ES2)
    if ([view isKindOfClass:[SDL_uikitopenglview class]]) {
        SDL_uikitopenglview *glview = (SDL_uikitopenglview *) view;
        if (glview.backingWidth > 0 && glview.backingHeight > 0) {
            *w = glview.backingWidth;
            *h = glview.backingHeight;
            return;
        }
    }
#endif
    CGSize size = view.bounds.size;"""
assert old in txt, "Expected UIKit_GetWindowSizeInPixels block not found in SDL_uikitwindow.m"
open(p, "w", encoding="utf-8").write(txt.replace(old, new, 1))
print("Patched SDL_uikitwindow.m so UIKit_GetWindowSizeInPixels reports real EAGL backing size")
PY
cmake -S "$WORK/sdl" -B "$WORK/sdl-build" \
    -DCMAKE_SYSTEM_NAME=iOS \
    -DCMAKE_OSX_SYSROOT="$SDK" \
    -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$MIN_IOS" \
    -DCMAKE_BUILD_TYPE=Release \
    -DSDL_SHARED=OFF \
    -DSDL_STATIC=ON \
    -DSDL_TEST=OFF \
    -DSDL_TESTS=OFF \
    -DSDL_HAPTIC=OFF \
    -DSDL_METAL=ON \
    -DSDL_OPENGLES=ON
cmake --build "$WORK/sdl-build" --parallel
cp "$WORK/sdl-build/libSDL2.a" "$OUT/lib/libSDL2.a"
if [ -f "$WORK/sdl-build/libSDL2main.a" ]; then
    cp "$WORK/sdl-build/libSDL2main.a" "$OUT/lib/libSDL2main.a"
fi
cp "$WORK/sdl/include/"*.h "$OUT/include/SDL2/"
cp "$WORK/sdl-build/include/SDL_config.h" "$OUT/include/SDL2/" 2>/dev/null || true
cp "$WORK/sdl-build/include-config-release/SDL2/SDL_config.h" "$OUT/include/SDL2/" 2>/dev/null || true
echo "::endgroup::"

echo "::group::Build FNA3D 23.10 + MojoShader (iOS arm64 static, OpenGL ES 3.0)"
git clone --quiet --depth 1 --recurse-submodules --shallow-submodules --branch 23.10 https://github.com/FNA-XNA/FNA3D.git "$WORK/fna3d"
# Remove hardcoded macOS 10.9 deployment target & disable Vulkan driver on iOS so FNA3D uses GLES3 cleanly.
python3 - <<'PY' "$WORK/fna3d/CMakeLists.txt"
import sys
p = sys.argv[1]
txt = open(p, "r", encoding="utf-8").read()
txt = txt.replace("set(CMAKE_OSX_DEPLOYMENT_TARGET 10.9)", "# set(CMAKE_OSX_DEPLOYMENT_TARGET 10.9)")
txt = txt.replace("-DFNA3D_DRIVER_VULKAN", "")
txt = txt.replace("src/FNA3D_Driver_Vulkan.c", "")
txt = txt.replace("MojoShader/mojoshader_vulkan.c", "")
txt = txt.replace("MojoShader/profiles/mojoshader_profile_spirv.c", "")
txt = txt.replace("-DMOJOSHADER_XNA4_VERTEX_TEXTURES", "-DMOJOSHADER_XNA4_VERTEX_TEXTURES -DSUPPORT_PROFILE_SPIRV=0 -DSUPPORT_PROFILE_GLSPIRV=0")
open(p, "w", encoding="utf-8").write(txt)
PY
cmake -S "$WORK/fna3d" -B "$WORK/fna3d-build" \
    -DCMAKE_SYSTEM_NAME=iOS \
    -DCMAKE_OSX_SYSROOT="$SDK" \
    -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$MIN_IOS" \
    -DCMAKE_BUILD_TYPE=Release \
    -DBUILD_SHARED_LIBS=OFF \
    -DSDL2_INCLUDE_DIRS="$OUT/include/SDL2" \
    -DSDL2_LIBRARIES="$OUT/lib/libSDL2.a"
cmake --build "$WORK/fna3d-build" --parallel
cp "$WORK/fna3d-build/libFNA3D.a" "$OUT/lib/libFNA3D.a"
cp "$WORK/fna3d-build/libmojoshader.a" "$OUT/lib/libmojoshader.a"
cp "$WORK/fna3d/include/"*.h "$OUT/include/FNA3D/"
echo "::endgroup::"

echo "::group::Build FAudio 23.10 (iOS arm64 static)"
git clone --quiet --depth 1 --branch 23.10 https://github.com/FNA-XNA/FAudio.git "$WORK/faudio"
python3 - <<'PY' "$WORK/faudio"
import glob, os, sys
root = sys.argv[1]
cm = os.path.join(root, "CMakeLists.txt")
txt = open(cm, "r", encoding="utf-8").read()
txt = txt.replace("set(CMAKE_OSX_DEPLOYMENT_TARGET 10.9)", "# set(CMAKE_OSX_DEPLOYMENT_TARGET 10.9)")
open(cm, "w", encoding="utf-8").write(txt)

# F3DAUDIO_DISTANCE_CURVE sits inside #pragma pack(push, 1) (size 12, align 1) yet starts with
# a pointer field; align static instances to 8 bytes so arm64 Mach-O chained fixups don't reject
# unaligned pointers in F3DAudioCalculate / FACT3DCalculate.
for cfile in glob.glob(os.path.join(root, "src", "*.c")):
    s = open(cfile, "r", encoding="utf-8").read()
    ns = s.replace("static F3DAUDIO_DISTANCE_CURVE ", "static __attribute__((aligned(8))) F3DAUDIO_DISTANCE_CURVE ")
    ns = ns.replace("static const F3DAUDIO_DISTANCE_CURVE ", "static const __attribute__((aligned(8))) F3DAUDIO_DISTANCE_CURVE ")
    if ns != s:
        open(cfile, "w", encoding="utf-8").write(ns)
        print("Patched F3DAUDIO_DISTANCE_CURVE alignment in", os.path.basename(cfile))
PY
cmake -S "$WORK/faudio" -B "$WORK/faudio-build" \
    -DCMAKE_SYSTEM_NAME=iOS \
    -DCMAKE_OSX_SYSROOT="$SDK" \
    -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$MIN_IOS" \
    -DCMAKE_BUILD_TYPE=Release \
    -DBUILD_SHARED_LIBS=OFF \
    -DXNASONG=ON \
    -DSDL2_INCLUDE_DIRS="$OUT/include/SDL2" \
    -DSDL2_LIBRARIES="$OUT/lib/libSDL2.a"
cmake --build "$WORK/faudio-build" --parallel
cp "$WORK/faudio-build/libFAudio.a" "$OUT/lib/libFAudio.a"
cp "$WORK/faudio/include/"*.h "$OUT/include/FAudio/"
echo "::endgroup::"

echo "::group::Build libtheorafile (iOS arm64 static)"
git clone --quiet --depth 1 https://github.com/FNA-XNA/theorafile.git "$WORK/theorafile"
mkdir -p "$WORK/tf-obj"
TF_SRCS=(
    theorafile.c
    lib/ogg/bitwise.c lib/ogg/framing.c
    lib/vorbis/analysis.c lib/vorbis/bitrate.c lib/vorbis/block.c lib/vorbis/codebook.c
    lib/vorbis/envelope.c lib/vorbis/floor0.c lib/vorbis/floor1.c lib/vorbis/vinfo.c
    lib/vorbis/lookup.c lib/vorbis/lpc.c lib/vorbis/lsp.c lib/vorbis/mapping0.c
    lib/vorbis/mdct.c lib/vorbis/psy.c lib/vorbis/registry.c lib/vorbis/res0.c
    lib/vorbis/sharedbook.c lib/vorbis/smallft.c lib/vorbis/synthesis.c lib/vorbis/window.c
    lib/theora/apiwrapper.c lib/theora/bitpack.c lib/theora/decapiwrapper.c lib/theora/decinfo.c
    lib/theora/decode.c lib/theora/dequant.c lib/theora/fragment.c lib/theora/huffdec.c
    lib/theora/idct.c lib/theora/tinfo.c lib/theora/internal.c lib/theora/quant.c lib/theora/state.c
)
TF_OBJS=()
for src in "${TF_SRCS[@]}"; do
    obj="$WORK/tf-obj/$(basename "$src" .c)_$(echo "$src" | tr '/' '_').o"
    "$CC" -isysroot "$SDK" -arch arm64 -miphoneos-version-min="$MIN_IOS" -O2 \
        -I"$WORK/theorafile" -I"$WORK/theorafile/lib" -I"$WORK/theorafile/lib/ogg" \
        -I"$WORK/theorafile/lib/vorbis" -I"$WORK/theorafile/lib/theora" \
        -c "$WORK/theorafile/$src" -o "$obj"
    TF_OBJS+=("$obj")
done
"$AR" rcs "$OUT/lib/libtheorafile.a" "${TF_OBJS[@]}"
cp "$WORK/theorafile/theorafile.h" "$OUT/include/"
echo "::endgroup::"

echo "::group::Fetch LZ4 v1.10.0 source"
curl -fsSL --retry 5 -o "$OUT/src/lz4.c" https://raw.githubusercontent.com/lz4/lz4/v1.10.0/lib/lz4.c
curl -fsSL --retry 5 -o "$OUT/src/lz4.h" https://raw.githubusercontent.com/lz4/lz4/v1.10.0/lib/lz4.h
echo "::endgroup::"

echo "::group::Build static liblzma 5.6.4 + libarchive 3.7.7 (RAR4/RAR5/7Z/TAR/ZIP)"
XZ_VER="5.6.4"
LA_VER="3.7.7"
curl -fsSL --retry 5 -o "$WORK/xz.tar.gz" \
    "https://github.com/tukaani-project/xz/releases/download/v${XZ_VER}/xz-${XZ_VER}.tar.gz"
tar -xzf "$WORK/xz.tar.gz" -C "$WORK"
cmake -S "$WORK/xz-${XZ_VER}" -B "$WORK/xz-build" \
    -DCMAKE_SYSTEM_NAME=iOS \
    -DCMAKE_OSX_SYSROOT="$SDK" \
    -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$MIN_IOS" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX="$OUT" \
    -DBUILD_SHARED_LIBS=OFF \
    -DBUILD_TESTING=OFF \
    -DXZ_TOOL_XZ=OFF -DXZ_TOOL_XZDEC=OFF -DXZ_TOOL_LZMADEC=OFF -DXZ_TOOL_LZMAINFO=OFF -DXZ_TOOL_SCRIPTS=OFF -DXZ_DOC=OFF -DXZ_NLS=OFF
cmake --build "$WORK/xz-build" --parallel
cmake --install "$WORK/xz-build"

curl -fsSL --retry 5 -o "$WORK/libarchive.tar.gz" \
    "https://github.com/libarchive/libarchive/releases/download/v${LA_VER}/libarchive-${LA_VER}.tar.gz"
tar -xzf "$WORK/libarchive.tar.gz" -C "$WORK"
cmake -S "$WORK/libarchive-${LA_VER}" -B "$WORK/la-build" \
    -DCMAKE_SYSTEM_NAME=iOS \
    -DCMAKE_OSX_SYSROOT="$SDK" \
    -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$MIN_IOS" \
    -DCMAKE_BUILD_TYPE=Release \
    -DBUILD_SHARED_LIBS=OFF \
    -DENABLE_TEST=OFF -DENABLE_TAR=OFF -DENABLE_CPIO=OFF -DENABLE_CAT=OFF -DENABLE_UNZIP=OFF \
    -DENABLE_ZLIB=ON -DZLIB_INCLUDE_DIR="$SDK/usr/include" -DZLIB_LIBRARY="$SDK/usr/lib/libz.tbd" \
    -DENABLE_LZMA=ON -DLIBLZMA_INCLUDE_DIR="$OUT/include" -DLIBLZMA_LIBRARY="$OUT/lib/liblzma.a" \
    -DENABLE_BZip2=OFF -DENABLE_ICONV=OFF -DENABLE_LIBXML2=OFF -DENABLE_EXPAT=OFF \
    -DENABLE_OPENSSL=OFF -DENABLE_NETTLE=OFF -DENABLE_MBEDTLS=OFF -DENABLE_CNG=OFF \
    -DENABLE_LZ4=OFF -DENABLE_LZO=OFF -DENABLE_ZSTD=OFF -DENABLE_LIBB2=OFF \
    -DENABLE_PCREPOSIX=OFF -DENABLE_PCRE2POSIX=OFF -DENABLE_ACL=OFF -DENABLE_XATTR=OFF -DENABLE_WERROR=OFF
cmake --build "$WORK/la-build" --parallel --target archive_static
cp "$WORK/la-build/libarchive/libarchive.a" "$OUT/lib/libarchive.a"
cp "$WORK/libarchive-${LA_VER}/libarchive/archive.h" "$OUT/include/"
cp "$WORK/libarchive-${LA_VER}/libarchive/archive_entry.h" "$OUT/include/"
echo "::endgroup::"

ls -lh "$OUT/lib"
