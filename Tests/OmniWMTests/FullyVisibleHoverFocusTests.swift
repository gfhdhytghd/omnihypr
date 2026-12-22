// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 OmniNull — https://github.com/OmniNull/OmniWM

import AppKit
import CoreGraphics
import QuartzCore
@testable import OmniWM
import XCTest

@MainActor
final class FullyVisibleHoverFocusTests: XCTestCase {
    private final class FocusRecorder {
        var tokens: [WindowToken] = []
        var appliedFrames: [Int: CGRect] = [:]
    }

    @MainActor private struct Fixture {
        let controller: WMController
        let workspaceId: WorkspaceDescriptor.ID
        let monitor: Monitor
        let target: NiriWindow
        let recorder: FocusRecorder

        func hover(frame: CGRect, renderedFrame: CGRect? = nil, exactId: Bool) {
            target.frame = frame
            target.renderedFrame = renderedFrame ?? frame
            recorder.appliedFrames[target.token.windowId] = renderedFrame ?? frame
            controller.mouseEventHandler.dispatchMouseMoved(
                at: (target.renderedFrame ?? frame).intersection(monitor.frame).center,
                windowIdUnderPointer: exactId ? target.token.windowId : nil
            )
        }
    }

    func testRejectsPartialWindowsAtEveryEdgeThroughBothHoverRoutes() throws {
        let frames = [
            CGRect(x: -40, y: 100, width: 300, height: 200),
            CGRect(x: 800, y: 100, width: 300, height: 200),
            CGRect(x: 300, y: -40, width: 300, height: 200),
            CGRect(x: 300, y: 700, width: 300, height: 200)
        ]
        for exactId in [false, true] {
            for frame in frames {
                try withFixture { fixture in
                    let before = fixture.controller.workspaceManager.niriViewportState(for: fixture.workspaceId)
                    fixture.hover(frame: frame, exactId: exactId)
                    XCTAssertTrue(fixture.recorder.tokens.isEmpty)
                    XCTAssertNil(fixture.controller.mouseEventHandler.latestFocusFollowsMouseToken())
                    XCTAssertNil(fixture.controller.intentLedger.activeManagedRequest)
                    XCTAssertEqual(
                        fixture.controller.workspaceManager.niriViewportState(for: fixture.workspaceId), before
                    )
                }
            }
        }
    }

    func testFullyVisibleWindowsIncludingExactScreenBoundsStillFocus() throws {
        for exactId in [false, true] {
            for frame in [
                CGRect(x: 400, y: 100, width: 300, height: 200),
                CGRect(x: 0, y: 0, width: 1_000, height: 800)
            ] {
                try withFixture { fixture in
                    fixture.hover(frame: frame, exactId: exactId)
                    XCTAssertEqual(fixture.recorder.tokens, [fixture.target.token])
                    XCTAssertEqual(fixture.controller.intentLedger.activeManagedRequest?.origin, .focusFollowsMouse)
                    XCTAssertEqual(
                        fixture.controller.mouseEventHandler.latestFocusFollowsMouseToken(), fixture.target.token
                    )
                }
            }
        }
    }

    func testVisibilityUsesRenderedCoordinatesAfterViewportTranslation() throws {
        let visible = CGRect(x: 400, y: 100, width: 300, height: 200)
        let partial = CGRect(x: 800, y: 100, width: 300, height: 200)
        for exactId in [false, true] {
            for (canonical, rendered) in [(partial, visible), (visible, partial)] {
                try withFixture { fixture in
                    fixture.hover(frame: canonical, renderedFrame: rendered, exactId: exactId)
                    if rendered == visible {
                        XCTAssertEqual(fixture.recorder.tokens, [fixture.target.token])
                        XCTAssertEqual(
                            fixture.controller.mouseEventHandler.latestFocusFollowsMouseToken(), fixture.target.token
                        )
                    } else {
                        XCTAssertTrue(fixture.recorder.tokens.isEmpty)
                        XCTAssertNil(fixture.controller.mouseEventHandler.latestFocusFollowsMouseToken())
                    }
                }
            }
        }
    }

    func testFullyVisibleWindowBeforeFirstRenderedFrameStillFocuses() throws {
        for exactId in [false, true] {
            try withFixture { fixture in
                let frame = CGRect(x: 400, y: 100, width: 300, height: 200)
                fixture.target.frame = frame
                fixture.target.renderedFrame = nil
                fixture.recorder.appliedFrames[fixture.target.token.windowId] = frame
                fixture.controller.mouseEventHandler.dispatchMouseMoved(
                    at: frame.center, windowIdUnderPointer: exactId ? fixture.target.token.windowId : nil
                )
                XCTAssertEqual(fixture.recorder.tokens, [fixture.target.token])
                XCTAssertEqual(
                    fixture.controller.mouseEventHandler.latestFocusFollowsMouseToken(),
                    fixture.target.token
                )
            }
        }
    }

    func testDisablingSettingRestoresPartialWindowHoverImmediately() throws {
        for exactId in [false, true] {
            try withFixture { fixture in
                let frame = CGRect(x: 800, y: 100, width: 300, height: 200)
                fixture.hover(frame: frame, exactId: exactId)
                XCTAssertTrue(fixture.recorder.tokens.isEmpty)
                fixture.controller.settings.focus.followsMouseOnlyFullyVisible = false
                fixture.hover(frame: frame, exactId: exactId)
                XCTAssertEqual(fixture.recorder.tokens, [fixture.target.token])
            }
        }
    }

    func testHoverLandingUsesPacingAndReplaysDeferredHoverBeforeFocus() throws {
        try withFixture(hyprVEnabled: true) { fixture in
            let controller = fixture.controller
            let handler = controller.niriLayoutHandler
            controller.motionPolicy.animationsEnabled = true
            controller.layoutRefreshController.displayLinkActivationForTests = { _ in true }
            controller.workspaceManager.withNiriViewportState(for: fixture.workspaceId) { state in
                state.animateToOffset(state.viewOffset + 300, motion: .enabled, scale: 2)
            }
            defer { handler.cancelLanding() }

            XCTAssertTrue(handler.deferWhileScrolling(fixture.target, in: fixture.workspaceId, origin: .focusFollowsMouse))
            XCTAssertTrue(handler.hasPendingHoverLanding(for: fixture.target.token))
            XCTAssertTrue(handler.hasPendingLanding(in: fixture.workspaceId))
            XCTAssertFalse(handler.shouldFinishLandingBeforeHoverReplay(in: fixture.workspaceId))
            XCTAssertTrue(fixture.recorder.tokens.isEmpty)

            XCTAssertTrue(handler.deferWhileScrolling(fixture.target, in: fixture.workspaceId, origin: .pointerHover))
            XCTAssertTrue(handler.shouldFinishLandingBeforeHoverReplay(in: fixture.workspaceId))
            XCTAssertTrue(fixture.recorder.tokens.isEmpty)
        }
    }

    func testUsesTargetWorkspaceMonitorWithNegativeOrigin() throws {
        let origin = CGPoint(x: -1_000, y: -800)
        for exactId in [false, true] {
            try withFixture(origin: origin) { fixture in
                let frame = CGRect(x: -600, y: -700, width: 300, height: 200)
                fixture.hover(frame: frame, exactId: exactId)
                XCTAssertEqual(fixture.recorder.tokens, [fixture.target.token])
            }
            try withFixture(origin: origin) { fixture in
                let frame = CGRect(x: -100, y: -700, width: 300, height: 200)
                fixture.hover(frame: frame, exactId: exactId)
                XCTAssertTrue(fixture.recorder.tokens.isEmpty)
            }
        }
    }

    func testProgrammaticFocusCanStillRevealPartialWindow() throws {
        try withFixture { fixture in
            fixture.hover(frame: CGRect(x: 800, y: 100, width: 300, height: 200), exactId: true)
            XCTAssertTrue(fixture.recorder.tokens.isEmpty)
            fixture.controller.focusWindow(fixture.target.token)
            XCTAssertEqual(fixture.recorder.tokens, [fixture.target.token])
            XCTAssertEqual(fixture.controller.intentLedger.activeManagedRequest?.origin, .keyboardOrProgrammatic)
        }
    }

    func testClickOnPartialWindowStillPassesThroughAndRecordsFocusIntent() throws {
        try withFixture { fixture in
            let frame = CGRect(x: 800, y: 100, width: 300, height: 200)
            fixture.hover(frame: frame, exactId: true)
            XCTAssertTrue(fixture.recorder.tokens.isEmpty)
            let consumed = fixture.controller.mouseEventHandler.dispatchMouseDown(
                at: frame.intersection(fixture.monitor.frame).center, modifiers: [],
                windowIdUnderPointer: fixture.target.token.windowId
            )
            XCTAssertFalse(consumed)
            XCTAssertTrue(fixture.controller.axEventHandler.hasRecentMouseFocusIntent(for: fixture.target.token))
        }
    }

    func testMissingGeometryDoesNotFocusAnExactWindowId() throws {
        try withFixture { fixture in
            fixture.target.frame = nil
            fixture.target.renderedFrame = nil
            fixture.controller.mouseEventHandler.dispatchMouseMoved(
                at: CGPoint(x: 500, y: 200), windowIdUnderPointer: fixture.target.token.windowId
            )
            XCTAssertTrue(fixture.recorder.tokens.isEmpty)
            XCTAssertNil(fixture.controller.mouseEventHandler.latestFocusFollowsMouseToken())
        }
    }

    func testDwindleHoverIsUnaffected() throws {
        for exactId in [false, true] {
            try withFixture { fixture in
                let controller = fixture.controller
                controller.settings.workspaces.configurations = controller.settings.workspaces.configurations.map {
                    $0.name == "1" ? $0.with(layoutType: .dwindle) : $0
                }
                let engine = DwindleLayoutEngine()
                engine.animationClock = controller.animationClock
                controller.dwindleEngine = engine
                _ = engine.addWindow(token: fixture.target.token, to: fixture.workspaceId, activeWindowFrame: nil)
                let frame = try XCTUnwrap(engine.calculateLayout(
                    for: fixture.workspaceId, screen: fixture.monitor.frame
                )[fixture.target.token])
                controller.mouseEventHandler.dispatchMouseMoved(
                    at: frame.center, windowIdUnderPointer: exactId ? fixture.target.token.windowId : nil
                )
                XCTAssertEqual(fixture.recorder.tokens, [fixture.target.token])
            }
        }
    }

    func testSettledNiriLayoutRejectsPartialAndParkedColumnsInBothOrientations() throws {
        for orientation in [Monitor.Orientation.horizontal, .vertical] {
            for fraction in [0.7, 1.0] {
                for exactId in [false, true] {
                    try withFixture { fixture in
                        let controller = fixture.controller
                        let engine = try XCTUnwrap(controller.niriEngine)
                        controller.settings.monitors.updateOrientationSettings(
                            MonitorOrientationSettings(
                                monitorName: fixture.monitor.name,
                                monitorDisplayId: fixture.monitor.displayId,
                                orientation: orientation
                            ),
                            for: fixture.monitor
                        )
                        let workingFrame = controller.niriWorkingFrame(for: fixture.monitor)
                        let span = orientation == .horizontal ? workingFrame.width : workingFrame.height
                        for column in engine.columns(in: fixture.workspaceId) {
                            column.width = .fixed(span * fraction)
                            column.cachedWidth = span * fraction
                            column.height = .fixed(span * fraction)
                            column.cachedHeight = span * fraction
                        }
                        let before = controller.workspaceManager.niriViewportState(for: fixture.workspaceId)
                        let gap = controller.innerGap(for: fixture.monitor)
                        _ = engine.calculateLayout(
                            state: before, workspaceId: fixture.workspaceId,
                            monitorFrame: workingFrame, screenFrame: fixture.monitor.frame,
                            gaps: (horizontal: gap, vertical: gap), orientation: orientation, isSettled: true
                        )
                        let canonical = try XCTUnwrap(fixture.target.frame)
                        let rendered = try XCTUnwrap(fixture.target.renderedFrame)
                        XCTAssertFalse(fixture.monitor.frame.contains(canonical))
                        XCTAssertFalse(rendered.intersection(fixture.monitor.frame).isEmpty)
                        fixture.hover(frame: canonical, renderedFrame: rendered, exactId: exactId)
                        XCTAssertTrue(fixture.recorder.tokens.isEmpty)
                        XCTAssertNotEqual(
                            controller.mouseEventHandler.latestFocusFollowsMouseToken(),
                            fixture.target.token
                        )
                        XCTAssertEqual(controller.workspaceManager.niriViewportState(for: fixture.workspaceId), before)
                    }
                }
            }
        }
    }

    func testTwoVisibleHalfSizeColumnsFocusAfterScrollingPastEarlierColumns() throws {
        for orientation in [Monitor.Orientation.horizontal, .vertical] {
            for exactId in [false, true] {
                try withFixture { fixture in
                    let controller = fixture.controller
                    let engine = try XCTUnwrap(controller.niriEngine)
                    let manager = controller.workspaceManager
                    controller.settings.monitors.updateOrientationSettings(
                        MonitorOrientationSettings(
                            monitorName: fixture.monitor.name, monitorDisplayId: fixture.monitor.displayId,
                            orientation: orientation
                        ),
                        for: fixture.monitor
                    )
                    var previous = fixture.target
                    var added: [NiriWindow] = []
                    for index in 0 ..< 2 {
                        let token = WindowToken(pid: pid_t(986_110 + index), windowId: 986_210 + index)
                        _ = WindowAdmissionTestSupport.track(token, in: fixture.workspaceId, controller: controller)
                        previous = engine.addWindow(
                            token: token, to: fixture.workspaceId, afterSelection: previous.id
                        )
                        added.append(previous)
                    }
                    let workingFrame = controller.niriWorkingFrame(for: fixture.monitor)
                    let gap = controller.innerGap(for: fixture.monitor)
                    let span = orientation == .horizontal ? workingFrame.width : workingFrame.height
                    let halfSpan = (span - 3 * gap) / 2
                    for column in engine.columns(in: fixture.workspaceId) {
                        column.width = .fixed(halfSpan)
                        column.cachedWidth = halfSpan
                        column.height = .fixed(halfSpan)
                        column.cachedHeight = halfSpan
                    }
                    let state = ViewportState(
                        activeColumnIndex: 2, viewOffset: -gap, selectedNodeId: added[0].id
                    )
                    manager.updateNiriViewportState(state, for: fixture.workspaceId)
                    XCTAssertTrue(manager.confirmManagedFocus(
                        added[0].token, in: fixture.workspaceId, activateWorkspaceOnMonitor: false
                    ))
                    _ = engine.calculateLayout(
                        state: state, workspaceId: fixture.workspaceId,
                        monitorFrame: workingFrame, screenFrame: fixture.monitor.frame,
                        gaps: (horizontal: gap, vertical: gap), orientation: orientation, isSettled: true
                    )
                    let target = added[1]
                    XCTAssertFalse(fixture.monitor.frame.contains(try XCTUnwrap(target.frame)))
                    XCTAssertTrue(fixture.monitor.frame.contains(try XCTUnwrap(added[0].renderedFrame)))
                    let rendered = try XCTUnwrap(target.renderedFrame)
                    XCTAssertTrue(fixture.monitor.frame.contains(rendered))
                    fixture.recorder.appliedFrames[target.token.windowId] = rendered
                    controller.mouseEventHandler.dispatchMouseMoved(
                        at: rendered.center, windowIdUnderPointer: exactId ? target.token.windowId : nil
                    )
                    XCTAssertEqual(fixture.recorder.tokens, [target.token])
                    XCTAssertEqual(controller.mouseEventHandler.latestFocusFollowsMouseToken(), target.token)
                }
            }
        }
    }

    func testPartiallyOffscreenFloatingWindowStillFocuses() throws {
        try withFixture { fixture in
            let token = WindowToken(pid: 986_103, windowId: 986_203)
            let manager = fixture.controller.workspaceManager
            _ = manager.addWindow(
                WindowAdmissionTestSupport.axRef(for: token), pid: token.pid, windowId: token.windowId,
                to: fixture.workspaceId, mode: .floating
            )
            let frame = CGRect(x: 800, y: 100, width: 300, height: 200)
            manager.updateFloatingGeometry(frame: frame, for: token)
            fixture.controller.mouseEventHandler.dispatchMouseMoved(
                at: frame.intersection(fixture.monitor.frame).center, windowIdUnderPointer: token.windowId
            )
            XCTAssertEqual(fixture.recorder.tokens, [token])
        }
    }

    func testAppliedPlacementWinsWhileNewLayoutIsAwaitingFrameWrite() throws {
        let visible = CGRect(x: 600, y: 100, width: 300, height: 200)
        let partial = CGRect(x: 800, y: 100, width: 300, height: 200)
        for exactId in [false, true] {
            for (applied, planned) in [(partial, visible), (visible, partial)] {
                try withFixture { fixture in
                    let controller = fixture.controller
                    fixture.target.frame = planned
                    fixture.target.renderedFrame = planned
                    fixture.recorder.appliedFrames[fixture.target.token.windowId] = applied
                    controller.axManager.confirmFrameWrite(for: fixture.target.token.windowId, frame: applied)
                    let entry = try XCTUnwrap(controller.workspaceManager.entry(for: fixture.target.token))
                    let reference = try XCTUnwrap(entry.axRef)
                    XCTAssertNotNil(controller.axManager.stageFrameWrite(for: .init(
                        pid: entry.pid, window: reference, frame: planned
                    )))
                    defer {
                        controller.axManager.cancelPendingFrameJobs(
                            [(pid: entry.pid, windowId: entry.windowId)], reason: "test"
                        )
                    }
                    controller.mouseEventHandler.dispatchMouseMoved(
                        at: CGPoint(x: 850, y: 200),
                        windowIdUnderPointer: exactId ? entry.windowId : nil
                    )
                    if applied == visible {
                        XCTAssertEqual(fixture.recorder.tokens, [fixture.target.token])
                        XCTAssertEqual(
                            controller.mouseEventHandler.latestFocusFollowsMouseToken(),
                            fixture.target.token
                        )
                    } else {
                        XCTAssertTrue(fixture.recorder.tokens.isEmpty)
                        XCTAssertNil(controller.mouseEventHandler.latestFocusFollowsMouseToken())
                    }
                }
            }
        }
    }

    func testFallbackHitTestingUsesAppliedPositionInsteadOfFutureLayoutPosition() throws {
        try withFixture { fixture in
            fixture.target.frame = CGRect(x: 800, y: 100, width: 300, height: 200)
            fixture.target.renderedFrame = fixture.target.frame
            fixture.recorder.appliedFrames[fixture.target.token.windowId] = CGRect(
                x: 400, y: 100, width: 300, height: 200
            )
            fixture.controller.mouseEventHandler.dispatchMouseMoved(at: CGPoint(x: 500, y: 200))
            XCTAssertEqual(fixture.recorder.tokens, [fixture.target.token])
            XCTAssertEqual(fixture.controller.mouseEventHandler.latestFocusFollowsMouseToken(), fixture.target.token)
        }
    }

    func testFallbackAfterFirstHitOnlyReadsBoundsForFullscreenWindows() throws {
        for fullscreen in [false, true] {
            try withFixture { fixture in
                let focused = try XCTUnwrap(fixture.controller.workspaceManager.nativeManagedFocusToken)
                let mouse = fixture.controller.mouseEventHandler
                let frame = fixture.monitor.frame
                if fullscreen { fixture.target.sizingMode = .fullscreen }
                var reads: [Int] = []
                mouse.nativeWindowFrameProvider = { ref in
                    reads.append(ref.windowId)
                    return frame
                }

                mouse.dispatchMouseMoved(at: frame.center)

                let target = fixture.target.token
                XCTAssertEqual(fixture.recorder.tokens, fullscreen ? [target] : [])
                if !fullscreen { XCTAssertEqual(reads, [focused.windowId]) }
                reads.removeAll()
                XCTAssertEqual(mouse.latestFocusFollowsMouseToken(), fullscreen ? target : focused)
                XCTAssertEqual(reads, fullscreen ? [focused.windowId, target.windowId] : [focused.windowId])
            }
        }
    }

    func testMissingAppliedBoundsDoesNotTrustLayoutOrCachedPlacement() throws {
        for exactId in [false, true] {
            try withFixture { fixture in
                let visible = CGRect(x: 400, y: 100, width: 300, height: 200)
                fixture.target.frame = visible
                fixture.target.renderedFrame = visible
                fixture.controller.axManager.confirmFrameWrite(for: fixture.target.token.windowId, frame: visible)
                fixture.controller.mouseEventHandler.dispatchMouseMoved(
                    at: visible.center, windowIdUnderPointer: exactId ? fixture.target.token.windowId : nil
                )
                XCTAssertTrue(fixture.recorder.tokens.isEmpty)
                XCTAssertNil(fixture.controller.mouseEventHandler.latestFocusFollowsMouseToken())
            }
        }
    }

    func testExactTargetThatHasMovedAwayFromPointerDoesNotFocus() throws {
        try withFixture { fixture in
            let oldFrame = CGRect(x: 400, y: 100, width: 300, height: 200)
            fixture.target.frame = oldFrame
            fixture.target.renderedFrame = oldFrame
            fixture.recorder.appliedFrames[fixture.target.token.windowId] = oldFrame.offsetBy(dx: 0, dy: 300)
            fixture.controller.mouseEventHandler.dispatchMouseMoved(
                at: oldFrame.center, windowIdUnderPointer: fixture.target.token.windowId
            )
            XCTAssertTrue(fixture.recorder.tokens.isEmpty)
            XCTAssertNil(fixture.controller.mouseEventHandler.latestFocusFollowsMouseToken())
        }
    }

    func testDefaultModeDoesNotQueryAppliedBounds() throws {
        try withFixture { fixture in
            fixture.controller.settings.focus.followsMouseOnlyFullyVisible = false
            var queries = 0
            fixture.controller.mouseEventHandler.nativeWindowFrameProvider = { _ in
                queries += 1
                return nil
            }
            fixture.hover(frame: CGRect(x: 400, y: 100, width: 300, height: 200), exactId: false)
            XCTAssertEqual(fixture.recorder.tokens, [fixture.target.token])
            XCTAssertEqual(queries, 0)
        }
    }

    func testHoveringTheFocusedExactWindowSkipsHitTestingAndKeepsTheSample() throws {
        try withFixture { fixture in
            let focused = try XCTUnwrap(fixture.controller.workspaceManager.nativeManagedFocusToken)
            let mouse = fixture.controller.mouseEventHandler
            let registry = fixture.controller.ownedWindowRegistry
            let frame = fixture.monitor.frame
            var hitTests = 0
            registry.registerWindowNumber(
                surfaceId: "focused-hover-overlay",
                policy: SurfacePolicy(
                    kind: .utility, hitTestPolicy: .interactive,
                    capturePolicy: .excluded, suppressesManagedFocusRecovery: false
                ),
                windowNumber: 986_299,
                frameProvider: {
                    hitTests += 1
                    return .zero
                },
                visibilityProvider: { true }
            )
            defer { registry.unregister(surfaceId: "focused-hover-overlay") }
            var queries = 0
            mouse.nativeWindowFrameProvider = { _ in
                queries += 1
                return frame
            }
            for fullyVisible in [false, true] {
                fixture.controller.settings.focus.followsMouseOnlyFullyVisible = fullyVisible
                mouse.dispatchMouseMoved(at: frame.center, windowIdUnderPointer: focused.windowId)
            }
            XCTAssertEqual(hitTests, 0)
            XCTAssertEqual(queries, 0)
            XCTAssertTrue(fixture.recorder.tokens.isEmpty)
            XCTAssertEqual(mouse.latestFocusFollowsMouseToken(), focused)
            XCTAssertEqual(hitTests, 1)
            XCTAssertEqual(queries, 1)
        }
    }

    private func withFixture(
        origin: CGPoint = .zero,
        hyprVEnabled: Bool = false,
        _ body: (Fixture) throws -> Void
    ) throws {
        let recorder = FocusRecorder()
        let controller = WindowAdmissionTestSupport.controller(
            prefix: "FullyVisibleHoverFocusTests",
            windowFocusOperations: WindowFocusOperations(
                activateApp: { _ in },
                focusSpecificWindow: { pid, windowId, _ in
                    recorder.tokens.append(WindowToken(pid: pid, windowId: Int(windowId)))
                },
                raiseWindow: { _ in }
            )
        )
        defer { controller.layoutRefreshController.resetState() }
        controller.settings.focus.followsMouseOnlyFullyVisible = true
        controller.mouseEventHandler.nativeWindowFrameProvider = { recorder.appliedFrames[$0.windowId] }
        controller.settings.niri.centerFocusedColumn = .never
        controller.motionPolicy.animationsEnabled = false
        let frame = CGRect(origin: origin, size: CGSize(width: 1_000, height: 800))
        let monitor = Monitor(
            id: .init(displayId: 986_001), displayId: 986_001,
            frame: frame, visibleFrame: frame, hasNotch: false, name: "Hover Target"
        )
        let other = Monitor(
            id: .init(displayId: 986_002), displayId: 986_002,
            frame: CGRect(x: 1_000, y: 0, width: 1_000, height: 800),
            visibleFrame: CGRect(x: 1_000, y: 0, width: 1_000, height: 800),
            hasNotch: false, name: "Other Monitor"
        )
        controller.settings.workspaces.configurations = [
            WorkspaceConfiguration(
                name: "1", monitorAssignment: .specificDisplay(OutputId(from: monitor)), layoutType: .niri
            ),
            WorkspaceConfiguration(
                name: "2", monitorAssignment: .specificDisplay(OutputId(from: other)), layoutType: .niri
            )
        ]
        let manager = controller.workspaceManager
        manager.applyMonitorConfigurationChange([other, monitor])
        manager.applySettings()
        let workspaceId = try XCTUnwrap(manager.workspaceId(for: "1", createIfMissing: true))
        _ = manager.focusWorkspace(named: "1")
        controller.setFocusFollowsMouse(true)
        if hyprVEnabled {
            controller.niriEngine = NiriLayoutEngine(isHyprVEnabled: { true })
            controller.niriLayoutHandler.syncMonitorsToNiriEngine()
        } else {
            controller.niriLayoutHandler.enableNiriLayout()
        }
        let engine = try XCTUnwrap(controller.niriEngine)
        var nodes: [NiriWindow] = []
        for index in 0 ..< 2 {
            let token = WindowToken(pid: pid_t(986_101 + index), windowId: 986_201 + index)
            _ = WindowAdmissionTestSupport.track(token, in: workspaceId, controller: controller)
            nodes.append(engine.addWindow(token: token, to: workspaceId, afterSelection: nodes.last?.id))
        }
        manager.updateNiriViewportState(
            ViewportState(activeColumnIndex: 0, viewOffset: 0, selectedNodeId: nodes[0].id), for: workspaceId
        )
        XCTAssertTrue(manager.confirmManagedFocus(nodes[0].token, in: workspaceId, activateWorkspaceOnMonitor: false))
        controller.layoutRefreshController.resetState()
        controller.layoutRefreshController.layoutState.activeRefreshTask = Task { @MainActor in }
        controller.layoutRefreshController.layoutState.activeRefresh = .init(
            kind: .immediateRelayout, reason: .layoutCommand, affectedWorkspaceIds: [workspaceId]
        )
        try body(Fixture(
            controller: controller, workspaceId: workspaceId, monitor: monitor,
            target: nodes[1], recorder: recorder
        ))
    }
}

extension FullyVisibleHoverFocusTests {
    func testStoppedPointerCorrectsStaleRoutedWindowWithoutAnotherMove() async throws {
        var pending: Fixture?
        try withFixture(hyprVEnabled: true) { fixture in
            let controller = fixture.controller
            let mouse = controller.mouseEventHandler
            let source = try XCTUnwrap(controller.workspaceManager.nativeManagedFocusToken)
            let point = CGPoint(x: 800, y: 300)
            controller.settings.focus.followsMouseOnlyFullyVisible = false
            controller.currentMouseLocation = { point }
            mouse.pressedMouseButtonsProvider = { 0 }
            mouse.topmostWindowIdProvider = { hit in
                XCTAssertEqual(hit, point)
                return fixture.target.token.windowId
            }
            mouse.dispatchMouseMoved(at: point, windowIdUnderPointer: source.windowId)
            let first = try XCTUnwrap(mouse.state.hoverSettleTask)
            mouse.dispatchMouseMoved(at: point, windowIdUnderPointer: source.windowId)
            XCTAssertTrue(first.isCancelled)
            XCTAssertTrue(fixture.recorder.tokens.isEmpty)
            pending = fixture
        }
        let fixture = try XCTUnwrap(pending)
        let mouse = fixture.controller.mouseEventHandler
        let task = try XCTUnwrap(mouse.state.hoverSettleTask)
        await task.value
        XCTAssertEqual(fixture.recorder.tokens, [fixture.target.token])
        XCTAssertEqual(mouse.latestFocusFollowsMouseToken(), fixture.target.token)
    }

    func testStoppedPointerDoesNotOverrideLaterActionsOrHeldButton() throws {
        try withFixture(hyprVEnabled: true) { fixture in
            let controller = fixture.controller
            let mouse = controller.mouseEventHandler
            let source = try XCTUnwrap(controller.workspaceManager.nativeManagedFocusToken)
            let point = CGPoint(x: 800, y: 300)
            controller.currentMouseLocation = { point }
            mouse.topmostWindowIdProvider = { _ in XCTFail("Unexpected hit test"); return nil }
            mouse.dispatchMouseMoved(at: point, windowIdUnderPointer: source.windowId)
            defer { mouse.state.hoverSettleTask?.cancel() }
            let action = controller.userActionCount
            controller.noteUserAction()
            mouse.recheckStoppedPointer(in: fixture.workspaceId, after: action)
            mouse.pressedMouseButtonsProvider = { 1 }
            mouse.recheckStoppedPointer(in: fixture.workspaceId, after: controller.userActionCount)
            mouse.pressedMouseButtonsProvider = { 0 }
            mouse.handleInputSuppressionBegan()
            mouse.recheckStoppedPointer(in: fixture.workspaceId, after: controller.userActionCount)
            XCTAssertTrue(fixture.recorder.tokens.isEmpty)
        }
    }

    func testReturningToSourceDuringHoverScrollRestoresSelection() throws {
        try withFixture(hyprVEnabled: true) { fixture in
            let controller = fixture.controller
            let ws = fixture.workspaceId
            let mouse = controller.mouseEventHandler
            let source = try XCTUnwrap(controller.workspaceManager.nativeManagedFocusToken)
            let handler = controller.niriLayoutHandler
            controller.settings.focus.followsMouseOnlyFullyVisible = false
            controller.motionPolicy.animationsEnabled = true
            controller.layoutRefreshController.displayLinkActivationForTests = { _ in true }
            let engine = try XCTUnwrap(controller.niriEngine)
            for column in engine.columns(in: ws) {
                column.width = .fixed(750)
                column.cachedWidth = 750
            }
            defer { handler.cancelLanding() }
            handler.activatePointerHoveredWindow(fixture.target, in: ws)
            XCTAssertTrue(handler.hasPendingHoverLanding(for: fixture.target.token))
            let point = CGPoint(x: 50, y: 300)
            controller.currentMouseLocation = { point }
            mouse.pressedMouseButtonsProvider = { 0 }
            mouse.topmostWindowIdProvider = { _ in source.windowId }
            mouse.state.latestFocusFollowsMouseSample = .init(
                location: point, modifiersRawValue: 0, windowIdUnderPointer: fixture.target.token.windowId
            )
            mouse.state.deferredHoverWorkspace = ws
            handler.scrollAnimationByDisplay.removeAll()
            mouse.resumeHoverAfterScroll(in: ws)
            XCTAssertEqual(controller.workspaceManager.niriViewportState(for: ws).selectedNodeId,
                           engine.findNode(for: source, in: ws)?.id)
            XCTAssertFalse(handler.hasPendingHoverLanding(for: fixture.target.token))
        }
    }

    func testFocusedWindowMoveDuringHyprVScrollDefersHoverRecheck() throws {
        try withFixture(hyprVEnabled: true) { fixture in
            let controller = fixture.controller
            let mouse = controller.mouseEventHandler
            let handler = controller.niriLayoutHandler
            let ws = fixture.workspaceId
            let source = try XCTUnwrap(controller.workspaceManager.nativeManagedFocusToken)
            let point = CGPoint(x: 800, y: 300)
            controller.settings.focus.followsMouseOnlyFullyVisible = false
            controller.currentMouseLocation = { point }
            mouse.pressedMouseButtonsProvider = { 0 }
            mouse.topmostWindowIdProvider = { _ in fixture.target.token.windowId }
            handler.scrollAnimationByDisplay[fixture.monitor.displayId] = ws

            mouse.dispatchMouseMoved(at: point, windowIdUnderPointer: source.windowId)
            XCTAssertEqual(mouse.state.deferredHoverWorkspace, ws)
            XCTAssertNil(mouse.state.hoverSettleTask)
            XCTAssertTrue(fixture.recorder.tokens.isEmpty)

            handler.scrollAnimationByDisplay.removeAll()
            mouse.resumeHoverAfterScroll(in: ws)
            XCTAssertNil(mouse.state.deferredHoverWorkspace)
            XCTAssertEqual(fixture.recorder.tokens, [fixture.target.token])
        }
    }

    func testHyprVHoverAndKeyboardRevealFollowTheSameTrajectory() throws {
        let keyboard = try revealSamples(hover: false)
        let hover = try revealSamples(hover: true)
        XCTAssertEqual(hover.count, keyboard.count)
        for (index, pair) in zip(hover, keyboard).enumerated() {
            XCTAssertEqual(pair.0, pair.1, accuracy: 0.01, "frame \(index)")
        }
        XCTAssertGreaterThan(abs(try XCTUnwrap(hover.first) - XCTUnwrap(hover.last)), 300)
        XCTAssertGreaterThan(abs(hover[6] - hover[30]), 50)
    }

    private func revealSamples(hover: Bool) throws -> [CGFloat] {
        var samples: [CGFloat] = []
        try withFixture(hyprVEnabled: true) { fixture in
            let controller = fixture.controller
            let handler = controller.niriLayoutHandler
            let engine = try XCTUnwrap(controller.niriEngine)
            let ws = fixture.workspaceId
            controller.motionPolicy.animationsEnabled = true
            controller.motionPolicy.animationSpeed = 0.75
            controller.layoutRefreshController.displayLinkActivationForTests = { _ in true }
            for column in engine.columns(in: ws) {
                column.width = .fixed(750)
                column.cachedWidth = 750
            }
            defer { handler.cancelLanding() }
            var before = CACurrentMediaTime()
            if hover {
                handler.activatePointerHoveredWindow(fixture.target, in: ws)
            } else {
                XCTAssertTrue(handler.focusNeighbor(direction: .right))
            }
            var after = CACurrentMediaTime() + 0.01
            let manager = controller.workspaceManager
            let state = manager.niriViewportState(for: ws)
            XCTAssertEqual(state.selectedNodeId, fixture.target.id)
            XCTAssertTrue(handler.hasPendingLanding(in: ws))
            @MainActor func offset(_ time: TimeInterval) throws -> CGFloat {
                try XCTUnwrap(manager.animationDriver.liveViewOffset(in: ws, semanticOffset: state.viewOffset, at: time))
            }
            // Align both clocks to the first subpixel of motion without waiting for real display ticks.
            let initial = try offset(before)
            for _ in 0 ..< 40 {
                let midpoint = (before + after) / 2
                if abs(try offset(midpoint) - initial) < 0.001 { before = midpoint } else { after = midpoint }
            }
            samples = try (0 ... 30).map { try offset(after + Double($0) / 60) }
        }
        return samples
    }

    func testAfterScrollIgnoresLaggingSourceWindowOutsideSettledRenderedFrame() throws {
        try withFixture(hyprVEnabled: true) { fixture in
            let controller = fixture.controller
            let ws = fixture.workspaceId
            let mouse = controller.mouseEventHandler
            let source = try XCTUnwrap(controller.workspaceManager.nativeManagedFocusToken)
            let handler = controller.niriLayoutHandler
            let engine = try XCTUnwrap(controller.niriEngine)
            let sourceNode = try XCTUnwrap(engine.findNode(for: source, in: ws))
            controller.settings.focus.followsMouseOnlyFullyVisible = false
            controller.motionPolicy.animationsEnabled = true
            controller.layoutRefreshController.displayLinkActivationForTests = { _ in true }
            for column in engine.columns(in: ws) {
                column.width = .fixed(750)
                column.cachedWidth = 750
            }
            defer { handler.cancelLanding() }

            handler.activatePointerHoveredWindow(fixture.target, in: ws)
            XCTAssertTrue(handler.hasPendingHoverLanding(for: fixture.target.token))

            // Simulate settled frames where target now owns x in [250, 1000] and source moved to [-505, 245],
            // while WindowServer still reports the lagging source window at x = 500.
            sourceNode.renderedFrame = CGRect(x: -505, y: 0, width: 750, height: 800)
            fixture.target.renderedFrame = CGRect(x: 250, y: 0, width: 750, height: 800)
            let overlapPoint = CGPoint(x: 500, y: 300)
            controller.currentMouseLocation = { overlapPoint }
            mouse.pressedMouseButtonsProvider = { 0 }
            mouse.topmostWindowIdProvider = { _ in source.windowId }
            mouse.state.latestFocusFollowsMouseSample = .init(
                location: overlapPoint, modifiersRawValue: 0, windowIdUnderPointer: source.windowId
            )
            mouse.state.deferredHoverWorkspace = ws
            handler.scrollAnimationByDisplay.removeAll()

            mouse.resumeHoverAfterScroll(in: ws)

            XCTAssertEqual(controller.workspaceManager.niriViewportState(for: ws).selectedNodeId, fixture.target.id)
            XCTAssertTrue(handler.hasPendingHoverLanding(for: fixture.target.token))
            XCTAssertFalse(handler.hasScrollAnimation(for: ws))
        }
    }

    func testAfterScrollReturnsToSourceWhenPointerIsInsideSettledSourceFrame() throws {
        try withFixture(hyprVEnabled: true) { fixture in
            let controller = fixture.controller
            let ws = fixture.workspaceId
            let mouse = controller.mouseEventHandler
            let source = try XCTUnwrap(controller.workspaceManager.nativeManagedFocusToken)
            let handler = controller.niriLayoutHandler
            let engine = try XCTUnwrap(controller.niriEngine)
            let sourceNode = try XCTUnwrap(engine.findNode(for: source, in: ws))
            controller.settings.focus.followsMouseOnlyFullyVisible = false
            controller.motionPolicy.animationsEnabled = true
            controller.layoutRefreshController.displayLinkActivationForTests = { _ in true }
            for column in engine.columns(in: ws) {
                column.width = .fixed(750)
                column.cachedWidth = 750
            }
            defer { handler.cancelLanding() }

            handler.activatePointerHoveredWindow(fixture.target, in: ws)
            XCTAssertTrue(handler.hasPendingHoverLanding(for: fixture.target.token))

            sourceNode.renderedFrame = CGRect(x: -505, y: 0, width: 750, height: 800)
            fixture.target.renderedFrame = CGRect(x: 250, y: 0, width: 750, height: 800)
            let sourcePoint = CGPoint(x: 100, y: 300)
            controller.currentMouseLocation = { sourcePoint }
            mouse.pressedMouseButtonsProvider = { 0 }
            mouse.topmostWindowIdProvider = { _ in source.windowId }
            mouse.state.latestFocusFollowsMouseSample = .init(
                location: sourcePoint, modifiersRawValue: 0, windowIdUnderPointer: source.windowId
            )
            mouse.state.deferredHoverWorkspace = ws
            handler.scrollAnimationByDisplay.removeAll()

            mouse.resumeHoverAfterScroll(in: ws)

            XCTAssertEqual(controller.workspaceManager.niriViewportState(for: ws).selectedNodeId, sourceNode.id)
            XCTAssertFalse(handler.hasPendingHoverLanding(for: fixture.target.token))
        }
    }

    func testPostLandingMouseMoveIgnoresLaggingWindowOutsideSettledRenderedFrame() throws {
        try withFixture(hyprVEnabled: true) { fixture in
            let controller = fixture.controller
            let ws = fixture.workspaceId
            let mouse = controller.mouseEventHandler
            let engine = try XCTUnwrap(controller.niriEngine)
            let source = try XCTUnwrap(controller.workspaceManager.nativeManagedFocusToken)
            let sourceNode = try XCTUnwrap(engine.findNode(for: source, in: ws))
            controller.settings.focus.followsMouseOnlyFullyVisible = false
            XCTAssertTrue(controller.workspaceManager.confirmManagedFocus(
                fixture.target.token, in: ws, activateWorkspaceOnMonitor: false
            ))
            sourceNode.renderedFrame = CGRect(x: -505, y: 0, width: 750, height: 800)
            fixture.target.renderedFrame = CGRect(x: 250, y: 0, width: 750, height: 800)

            let overlapPoint = CGPoint(x: 500, y: 300)
            mouse.dispatchMouseMoved(at: overlapPoint, windowIdUnderPointer: source.windowId)
            defer { mouse.state.hoverSettleTask?.cancel() }

            XCTAssertTrue(fixture.recorder.tokens.isEmpty)
            XCTAssertEqual(mouse.latestFocusFollowsMouseToken(), fixture.target.token)
        }
    }

    func testParkedLaggingTiledWindowFallsBackToSettledVisibleWindow() throws {
        try withFixture(hyprVEnabled: true) { fixture in
            let controller = fixture.controller
            let ws = fixture.workspaceId
            let mouse = controller.mouseEventHandler
            let engine = try XCTUnwrap(controller.niriEngine)
            let parkedToken = WindowToken(pid: 986_199, windowId: 986_299)
            _ = WindowAdmissionTestSupport.track(parkedToken, in: ws, controller: controller)
            let parkedNode = engine.addWindow(token: parkedToken, to: ws, afterSelection: fixture.target.id)
            controller.settings.focus.followsMouseOnlyFullyVisible = false
            controller.workspaceManager.setHiddenState(
                HiddenState(proportionalPosition: .zero, referenceMonitorId: nil, reason: .layoutTransient(.right)),
                for: parkedToken
            )
            engine.column(of: parkedNode)?.isParked = true
            parkedNode.renderedFrame = CGRect(x: 999, y: 0, width: 750, height: 800)
            fixture.target.renderedFrame = CGRect(x: 250, y: 0, width: 750, height: 800)

            let point = CGPoint(x: 500, y: 300)
            mouse.dispatchMouseMoved(at: point, windowIdUnderPointer: parkedToken.windowId)
            defer { mouse.state.hoverSettleTask?.cancel() }

            XCTAssertEqual(fixture.recorder.tokens, [fixture.target.token])
            XCTAssertEqual(mouse.latestFocusFollowsMouseToken(), fixture.target.token)
        }
    }

    func testRelayoutFocusValidationDuringPendingHoverLandingPreservesTargetSelection() throws {
        try withFixture(hyprVEnabled: true) { fixture in
            let controller = fixture.controller
            let ws = fixture.workspaceId
            let handler = controller.niriLayoutHandler
            let engine = try XCTUnwrap(controller.niriEngine)
            controller.settings.focus.followsMouseOnlyFullyVisible = false
            controller.motionPolicy.animationsEnabled = true
            controller.layoutRefreshController.displayLinkActivationForTests = { _ in true }
            for column in engine.columns(in: ws) {
                column.width = .fixed(750)
                column.cachedWidth = 750
            }
            defer { handler.cancelLanding() }

            handler.activatePointerHoveredWindow(fixture.target, in: ws)
            XCTAssertEqual(handler.pendingLandingToken(in: ws), fixture.target.token)
            XCTAssertNil(controller.workspaceManager.pendingFocusedToken)
            XCTAssertEqual(controller.workspaceManager.niriViewportState(for: ws).selectedNodeId, fixture.target.id)

            // A relayout during the scroll invokes ensureFocusedTokenValid while native focus is still on source.
            controller.ensureFocusedTokenValid(in: ws)

            XCTAssertEqual(controller.workspaceManager.niriViewportState(for: ws).selectedNodeId, fixture.target.id)
            XCTAssertEqual(handler.pendingLandingToken(in: ws), fixture.target.token)

            handler.scrollAnimationByDisplay.removeAll()
            handler.finishLanding(in: ws)

            XCTAssertEqual(fixture.recorder.tokens, [fixture.target.token])
            XCTAssertNil(handler.pendingLandingToken(in: ws))
        }
    }

    func testSaveNiriViewportStateDuringPendingHoverLandingPreservesTargetSelection() throws {
        try withFixture(hyprVEnabled: true) { fixture in
            let controller = fixture.controller
            let ws = fixture.workspaceId
            let handler = controller.niriLayoutHandler
            let engine = try XCTUnwrap(controller.niriEngine)
            controller.settings.focus.followsMouseOnlyFullyVisible = false
            controller.motionPolicy.animationsEnabled = true
            controller.layoutRefreshController.displayLinkActivationForTests = { _ in true }
            for column in engine.columns(in: ws) {
                column.width = .fixed(750)
                column.cachedWidth = 750
            }
            defer { handler.cancelLanding() }

            handler.activatePointerHoveredWindow(fixture.target, in: ws)
            XCTAssertEqual(handler.pendingLandingToken(in: ws), fixture.target.token)

            controller.workspaceNavigationHandler.saveNiriViewportState(for: ws)

            XCTAssertEqual(controller.workspaceManager.niriViewportState(for: ws).selectedNodeId, fixture.target.id)
        }
    }
}
