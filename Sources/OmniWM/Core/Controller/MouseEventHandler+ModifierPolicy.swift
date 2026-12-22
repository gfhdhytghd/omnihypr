// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 OmniNull — https://github.com/OmniNull/OmniWM

import AppKit
import Foundation

extension MouseEventHandler {
    nonisolated static let relevantModifierFlags: CGEventFlags = [
        .maskAlternate,
        .maskShift,
        .maskControl,
        .maskCommand
    ]

    nonisolated static func modifierFlagsMatch(_ modifiers: CGEventFlags, required: CGEventFlags) -> Bool {
        modifiers.intersection(Self.relevantModifierFlags) == required
    }

    nonisolated static func isLeftOptionOnly(_ flags: CGEventFlags) -> Bool {
        let raw = flags.rawValue
        return raw & CGEventFlags.maskAlternate.rawValue != 0
            && raw & UInt64(NX_DEVICELALTKEYMASK) != 0
            && raw & UInt64(NX_DEVICERALTKEYMASK) == 0
    }
}
