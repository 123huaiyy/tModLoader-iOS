#!/usr/bin/env bash
# Runs TMLMono.Tests (including MonoMod InterpDetour Hook + ILHook under StS2Mono's Mono 9 Interpreter)
# and runs harmony/test-desktop.sh.
# Usage: scripts/test_desktop.sh <mono-osx-dir> <harmony-out-dir>
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MONO_OSX="$(cd "$1" && pwd)"
HARMONY_OUT="$(cd "$2" && pwd)"
NET_VERSION="${NET_VERSION:-9.0.22}"

TEST_APP="$ROOT/work/tml-desktop-test"
rm -rf "$TEST_APP"

dotnet publish "$ROOT/managed/TMLMono.Tests/TMLMono.Tests.csproj" -c Release -r osx-arm64 --self-contained \
    -p:TmlTestTfm=net9.0 -p:RuntimeFrameworkVersion="$NET_VERSION" \
    -o "$TEST_APP" --nologo

cp "$MONO_OSX/libcoreclr.dylib" "$TEST_APP/libcoreclr.dylib"
cp "$MONO_OSX/System.Private.CoreLib.dll" "$TEST_APP/System.Private.CoreLib.dll"

echo "::group::Run TMLMono.Tests under Mono 9 Interpreter"
MONOMOD_DMDType=cecil MONO_ENV_OPTIONS="--interpreter" MONO_INTERPRETER_OPTIONS="-inline" \
    "$TEST_APP/TMLMono.Tests" --with-mono-detour
echo "::endgroup::"

echo "::group::Run Harmony desktop suite"
bash "$ROOT/harmony/test-desktop.sh" "$MONO_OSX" "$HARMONY_OUT"
echo "::endgroup::"
