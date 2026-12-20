// SPDX-License-Identifier: GPL-2.0-only
import CoreGraphics
@testable import OmniWM
import XCTest

final class HyprVFloatingOrderTests: XCTestCase {
    func testFocusedHubCanValidateTheCoveredFloatWithoutBeingRaised() {
        let ordered = [10, 20, 11, 21].map { window(UInt32($0)) }
        let moves = HyprVFloatingOrder.plan(ordered: ordered, tiles: [20, 21], floats: [10, 11])
        XCTAssertEqual(moves, [.init(window: 11, tile: 20)])
        let owners = HyprVFloatingOrder.focusOwners(
            for: moves, groups: [([20, 21], [10, 11]), ([30], [31])]
        )
        XCTAssertEqual(owners, [10, 11, 20, 21])
    }

    func testRestacksOnlyFloatsBehindTilesEvenWhenAnUnmanagedPanelIsInFront() {
        let ordered = [90, 10, 20, 11, 21, 12].map { window(UInt32($0)) }

        XCTAssertEqual(
            HyprVFloatingOrder.plan(ordered: ordered, tiles: [20, 21], floats: [10, 11, 12]),
            [.init(window: 11, tile: 20), .init(window: 12, tile: 20)]
        )
        let settled = [90, 10, 11, 12, 20, 21].map { window(UInt32($0)) }
        XCTAssertTrue(HyprVFloatingOrder.plan(ordered: settled, tiles: [20, 21], floats: [10, 11, 12]).isEmpty)
    }

    func testPreservesNativeLevelsAndAttachedWindows() {
        let ordered = [
            window(20), window(11, parent: 20), window(12, level: 3),
            window(13, modal: true), window(14), window(91, parent: 14), window(15)
        ]

        XCTAssertEqual(
            HyprVFloatingOrder.plan(ordered: ordered, tiles: [20], floats: [11, 12, 13, 14, 15]),
            [.init(window: 15, tile: 20)]
        )
    }

    func testCoveredChecksEveryTileWhenAnotherFloatOwnsFocus() {
        let bounds = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let rows = [window(1, frame: bounds), window(2, frame: bounds),
                    window(3, frame: bounds), window(4, frame: bounds)]
        XCTAssertEqual(HyprVFloatingOrder.covered(
            ordered: rows, tiles: [2, 3], floats: [1, 4], bounds: bounds
        ), [4])
    }

    func testCoveredSkipsParkedOnlyOverlapAndNativeChildren() {
        let bounds = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let rows = [
            window(2, frame: bounds.offsetBy(dx: 500, dy: 0)),
            window(3, frame: bounds.offsetBy(dx: 1000, dy: 0)),
            window(4, frame: bounds), window(5, parent: 4, frame: bounds),
            window(6, level: 3, frame: bounds), window(7, modal: true, frame: bounds),
            window(8, frame: bounds.offsetBy(dx: -500, dy: 0))
        ]
        XCTAssertTrue(HyprVFloatingOrder.covered(
            ordered: rows, tiles: [2], floats: [3, 4, 5, 6, 7, 8], bounds: bounds
        ).isEmpty)
    }

    func testRepairPreservesUpperFloatAndDoesNotRaiseTile() {
        let rows = [window(1), window(2), window(3), window(4), window(5, parent: 4)]
        XCTAssertEqual(HyprVFloatingOrder.repairOrder(
            ordered: rows, floats: [1, 3, 4, 5], covered: [3, 4], owner: 2
        ), [3, 1])
        XCTAssertEqual(HyprVFloatingOrder.repairOrder(
            ordered: rows, floats: [1, 3], covered: [3], owner: 1
        ), [3])
    }

    func testActivationFeedbackCannotRepeatHandoffUntilClickOrStableRecovery() {
        var gate = HyprVFloatingOrder.RepairGate()
        gate.observe(click: 1, clear: false, now: 0)
        gate.record([1, 2])
        gate.observe(click: 1, clear: true, now: 0.05)
        gate.observe(click: 1, clear: false, now: 0.1)
        XCTAssertFalse(gate.allows(1))
        gate.observe(click: 1, clear: false, now: 0.16)
        XCTAssertTrue(gate.allows(1))
        XCTAssertTrue(gate.isRetry(1))
        gate.record([1])
        gate.observe(click: 1, clear: false, now: 2)
        XCTAssertFalse(gate.allows(1))
        XCTAssertTrue(gate.allows(3))
        gate.observe(click: 2, clear: false, now: 2.1)
        XCTAssertTrue(gate.allows(1))
        gate.record([1])
        gate.observe(click: 2, clear: true, now: 2.2)
        gate.observe(click: 2, clear: true, now: 2.7)
        XCTAssertTrue(gate.allows(1))
    }

    func testRepairLeavesUnrelatedPanelsAloneAndPreservesOverlapChain() {
        let frame = CGRect(x: 0, y: 0, width: 100, height: 100)
        let rows = [window(1, frame: frame.offsetBy(dx: 300, dy: 0)),
                    window(2, frame: frame.offsetBy(dx: 140, dy: 0)),
                    window(3, frame: frame.offsetBy(dx: 70, dy: 0)),
                    window(4, frame: frame), window(5, frame: frame)]
        XCTAssertEqual(HyprVFloatingOrder.repairOrder(
            ordered: rows, floats: [1, 2, 3, 5], covered: [5], owner: 4
        ), [5, 3, 2])
    }

    func testOnlyRepeatedInversionsCanStartFocusRecovery() {
        let old = HyprVFloatingOrder.Move(window: 4, tile: 2)
        let new = HyprVFloatingOrder.Move(window: 4, tile: 3)
        XCTAssertTrue(HyprVFloatingOrder.confirmedMoves([old], after: []).isEmpty)
        XCTAssertTrue(HyprVFloatingOrder.confirmedMoves([], after: [old]).isEmpty)
        XCTAssertTrue(HyprVFloatingOrder.confirmedMoves([new], after: [old]).isEmpty)
        XCTAssertEqual(HyprVFloatingOrder.confirmedMoves([old, new], after: [old]), [old])
    }

    func testCancelledPassCannotRestoreFocusAfterResume() throws {
        var pass = HyprVFloatingOrder.OrderPass()
        let old = try XCTUnwrap(pass.begin())
        pass.invalidate()
        let fresh = try XCTUnwrap(pass.begin())
        XCTAssertEqual(pass.finish(old), .discarded)
        XCTAssertEqual(pass.finish(fresh), .verify)
        XCTAssertEqual(pass.finish(fresh), .discarded)
    }

    func testOrderingBurstCoalescesIntoOneFreshSample() throws {
        var pass = HyprVFloatingOrder.OrderPass()
        let ticket = try XCTUnwrap(pass.begin())
        for _ in 0 ..< 20 { XCTAssertNil(pass.begin()) }
        XCTAssertEqual(pass.finish(ticket), .resample)
        let fresh = try XCTUnwrap(pass.begin())
        XCTAssertEqual(pass.finish(fresh), .verify)
    }

    func testMissionControlResetDiscardsAllDisplayIDs() {
        var state = GoldenGateOverview()
        for id: UInt64 in [1, 2] { state.update(id: id, created: true, type: 3, name: "SpacesBarWindowController") }
        XCTAssertTrue(state.active)
        state.reset()
        XCTAssertFalse(state.active)
        state.update(id: 3, created: true, type: 3, name: "SpacesBarWindowController")
        state.update(id: 1, created: false, type: 0, name: nil)
        XCTAssertTrue(state.active)
        state.update(id: 3, created: false, type: 0, name: nil)
        XCTAssertFalse(state.active)
    }

    private func window(
        _ id: UInt32,
        level: Int32 = 0,
        parent: UInt32 = 0,
        modal: Bool = false,
        frame: CGRect = .zero
    ) -> WindowServerInfo {
        WindowServerInfo(
            id: id, pid: 100, level: level, frame: frame,
            tags: modal ? 0x8000_0000 : 0, parentId: parent
        )
    }
}
