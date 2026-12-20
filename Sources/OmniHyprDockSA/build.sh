#!/bin/bash
# Build universal (arm64 + arm64e) OmniHypr Dock scripting addition binaries.
set -euo pipefail

script_dir="$(cd "$(dirname "$0")" && pwd)"
out_dir="${1:-$script_dir/../../.build/omnihypr-dock-sa}"
mkdir -p "$out_dir"

export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
sdk="$(xcrun --show-sdk-path)"
cflags=(-O2 -Wall -Wextra -Werror -isysroot "$sdk" -mmacosx-version-min=15.0)

stage="$(mktemp -d "$out_dir/.stage.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT

for arch in arm64 arm64e; do
    clang -arch "$arch" "${cflags[@]}" \
        -dynamiclib \
        -install_name "@rpath/libOmniHyprDockPayload.dylib" \
        "$script_dir/payload/DockPayloadServer.c" \
        "$script_dir/payload/DockPayloadEntry.c" \
        -o "$stage/libOmniHyprDockPayload.$arch.dylib"

    clang -arch "$arch" "${cflags[@]}" \
        "$script_dir/loader/DockLoader.c" \
        "$script_dir/loader/MachBootstrapStub.S" \
        -o "$stage/omnihypr-dock-sa.$arch"
done

lipo -create \
    "$stage/libOmniHyprDockPayload.arm64.dylib" \
    "$stage/libOmniHyprDockPayload.arm64e.dylib" \
    -output "$out_dir/libOmniHyprDockPayload.dylib"

lipo -create \
    "$stage/omnihypr-dock-sa.arm64" \
    "$stage/omnihypr-dock-sa.arm64e" \
    -output "$out_dir/omnihypr-dock-sa"

identity="${SIGN_IDENTITY:--}"
codesign -fs "$identity" "$out_dir/libOmniHyprDockPayload.dylib"
codesign -fs "$identity" "$out_dir/omnihypr-dock-sa"
codesign --verify --strict "$out_dir/libOmniHyprDockPayload.dylib"
codesign --verify --strict "$out_dir/omnihypr-dock-sa"

echo "$out_dir/omnihypr-dock-sa"
echo "$out_dir/libOmniHyprDockPayload.dylib"
