// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 OmniNull — https://github.com/OmniNull/OmniWM

import AppKit
import Carbon
import CoreGraphics
@testable import OmniWM
import XCTest

final class HyprVLeftOptionTests: XCTestCase {
    private var leftAltFlags: UInt64 {
        CGEventFlags.maskAlternate.rawValue | UInt64(NX_DEVICELALTKEYMASK)
    }

    private var rightAltFlags: UInt64 {
        CGEventFlags.maskAlternate.rawValue | UInt64(NX_DEVICERALTKEYMASK)
    }

    func testRequiringLeftOptionSidesOnlyOptionAndRoutesToSidedTap() throws {
        let plainOption = try XCTUnwrap(KeySymbolMapper.fromHumanReadable("Option+Shift+O"))
        let restricted = plainOption.requiringLeftOption()
        XCTAssertEqual(restricted.sidedModifiers.side(for: UInt32(optionKey)), .left)
        XCTAssertEqual(restricted.sidedModifiers.side(for: UInt32(shiftKey)), .either)

        let leftAltLeftShift = leftAltFlags | CGEventFlags.maskShift.rawValue | UInt64(NX_DEVICELSHIFTKEYMASK)
        let leftAltRightShift = leftAltFlags | CGEventFlags.maskShift.rawValue | UInt64(NX_DEVICERSHIFTKEYMASK)
        let rightAltLeftShift = rightAltFlags | CGEventFlags.maskShift.rawValue | UInt64(NX_DEVICELSHIFTKEYMASK)
        let bothAltLeftShift = leftAltFlags | rightAltFlags | CGEventFlags.maskShift.rawValue | UInt64(NX_DEVICELSHIFTKEYMASK)

        XCTAssertTrue(CommandHotkeyTapMatcher.matches(restricted, keyCode: UInt32(kVK_ANSI_O), rawFlags: leftAltLeftShift))
        XCTAssertTrue(CommandHotkeyTapMatcher.matches(restricted, keyCode: UInt32(kVK_ANSI_O), rawFlags: leftAltRightShift))
        XCTAssertFalse(CommandHotkeyTapMatcher.matches(restricted, keyCode: UInt32(kVK_ANSI_O), rawFlags: rightAltLeftShift))
        XCTAssertFalse(CommandHotkeyTapMatcher.matches(restricted, keyCode: UInt32(kVK_ANSI_O), rawFlags: bothAltLeftShift))

        // Explicit Right Option bindings and non-Option bindings are preserved untouched.
        let explicitRight = try XCTUnwrap(KeySymbolMapper.fromHumanReadable("Right Option+O"))
        XCTAssertEqual(explicitRight.requiringLeftOption(), explicitRight)

        let commandOnly = try XCTUnwrap(KeySymbolMapper.fromHumanReadable("Command+Shift+O"))
        XCTAssertEqual(commandOnly.requiringLeftOption(), commandOnly)

        // Policy helper routes Option bindings to sideSpecificRegistrations only when HyprV is enabled.
        let toggleFullscreen = try XCTUnwrap(HotkeyBindingRegistry.makeBinding(id: "toggleFullscreen", binding: plainOption))
        let closeFocused = try XCTUnwrap(HotkeyBindingRegistry.makeBinding(id: "closeFocusedWindow", binding: commandOnly))
        let sampleBindings = [toggleFullscreen, closeFocused]
        let hyprVBindings = WMController.applyingHyprVLeftOptionPolicy(sampleBindings, hyprVEnabled: true)
        let plan = HotkeyCenter.registrationPlan(for: hyprVBindings)
        XCTAssertEqual(plan.sideSpecificRegistrations.map(\.command), [toggleFullscreen.command])
        XCTAssertEqual(plan.registrations.map(\.command), [closeFocused.command])

        let upstreamBindings = WMController.applyingHyprVLeftOptionPolicy(sampleBindings, hyprVEnabled: false)
        let upstreamPlan = HotkeyCenter.registrationPlan(for: upstreamBindings)
        XCTAssertTrue(upstreamPlan.sideSpecificRegistrations.isEmpty)
        XCTAssertEqual(upstreamPlan.registrations.count, 2)
    }

    func testWindowSwitcherOptionTabRequiresLeftOptionWhenEnabled() {
        var input = WindowSwitcherInput()
        input.requiresLeftOption = true

        // Right Option + Tab passes through to system/apps.
        let rightDecision = input.handle(
            type: .keyDown,
            keyCode: kVK_Tab,
            flags: CGEventFlags(rawValue: rightAltFlags),
            isRepeat: false,
            canBegin: true
        )
        XCTAssertFalse(rightDecision.consumed)
        XCTAssertNil(rightDecision.action)
        XCTAssertFalse(input.isActive)

        // Left Option + Tab begins switcher and commits when Left Option releases.
        let leftDecision = input.handle(
            type: .keyDown,
            keyCode: kVK_Tab,
            flags: CGEventFlags(rawValue: leftAltFlags),
            isRepeat: false,
            canBegin: true
        )
        XCTAssertTrue(leftDecision.consumed)
        XCTAssertEqual(leftDecision.action, .begin(reverse: false, scope: .allWorkspaces))
        XCTAssertTrue(input.isActive)

        let releaseDecision = input.handle(
            type: .flagsChanged,
            keyCode: kVK_Option,
            flags: CGEventFlags(rawValue: 0),
            isRepeat: false,
            canBegin: true
        )
        XCTAssertEqual(releaseDecision.action, .commit)
        XCTAssertFalse(input.isActive)

        _ = input.handle(
            type: .keyUp,
            keyCode: kVK_Tab,
            flags: CGEventFlags(rawValue: 0),
            isRepeat: false,
            canBegin: true
        )

        // Command + Tab still works normally.
        let cmdDecision = input.handle(
            type: .keyDown,
            keyCode: kVK_Tab,
            flags: .maskCommand,
            isRepeat: false,
            canBegin: true
        )
        XCTAssertTrue(cmdDecision.consumed)
        XCTAssertEqual(cmdDecision.action, .begin(reverse: false, scope: .activeWorkspace))
    }

    func testMouseEventHandlerIsLeftOptionOnly() {
        XCTAssertTrue(MouseEventHandler.isLeftOptionOnly(CGEventFlags(rawValue: leftAltFlags)))
        XCTAssertFalse(MouseEventHandler.isLeftOptionOnly(CGEventFlags(rawValue: rightAltFlags)))
        XCTAssertFalse(MouseEventHandler.isLeftOptionOnly(CGEventFlags(rawValue: leftAltFlags | rightAltFlags)))
        XCTAssertFalse(MouseEventHandler.isLeftOptionOnly(.maskAlternate))
    }
}
