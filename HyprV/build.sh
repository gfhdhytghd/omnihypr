#!/bin/bash
# Local builds. Upstream release and notarization remain separate.
set -euo pipefail
identity_file="$HOME/.config/hyprv/signing-identity"
if [[ -z "${SIGN_IDENTITY:-}" && -f "$identity_file" ]]; then
    SIGN_IDENTITY=$(cat "$identity_file")
    [[ "$SIGN_IDENTITY" =~ ^[[:xdigit:]]{40}$ ]] || { echo "Invalid signing identity" >&2; exit 78; }
fi
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
export LIBRARY_PATH="$(Scripts/ghostty-preflight.sh print-library-dir)${LIBRARY_PATH:+:$LIBRARY_PATH}"
swift="${SWIFTLY_HOME_DIR:-$HOME/.swiftly}/bin/swift"
args=(--arch arm64 -c "${CONFIG:-release}" -j "${JOBS:-6}")
if [[ "${CONFIG:-release}" == release ]]; then args+=(--scratch-path "$PWD/.build/hyprv-release"); fi
"$swift" build "${args[@]}"
bin=$("$swift" build "${args[@]}" --show-bin-path)
# A test build must never replace the signed release in the staging directory.
output="$PWD/dist"
if [[ "${CONFIG:-release}" != release ]]; then output="$output/${CONFIG}"; fi
if [[ "${SIGN_IDENTITY:--}" == - ]]; then output="$output/adhoc"; fi
mkdir -p "$output"
app="$output/OmniWM HyprV.app"
stage=$(mktemp -d "$PWD/dist/stage.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
bundle="$stage/OmniWM HyprV.app"
d="$bundle/Contents"
mkdir -p "$d/MacOS" "$d/Frameworks" "$d/Resources/Licenses"
cp "$bin"/{OmniWM,omniwmctl} "$d/MacOS/"
cp "$bin/libOmniWMNowPlaying.dylib" "$d/Frameworks/"
Sources/OmniHyprDockSA/build.sh "$stage/dock-sa" >/dev/null
cp "$stage/dock-sa/omnihypr-dock-sa" "$d/MacOS/"
cp "$stage/dock-sa/libOmniHyprDockPayload.dylib" "$d/Frameworks/"
cp -R "$bin/OmniWM_OmniWM.bundle" "$d/Resources/"
cp Resources/AppIcon.icns "$d/Resources/"
cp Resources/Licenses/*.txt "$d/Resources/Licenses/"
cp Sources/OmniWMLuau/LICENSE.txt "$d/Resources/Licenses/Luau-LICENSE.txt"
cp Sources/OmniWMLuau/lua_LICENSE.txt "$d/Resources/Licenses/Lua-LICENSE.txt"
cp Info.plist "$d/"
plutil -replace CFBundleIdentifier -string app.hyprv.OmniWM "$d/Info.plist"
for key in CFBundleName CFBundleDisplayName; do
    plutil -replace "$key" -string 'OmniWM HyprV' "$d/Info.plist"
done
revision=$(git rev-parse --short HEAD)
if [[ -n "$(git status --porcelain --untracked-files=normal)" ]]; then
    binary_hash=$(shasum -a 256 "$d/MacOS/OmniWM" | cut -c1-10)
    revision="$revision-dirty-$binary_hash"
fi
plutil -replace OMNIWMGitHash -string "$revision" "$d/Info.plist"
identity="${SIGN_IDENTITY:--}"
codesign -fs "$identity" "$d/Frameworks/libOmniWMNowPlaying.dylib"
codesign -fs "$identity" "$d/Frameworks/libOmniHyprDockPayload.dylib"
codesign -fs "$identity" "$d/MacOS/omniwmctl"
codesign -fs "$identity" "$d/MacOS/omnihypr-dock-sa"
codesign -fs "$identity" --entitlements OmniWM.entitlements "$bundle"
codesign --verify --deep --strict "$bundle"
if [[ -e "$app" ]]; then mv "$app" "$stage/previous.app"; fi
mv "$bundle" "$app"
echo "$app"
if [[ ${1:-} == --install ]]; then
    dest="$HOME/Applications/OmniWM HyprV.app"
    if [[ -d "$dest" ]]; then
        # Ad-hoc signatures print "# designated => cdhash ...".
        old=$(codesign -d -r- "$dest" 2>&1 | sed -En 's/^(# )?designated => //p')
        if [[ -z "$old" ]] || ! codesign --verify -R="$old" "$app"; then
            echo "Update blocked: signing identity changed. Keeping the installed app and its permissions." >&2
            exit 78
        fi
        if [[ -f "$identity_file" ]]; then
            report=$(mktemp)
            open -nWg --stdout "$report" "$app" --args --hyprv-preflight || true
            if ! grep -Fxq 'accessibility=true screenCapture=true' "$report"; then
                cat "$report" >&2
                rm -f "$report"
                echo "Update blocked: grant the staged app its required permissions first." >&2
                exit 78
            fi
            rm -f "$report"
        fi
    fi
    mkdir -p "$HOME/Applications"
    mkdir -p "$HOME/.config/hyprv"
    clang -O2 -fobjc-arc -framework Cocoa HyprV/CalendarToggle.m -o "$HOME/.config/hyprv/calendar-toggle"
    # Merge-copying Debug into Release leaves a stale nested bundle signature.
    staging=$(mktemp -d "$HOME/Applications/.hyprv-install.XXXXXXXX")
    ditto "$app" "$staging/new.app"
    codesign --verify --deep --strict "$staging/new.app"
    restart=idle
    if [[ -f "$HOME/.config/hyprv/integrated" && -d "$dest" ]]; then
        restart=$(swift HyprV/prepare-upgrade.swift "$dest")
    fi
    if [[ -d "$dest" ]]; then mv "$dest" "$staging/old.app"; fi
    if ! mv "$staging/new.app" "$dest"; then
        if [[ -d "$staging/old.app" ]]; then mv "$staging/old.app" "$dest"; fi
        exit 1
    fi
    if [[ -d "$staging/old.app" ]]; then mv "$staging/old.app" "$stage/replaced.app"; fi
    rmdir "$staging"
    codesign --verify --deep --strict "$dest"
    if [[ "$restart" == restart ]]; then
        open -g "$dest"
    fi
    echo "Installed $dest"
    if [[ -f /etc/sudoers.d/omnihypr-dock-sa ]] && ! sudo -n "$dest/Contents/MacOS/omnihypr-dock-sa" load >/dev/null 2>&1; then
        echo "Note: omnihypr-dock-sa SHA-256 changed; refresh /etc/sudoers.d/omnihypr-dock-sa for passwordless auto-load:" >&2
        echo "  \"$dest/Contents/MacOS/omnihypr-dock-sa\" print-sudoers | sudo tee /etc/sudoers.d/omnihypr-dock-sa >/dev/null" >&2
    fi
fi
