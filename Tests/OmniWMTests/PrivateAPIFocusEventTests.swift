// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 OmniNull — https://github.com/OmniNull/OmniWM

import CoreGraphics
@testable import OmniWM
import XCTest

final class PrivateAPIFocusEventTests: XCTestCase {
    func testKeyWindowRecordsEncodeProtocolFields() {
        for windowId: UInt32 in [1, 0xA1B2_C3D4] {
            let records = KeyWindowEventRecord.pressAndRelease(windowId: windowId)
            XCTAssertEqual(records.count, 2)
            XCTAssertEqual(records[0][0x08], 0x01)
            XCTAssertEqual(records[1][0x08], 0x02)

            for bytes in records {
                XCTAssertEqual(bytes.count, 0x100)
                XCTAssertEqual(bytes[0x04], 0xF8)
                XCTAssertEqual(bytes[0x3A], 0x10)

                var decodedWindowId: UInt32 = 0
                withUnsafeMutableBytes(of: &decodedWindowId) { destination in
                    destination.copyBytes(from: bytes[0x3C ..< 0x3C + MemoryLayout<UInt32>.size])
                }
                XCTAssertEqual(decodedWindowId, windowId)
                XCTAssertTrue(bytes[0xF8...].allSatisfy { $0 == 0 })
                var decodedLocation = CGPoint.zero
                withUnsafeMutableBytes(of: &decodedLocation) { destination in
                    destination.copyBytes(from: bytes[0x20 ..< 0x20 + MemoryLayout<CGPoint>.size])
                }

                if #available(macOS 27, *) {
                    XCTAssertEqual(decodedLocation, CGPoint(x: -1_000_000, y: -1_000_000))
                    XCTAssertEqual(Array(bytes[0x10 ..< 0x20]), Array(bytes[0x20 ..< 0x30]))
                } else {
                    XCTAssertEqual(decodedLocation, CGPoint(x: 300_000, y: 300_000))
                }
                XCTAssertTrue(decodedLocation.x.isFinite)
                XCTAssertTrue(decodedLocation.y.isFinite)
            }
        }
    }

    func testSameAppFocusHandoffRecordsEncodeActivationProtocol() {
        let windowId: UInt32 = 0xA1B2_C3D4
        let cases = [
            (SameAppFocusHandoffEventRecord.deactivate(windowId: windowId), UInt8(0x02)),
            (SameAppFocusHandoffEventRecord.activate(windowId: windowId), UInt8(0x01))
        ]

        for (bytes, expectedState) in cases {
            XCTAssertEqual(bytes.count, 0x100)
            XCTAssertEqual(bytes[0x04], 0xF8)
            XCTAssertEqual(bytes[0x08], 0x0D)
            XCTAssertEqual(bytes[0x8A], expectedState)

            var decodedWindowId: UInt32 = 0
            withUnsafeMutableBytes(of: &decodedWindowId) { destination in
                destination.copyBytes(from: bytes[0x3C ..< 0x3C + MemoryLayout<UInt32>.size])
            }
            XCTAssertEqual(decodedWindowId, windowId)
            XCTAssertTrue(bytes[0xF8...].allSatisfy { $0 == 0 })
        }
    }
}
