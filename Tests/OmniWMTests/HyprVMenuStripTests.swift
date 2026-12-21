// SPDX-License-Identifier: GPL-2.0-only
import AppKit
@testable import OmniWM
import XCTest

final class HyprVMenuStripTests: XCTestCase {
    private let screen = CGRect(x: 0, y: 0, width: 1470, height: 956)
    private let left = CGRect(x: 0, y: 924, width: 645.5, height: 32)

    func testCompactSelectionRemainsCircularThrough99() throws {
        let area = try XCTUnwrap(HyprVStripLayout.area(
            screen: screen, visible: CGRect(x: 0, y: 0, width: 1470, height: 923), left: left
        ))
        XCTAssertEqual(area.minX, 44)
        XCTAssertLessThanOrEqual(area.maxX, left.maxX)
        XCTAssertEqual(area.height, 33)
        let layout = HyprVStripLayout(area: area, count: 11, expanded: false)
        XCTAssertEqual(layout.step, 28)
        for number in 1 ... 99 {
            let index = number % 10
            let marker = layout.highlight(index, digits: String(number).count)
            XCTAssertEqual(marker.width, marker.height)
            XCTAssertEqual(marker.width, 23)
            XCTAssertTrue(layout.cell(index).contains(marker))
        }
        let wide = layout.highlight(10, digits: 3)
        XCTAssertGreaterThan(wide.width, wide.height)
        XCTAssertLessThan(wide.maxX, layout.dots.minX)
    }

    func testOpticalBalanceOnlyMovesAsymmetricPairsWithOne() {
        XCTAssertEqual(HyprVStripLayout.opticalOffset("10"), -0.5)
        XCTAssertEqual(HyprVStripLayout.opticalOffset("21"), 0.5)
        for label in ["1", "11", "88", "99", "100"] {
            XCTAssertEqual(HyprVStripLayout.opticalOffset(label), 0)
        }
    }

    func testNativeMenusExposedWithoutDotsRetriggeringAtSamePoint() {
        let area = CGRect(x: 44, y: 923, width: 601, height: 33)
        let closed = HyprVStripLayout(area: area, count: 11, expanded: false)
        let open = HyprVStripLayout(area: area, count: 11, expanded: true)
        XCTAssertTrue(area.contains(open.frame))
        XCTAssertLessThan(open.dots.maxX, closed.dots.minX)
        let title = HyprVMenuTitle(name: "File", left: 170, width: 42)
        XCTAssertTrue(open.fits([title]))
        XCTAssertEqual(title.rect(in: area).minX + area.minX, 224)
        XCTAssertGreaterThan(title.rect(in: area).minX, open.dots.maxX)
        XCTAssertFalse(open.fits([]))
        XCTAssertFalse(open.fits([HyprVMenuTitle(name: "Help", left: 565, width: 60)]))
        XCTAssertTrue(CGRect(origin: .zero, size: open.frame.size).contains(open.dots))
    }

    func testNativeExtrasKeepTheirActualHitAreasAndSkipCollapsedItemsAndActivities() {
        func slot(_ left: CGFloat, _ width: CGFloat, _ id: String) -> HyprVStatusSlot {
            HyprVStatusSlot(frame: CGRect(x: left, y: 4, width: width, height: 25), pid: 1,
                            identifier: id, label: "", value: "")
        }
        let region = CGRect(x: 645, y: 0, width: 825, height: 33)
        let activity = slot(853, 49, "live-activity-pill-music")
        let collapsed = slot(961, 36, "")
        let arrow = slot(979, 18, "menu-bar-overflow-indicator")
        let tray = slot(1003, 38, "")
        let wifi = slot(1210, 22, "com.apple.menuextra.wifi")
        let clock = slot(1286, 160, "com.apple.menuextra.clock")
        let other = slot(1500, 35, "")
        let items = [activity, collapsed, arrow, tray, wifi, clock, other]
        XCTAssertEqual(HyprVStatusSlot.extras(items, in: region), [collapsed])
        XCTAssertEqual(HyprVStatusSlot.visible(items, in: region), [arrow, tray, wifi, clock])
        let open = slot(979, 18, "menu-bar-overflow-indicator-expanded")
        XCTAssertTrue(HyprVStatusSlot.extras([collapsed, open, tray], in: region).isEmpty)
        XCTAssertEqual(HyprVStatusSlot.visible([collapsed, open, tray], in: region), [collapsed, open, tray])
        XCTAssertEqual(wifi.symbol, "wifi")
        XCTAssertTrue(clock.isClock)
    }

    func testWorkspaceCornersAndTilesHaveConcentricArcs() {
        let desktop = CGRect(x: -1470, y: 0, width: 1470, height: 923)
        for gap: CGFloat in [2, 10] {
            let tile = desktop.insetBy(dx: gap, dy: gap)
            for corner in HyprVWorkspaceCorner.allCases {
                for radius: CGFloat in [9, 16, 21] {
                    let mask = corner.frame(in: desktop, radius: radius, spacing: gap)
                    XCTAssertEqual(mask.width, radius + gap)
                    XCTAssertEqual(mask.height, mask.width)
                    XCTAssertEqual(corner.point(mask), corner.point(desktop))
                    let center = CGPoint(x: corner.left ? mask.maxX : mask.minX,
                                         y: corner.top ? mask.minY : mask.maxY)
                    XCTAssertEqual(center, corner.point(tile.insetBy(dx: radius, dy: radius)))
                }
            }
        }
    }

    func testHiddenMenuBarAndNarrowDisplaysAreLeftAlone() {
        XCTAssertNil(HyprVStripLayout.area(screen: screen, visible: screen, left: left))
        XCTAssertNil(HyprVStripLayout.area(
            screen: screen, visible: screen.insetBy(dx: 0, dy: 24),
            left: CGRect(x: 0, y: 932, width: 310, height: 24)
        ))
    }

    func testVisibleWorkspaceNamesMatchHyprlandBarRules() {
        // Occupied workspaces plus active empty workspace on another monitor, sorted numerically,
        // excluding special:* and viewflow-* workspaces.
        let snapshot: [(name: String, occupied: Bool, visible: Bool)] = [
            (name: "10", occupied: true, visible: false),
            (name: "1", occupied: true, visible: false),
            (name: "3", occupied: false, visible: false),
            (name: "5", occupied: true, visible: true),
            (name: "7", occupied: false, visible: true),
            (name: "special:sidechat_hidden", occupied: true, visible: true),
            (name: "viewflow-gui-1-underlay", occupied: true, visible: true),
            (name: "2", occupied: true, visible: false),
        ]
        XCTAssertEqual(
            HyprVStripLayout.visibleWorkspaceNames(workspaces: snapshot, active: "5"),
            ["1", "2", "5", "7", "10"]
        )

        // Switching to an empty workspace shows it immediately; leaving hides it again.
        let onEmpty = HyprVStripLayout.visibleWorkspaceNames(
            workspaces: [
                (name: "1", occupied: true, visible: false),
                (name: "2", occupied: true, visible: false),
                (name: "4", occupied: false, visible: true),
            ],
            active: "4"
        )
        XCTAssertEqual(onEmpty, ["1", "2", "4"])

        let afterLeavingEmpty = HyprVStripLayout.visibleWorkspaceNames(
            workspaces: [
                (name: "1", occupied: true, visible: true),
                (name: "2", occupied: true, visible: false),
                (name: "4", occupied: false, visible: false),
            ],
            active: "1"
        )
        XCTAssertEqual(afterLeavingEmpty, ["1", "2"])

        // When all workspaces are empty, the active workspace still appears.
        XCTAssertEqual(
            HyprVStripLayout.visibleWorkspaceNames(
                workspaces: [
                    (name: "1", occupied: false, visible: true),
                    (name: "2", occupied: false, visible: false),
                ],
                active: "1"
            ),
            ["1"]
        )
    }

    func testStatusSlotNormalizesTabbedSpeedReadoutsAndFiltersNarrowIconTitles() {
        XCTAssertEqual(HyprVStatusSlot.formattedTitle("\t0\tKB/s"), "0 KB/s")
        XCTAssertEqual(HyprVStatusSlot.formattedTitle("\t128\tKB/s"), "128 KB/s")
        XCTAssertEqual(HyprVStatusSlot.formattedTitle("\t1.25\tGB/s"), "1.25 GB/s")
        XCTAssertEqual(HyprVStatusSlot.formattedTitle("↑\t12\tKB/s\n↓\t34\tKB/s"), "↑ 12 KB/s\n↓ 34 KB/s")
        XCTAssertEqual(HyprVStatusSlot.formattedTitle(" \t \n "), "")

        let speedSlot = HyprVStatusSlot(
            frame: CGRect(x: 1020, y: 4, width: 82, height: 25),
            pid: 42,
            identifier: "",
            label: "",
            value: "",
            title: HyprVStatusSlot.formattedTitle("\t128\tKB/s")
        )
        XCTAssertEqual(speedSlot.displayText(forWidth: 82), "128 KB/s")

        let narrowAppIcon = HyprVStatusSlot(
            frame: CGRect(x: 1000, y: 4, width: 26, height: 25),
            pid: 43,
            identifier: "",
            label: "",
            value: "",
            title: "Quantumult X Launch Helper"
        )
        XCTAssertNil(narrowAppIcon.displayText(forWidth: 26))

        let shortTextSlot = HyprVStatusSlot(
            frame: CGRect(x: 1000, y: 4, width: 30, height: 25),
            pid: 44,
            identifier: "",
            label: "",
            value: "",
            title: "99%"
        )
        XCTAssertEqual(shortTextSlot.displayText(forWidth: 30), "99%")
    }

    func testStatusRailHandlesCollapsedIdentifiedAppsHelperIconsInputSourcesAndSystemControls() {
        let region = CGRect(x: 645, y: 0, width: 825, height: 33)
        let arrow = HyprVStatusSlot(
            frame: CGRect(x: 979, y: 4, width: 18, height: 25),
            pid: 1, identifier: "menu-bar-overflow-indicator", label: "", value: ""
        )
        let collapsedIdentified = HyprVStatusSlot(
            frame: CGRect(x: 961, y: 4, width: 32, height: 25),
            pid: 99, identifier: "Item-0", label: "", value: ""
        )
        let visibleItem = HyprVStatusSlot(
            frame: CGRect(x: 1020, y: 4, width: 80, height: 25),
            pid: 100, identifier: "com.example.speed", label: "", value: "", title: "42 KB/s"
        )
        XCTAssertEqual(HyprVStatusSlot.extras([collapsedIdentified, arrow, visibleItem], in: region), [collapsedIdentified])
        XCTAssertEqual(HyprVStatusSlot.visible([collapsedIdentified, arrow, visibleItem], in: region), [arrow, visibleItem])

        let helperURL = URL(fileURLWithPath: "/Applications/Quantumult X.app/Contents/PlugIns/Quantumult X Tunnel.appex/Contents/PlugIns/Quantumult X Launch Helper.app")
        XCTAssertEqual(HyprVStatusSlot.enclosingAppURL(for: helperURL)?.path, "/Applications/Quantumult X.app")

        XCTAssertEqual(HyprVStatusSlot.inputSourceBadge(for: "双拼 - 简体"), "双")
        XCTAssertEqual(HyprVStatusSlot.inputSourceBadge(for: "五笔型"), "五")
        XCTAssertEqual(HyprVStatusSlot.inputSourceBadge(for: "鼠须管"), "鼠")
        XCTAssertEqual(HyprVStatusSlot.inputSourceBadge(for: "Hiragana"), "あ")
        XCTAssertEqual(HyprVStatusSlot.inputSourceBadge(for: "Korean 2-Set"), "한")
        XCTAssertEqual(HyprVStatusSlot.inputSourceBadge(for: "British"), "ABC")

        let battery = HyprVStatusSlot(
            frame: CGRect(x: 1180, y: 4, width: 64, height: 25),
            pid: 1, identifier: "com.apple.menuextra.battery", label: "", value: "86%，正在充电"
        )
        XCTAssertEqual(battery.symbol, "battery.100.bolt")
        XCTAssertEqual(battery.batteryPercentageText, "86%")

        let wifiOff = HyprVStatusSlot(
            frame: CGRect(x: 1150, y: 4, width: 22, height: 25),
            pid: 1, identifier: "com.apple.menuextra.wifi", label: "Wi-Fi, Off", value: ""
        )
        XCTAssertEqual(wifiOff.symbol, "wifi.slash")

        let muted = HyprVStatusSlot(
            frame: CGRect(x: 1120, y: 4, width: 22, height: 25),
            pid: 1, identifier: "com.apple.menuextra.sound", label: "Sound", value: "0%"
        )
        XCTAssertEqual(muted.symbol, "speaker.slash.fill")

        let micPill = HyprVStatusSlot(
            frame: CGRect(x: 1090, y: 4, width: 26, height: 25),
            pid: 1, identifier: "av-module-pill-mic", label: "Microphone", value: ""
        )
        XCTAssertEqual(micPill.symbol, "mic.fill")
        XCTAssertEqual(micPill.avIndicatorColor, .systemOrange)
    }

    func testStatusRailUnpacksCollapsedExtrasIntoReclaimedNotchSpace() {
        let region = CGRect(x: 645, y: 0, width: 825, height: 33)
        let notchMinX: CGFloat = 830.5
        let activity = HyprVStatusSlot(
            frame: CGRect(x: 850, y: 4, width: 64, height: 25),
            pid: 1, identifier: "live-activity-pill-music", label: "", value: ""
        )
        let arrow = HyprVStatusSlot(
            frame: CGRect(x: 1025, y: 4, width: 18, height: 25),
            pid: 1, identifier: "menu-bar-overflow-indicator", label: "", value: ""
        )
        let wifi = HyprVStatusSlot(
            frame: CGRect(x: 1049, y: 4, width: 22, height: 25),
            pid: 1, identifier: "com.apple.menuextra.wifi", label: "", value: ""
        )
        let clock = HyprVStatusSlot(
            frame: CGRect(x: 1310, y: 4, width: 150, height: 25),
            pid: 1, identifier: "com.apple.menuextra.clock", label: "", value: ""
        )

        // 1. All 4 collapsed items fit easily in 831..1045 -> unpack all and hide the chevron.
        let fourCollapsed = (0 ..< 4).map { idx in
            HyprVStatusSlot(
                frame: CGRect(x: 1007 + CGFloat(idx), y: 4, width: 32, height: 25),
                pid: pid_t(200 + idx), identifier: "", label: "", value: ""
            )
        }
        let allFit = HyprVStatusSlot.layout(
            [activity] + fourCollapsed + [arrow, wifi, clock],
            in: region,
            minX: notchMinX
        )
        XCTAssertNil(allFit.overflowButtonFrame)
        XCTAssertTrue(allFit.overflowSlots.isEmpty)
        let unpackedFour = allFit.entries.filter(\.interactive)
        XCTAssertEqual(unpackedFour.map(\.slot.pid), [200, 201, 202, 203])
        XCTAssertGreaterThanOrEqual(unpackedFour.first?.frame.minX ?? 0, ceil(notchMinX))
        XCTAssertLessThan(unpackedFour.last?.frame.maxX ?? .greatestFiniteMagnitude, wifi.frame.minX)
        XCTAssertEqual(allFit.entries.filter { !$0.interactive }.map(\.slot), [wifi, clock])

        // 2. 10 collapsed items exceed 831..1045 -> rightmost pack on the bar, chevron moves left, remainder overflows.
        let tenCollapsed = (0 ..< 10).map { idx in
            HyprVStatusSlot(
                frame: CGRect(x: 1007 + CGFloat(idx) * 0.5, y: 4, width: 32, height: 25),
                pid: pid_t(300 + idx), identifier: "", label: "", value: ""
            )
        }
        let partial = HyprVStatusSlot.layout(
            [activity] + tenCollapsed + [arrow, wifi, clock],
            in: region,
            minX: notchMinX
        )
        let unpackedPartial = partial.entries.filter(\.interactive)
        XCTAssertEqual(unpackedPartial.count, 6)
        XCTAssertEqual(unpackedPartial.map(\.slot.pid), [304, 305, 306, 307, 308, 309])
        XCTAssertEqual(partial.overflowSlots.map(\.pid), [300, 301, 302, 303])
        let overflowFrame = try? XCTUnwrap(partial.overflowButtonFrame)
        XCTAssertNotNil(overflowFrame)
        XCTAssertGreaterThanOrEqual(overflowFrame?.minX ?? 0, ceil(notchMinX))
        XCTAssertLessThan(overflowFrame?.maxX ?? .greatestFiniteMagnitude, unpackedPartial.first?.frame.minX ?? 0)
        XCTAssertTrue(partial.entries.contains { $0.slot.identifier == "menu-bar-overflow-indicator" && $0.frame == overflowFrame })

        // 3. When no space exists left of the chevron, keep all collapsed items in overflow at the native chevron.
        let cramped = HyprVStatusSlot.layout(
            fourCollapsed + [arrow, wifi, clock],
            in: region,
            minX: 1020
        )
        XCTAssertTrue(cramped.entries.filter(\.interactive).isEmpty)
        XCTAssertEqual(cramped.overflowButtonFrame, arrow.frame)
        XCTAssertEqual(cramped.overflowSlots.map(\.pid), [200, 201, 202, 203])
    }
}
