// SPDX-License-Identifier: GPL-2.0-only
import Foundation
@testable import OmniWM
import XCTest

final class HyprVUpgradeTests: XCTestCase {
    func testUpgradeFromReleaseWithoutViewportSupport() throws {
        let input = #"{"active":"5","created":12.34,"views":{},"focus":{"pid":42,"windowId":64}}"#
        let saved = try JSONDecoder().decode(HyprVUpgrade.self, from: Data(input.utf8))
        XCTAssertEqual(saved.active, "5")
        XCTAssertEqual(saved.focus?.token, WindowToken(pid: 42, windowId: 64))
        XCTAssertTrue(saved.views.isEmpty)
        XCTAssertTrue(saved.predatesHandoff(Date(timeIntervalSince1970: 10)))
        XCTAssertFalse(saved.predatesHandoff(Date(timeIntervalSince1970: 13)))
        XCTAssertFalse(saved.predatesHandoff(nil))
    }

    func testViewportRestoresOnlyWithMatchingColumnOrderAndDisplay() throws {
        let first = HyprVUpgrade.Identity(WindowToken(pid: 10, windowId: 8))
        let second = HyprVUpgrade.Identity(WindowToken(pid: 20, windowId: 9))
        let frame = CGRect(x: 0, y: 0, width: 1470, height: 923)
        let view = HyprVUpgrade.View(columns: [[first], [second]], selected: second,
                                     index: 1, offset: -318.5, frame: frame)
        let data = try JSONEncoder().encode(view)
        let restored = try JSONDecoder().decode(HyprVUpgrade.View.self, from: data)
        XCTAssertTrue(restored.matches([[first], [second]], on: frame))
        XCTAssertEqual(restored.offset, -318.5)
        XCTAssertEqual(restored.selected, second)
        XCTAssertFalse(restored.matches([[second], [first]], on: frame))
        XCTAssertFalse(restored.matches([[first, second]], on: frame))
        XCTAssertFalse(restored.matches([[first], [second]], on: frame.insetBy(dx: 1, dy: 1)))
        XCTAssertFalse(restored.matches([[first]], on: frame))
    }
}
