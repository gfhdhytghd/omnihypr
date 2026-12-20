# OmniHypr

This branch builds on OmniWM v0.9.5. HyprV Input runs inside the window manager on its main run loop. There is no second mouse tap process. The optional integration is enabled by the presence of `~/.config/hyprv/integrated` at launch. It stays off while the standalone helper is running.

## Build and switch

Use the upstream pinned Swift toolchain and verified GhosttyKit framework. Run `HyprV/build.sh --install` on an Apple silicon Mac. Installation checks the existing designated requirement before replacing the app in ~/Applications. A mismatch stops installation with exit code 78. The build reads a signing certificate SHA-1 fingerprint from `~/.config/hyprv/signing-identity` unless `SIGN_IDENTITY` is set. Without either setting it uses ad-hoc signing. With the fingerprint file present, upgrades also check the staged app’s permissions before replacing an existing installation.

Signed Debug builds stage in `dist/debug/`. Ad-hoc builds use an additional `adhoc/` subdirectory so testing will not replace a signed release. A dirty working tree adds a short binary digest to the displayed revision.

For a running integrated install, `HyprV/build.sh --install` requests a normal quit after signature and permission checks, waits for the restore catalog to flush, and reopens the replacement. Do not follow it with a second restart. The installer records the active workspace and managed focus in a temporary handoff file. Versions with viewport support add per-workspace scroll offsets on quit. The replacement consumes this file once within 90 seconds and skips offset restoration when the display geometry or window order changed. The regular OmniWM restore catalog handles window membership, column sizing and floating geometry.

This is an upgrade for an existing HyprV laptop profile. Keep the panel, mode and firefox scripts in ~/.config/hyprv. They expect local Kitty, Firefox, AIHub and Chrome installations. The panel scripts do not ship browser profiles. Grant OmniWM HyprV Accessibility for window management and Screen Recording for workspace slides. Run `HyprV/activate.sh` to back up the old Luau profile, reload command and login agent, and switch. Use `HyprV/activate.sh restore` to return to the previous installation.

## Input

- Option-drag moves a float or carries a tiled window interactively. Option-Shift-drag resizes a float from the nearest corner. In a stack, a vertical Option-drag adjusts the shared edge with the neighbor closest to the initial press. Drop in the middle 40% of another column to stack, or near either side to make a column. Tiled changes use the selected window token and the native layout engine.
- Option plus a discrete mouse wheel switches workspaces. Adding Shift moves the window instead. Continuous scrolling, gesture phases and momentum pass through without triggering either shortcut.
- Three fingers toggle the terminal vertically and AI Hub horizontally. Option plus three fingers starts a move horizontally. Release uses the dominant net displacement from touchdown, including up/down within a stack. Returning inside the start threshold cancels the move. Floats follow both axes directly. Starting vertically still toggles Calendar. A tile follows by half the scaled displacement up to 100 points and moves on release. Option-Shift-Left/Right and the swipe move one window to the adjacent column. At an outer edge, only a stack can split. See Hyprland [MoveGesture](https://github.com/hyprwm/Hyprland/blob/v0.57.2/src/managers/input/trackpad/gestures/MoveGesture.cpp) and [ScrollingAlgorithm](https://github.com/hyprwm/Hyprland/blob/v0.57.2/src/layout/algorithm/tiled/scrolling/ScrollingAlgorithm.cpp).
- Option with a vertical four-finger swipe opens native Mission Control. Unmodified four-finger scrolling and workspace slides use OmniWM's gesture settings. With overscroll disabled, horizontal travel stops at the end columns. The settling spring limits forward velocity to avoid overshooting its target. A confirmed workspace handoff blends into the live desktop for 95 ms.
- Floating windows are ordered above tiles using WindowServer transactions and AXRaise without capture. If a native click still covers a float after non-activating ordering fails, a bounded repair briefly fronts the overlapping batch and returns keyboard focus without raising the tile. Native apps can still reject raises. Modal and attached windows retain native ordering. Workspace slides keep the wallpaper stationary and use a light gray rounded placeholder with a shadow until a usable window frame arrives.
- Use the bundled CLI for shortcuts so the dropdown terminal, AI Hub and Calendar move to the current workspace before activation. It supports `omniwmctl hyprv term|hub|calendar|overview|battery`.

Window preview and motion ideas were evaluated against [tinywm](https://github.com/bbodi/tinywm) and [scrollwm](https://github.com/BUKOWSKIREAL/scrollwm). The implementation uses OmniWM's own preview surfaces and spring solver.

## Scrolling profile

The default build is optimized. Set `CONFIG=debug` only for debugging. A single visible stack fills the working width subject to application constraints, preserving the saved span when another column appears. Pointer focus reveals clipped tiles even when only a narrow strip is visible. Workspace preview capture is prepared on demand, never by ordinary layout refreshes. Enable gaps.fullscreenUsesOuterGaps to keep the same tile bounds for a single window and workspace fullscreen. Click and keyboard navigation retain explicit focus.

The HyprV profile uses native window edges. Workspace previews keep the window corners and shadow without adding an outline.

Horizontal focus changes use the real windows. With `centerFocusedColumn = "never"`, a clipped target scrolls into view and a fully visible target can stay where it is. A four-finger release keeps the live viewport if the current or landing column is fully visible within the strip limits. Keyboard and pointer navigation submit focus after the viewport spring settles. A mouse press cancels pending focus. This path does not capture the screen.

## Motion checks

Run `python3 HyprV/check-gestures.py` on macOS to replay synthetic contacts through the integrated Objective-C classifier and check the four floating resize corners. The harness replaces desktop actions with assertions. The Swift direction and landing tests cover the next stage.

For a live test, get a numeric window ID from `omniwmctl query windows --visible --fields window-id,frame --format table`. Run `swift HyprV/check-scroll.swift WINDOW_ID 5` and move the viewport once in one direction. The probe samples window geometry without recording pixels. It reports a jump if a single step accounts for at least 90% of travel or if fewer than four positions appear. A return to the starting point makes the sample inconclusive.

During a pending horizontal focus change, late display ticks can extend the spring by up to 80 ms total. Direct finger tracking and edge navigation retain their own timing. For floating order, a focused panel can validate a repair to a different covered float on the same workspace. Only covered floats are raise targets. Attached sheets, modal windows and native levels retain macOS ordering.

HyprV waits for a workspace switch before sampling any windows. Four-finger contact alone does not prefetch neighboring workspaces. Slides use individual still images and the existing rounded placeholder when a frame is unavailable. They do not open ScreenCaptureKit preview streams. The compositor covers the visible frame including outer gaps, while the actual window layout keeps the configured margins. Right-edge masks reuse a wallpaper strip when their width changes. A still image can still trigger the macOS capture indicator.

## Layout diagnostics and attribution

Run `HyprV/doctor.swift` for a read-only front-to-back comparison of the visible workspace model with WindowServer. The tool reports process and window IDs, focus, overlapping pairs and their front-to-back order. It omits titles and screenshots. Exit 0 requires a complete snapshot with at least one overlapping pair in the correct order and no inversions. Exit 1 reports an observed inversion. Exit 2 means no conclusion is possible, for example if the manager is stopped or some windows could not be matched. A single snapshot cannot rule out flicker or keyboard focus changes over time. See [desktop acceptance checks](DesktopAcceptance.zh-CN.md). Run `HyprV/doctor.swift --self-test` without a running WM.

The raise/focus separation, launch identity check, and unread badge recognition follow [Spaceman](https://github.com/anomalyco/spaceman/tree/f51dfc2ea05279172133550dc539d425c6dfdf90) (Kit Langton, MIT, see `Resources/Licenses/Spaceman-LICENSE.txt`). HyprV limits title normalization to leading badge counters and rejects ambiguous badge matches. Its viewport handoff checks process launch dates before restoring focus or offsets.

## macOS 27 and window ordering

OmniHypr directly adapts the automatic layer policy, Mission Control space detection, Dock scripting addition model, and focus event coordinates from [yabai](https://github.com/asmvik/yabai) under its [MIT license](../Resources/Licenses/yabai-LICENSE.txt). The source references are `src/window_manager.c`, `src/mission_control.c`, `src/event_loop.c`, `src/misc/macros.h`, and `src/osax/`. The upstream changelog lists the Golden Gate changes under Unreleased after 7.1.25.

The integrated manager requests the `below` sublevel (`-20`) for standard tiles sharing a workspace with floats and leaves related sheets, popovers, and native levels alone. It reads back the result and remembers only changes it owns. When the optional Dock scripting addition is loaded, `OmniHyprLayers` sends batched sublevel updates over `/tmp/omnihypr-dock-<uid>.socket` to `Dock.app`'s privileged SkyLight connection, and `Dock.app` automatically restores session-owned sublevels if OmniWM disconnects or exits. Without the Dock scripting addition (for example with full SIP enabled), direct sublevel writes work only for the owning process and rejected requests fall back cleanly to the existing focus and ordering path.

### Optional Dock scripting addition (`omnihypr-dock-sa`)

`HyprV/build.sh` bundles universal (`arm64` + `arm64e`) Dock scripting addition binaries into `OmniWM HyprV.app`:

- `Contents/MacOS/omnihypr-dock-sa` — loader and diagnostic CLI
- `Contents/Frameworks/libOmniHyprDockPayload.dylib` — Dock payload exposing a peer-UID-verified Unix socket scoped exclusively to window sublevel reads/writes

To enable Dock-backed window layering on Apple Silicon:

1. Partially disable SIP in macOS Recovery Mode (`csrutil enable --without fs --without debug --without nvram`) and enable third-party `arm64e` ABI (`sudo nvram boot-args=-arm64e_preview_abi`), then reboot.
2. Check status:
   ```bash
   "$HOME/Applications/OmniWM HyprV.app/Contents/MacOS/omnihypr-dock-sa" status
   ```
3. Load the payload into the running `Dock.app` (idempotent; re-run after `Dock` restarts):
   ```bash
   sudo "$HOME/Applications/OmniWM HyprV.app/Contents/MacOS/omnihypr-dock-sa" load
   ```
4. Optional passwordless reload rule for `/etc/sudoers.d/omnihypr-dock-sa`:
   ```bash
   "$HOME/Applications/OmniWM HyprV.app/Contents/MacOS/omnihypr-dock-sa" print-sudoers
   ```

On macOS 27 the manager watches the creation and destruction of the Mission Control spaces named `SpacesBarWindowController`. While any of them remain active, it cancels workspace previews and suspends automatic restacking.
