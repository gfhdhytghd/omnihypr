// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 OmniNull — https://github.com/OmniNull/OmniWM

import AppKit
import CoreGraphics
import Foundation
@testable import OmniWM
import XCTest

@MainActor
final class HyprVFullscreenTests: XCTestCase {
    private struct ControllerFixture {
        let controller: WMController
        let engine: NiriLayoutEngine
        let workspaceId: WorkspaceDescriptor.ID
        let monitor: Monitor
        let nodes: [NiriWindow]
    }

    private func makeMonitor(displayId: CGDirectDisplayID = 77_001) -> Monitor {
        Monitor(
            id: Monitor.ID(displayId: displayId),
            displayId: displayId,
            frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 872),
            hasNotch: false,
            name: "HyprV-Test"
        )
    }

    private func makeFixture(windowCount: Int = 3, hyprVEnabled: Bool = true) throws -> ControllerFixture {
        let monitor = makeMonitor()
        let controller = WindowAdmissionTestSupport.controller(
            prefix: "HyprVFullscreenTests",
            windowFocusOperations: WindowFocusOperations(
                activateApp: { _ in },
                focusSpecificWindow: { _, _, _ in },
                raiseWindow: { _ in }
            )
        )
        controller.isEnabled = true
        controller.motionPolicy.animationsEnabled = false
        controller.settings.workspaces.configurations = [
            WorkspaceConfiguration(
                name: "1",
                monitorAssignment: .specificDisplay(OutputId(from: monitor)),
                layoutType: .niri
            ),
            WorkspaceConfiguration(
                name: "2",
                monitorAssignment: .specificDisplay(OutputId(from: monitor)),
                layoutType: .niri
            )
        ]
        let manager = controller.workspaceManager
        manager.applyMonitorConfigurationChange([monitor])
        manager.applySettings()
        let workspaceId = try XCTUnwrap(manager.workspaceId(for: "1", createIfMissing: true))
        _ = manager.focusWorkspace(named: "1")
        let engine = NiriLayoutEngine(isHyprVEnabled: { hyprVEnabled })
        controller.niriEngine = engine
        controller.niriLayoutHandler.syncMonitorsToNiriEngine()

        var nodes: [NiriWindow] = []
        manager.withEngineMutationScope(in: workspaceId) {
            for index in 0 ..< windowCount {
                let token = WindowToken(pid: pid_t(770_100 + index), windowId: 770_200 + index)
                _ = WindowAdmissionTestSupport.track(token, in: workspaceId, controller: controller)
                nodes.append(engine.addWindow(token: token, to: workspaceId, afterSelection: nodes.last?.id))
            }
        }
        let middleIndex = windowCount / 2
        manager.updateNiriViewportState(
            ViewportState(activeColumnIndex: middleIndex, viewOffset: 0, selectedNodeId: nodes[middleIndex].id),
            for: workspaceId
        )
        XCTAssertTrue(manager.confirmManagedFocus(
            nodes[middleIndex].token,
            in: workspaceId,
            activateWorkspaceOnMonitor: false
        ))
        controller.layoutRefreshController.resetState()
        return ControllerFixture(
            controller: controller,
            engine: engine,
            workspaceId: workspaceId,
            monitor: monitor,
            nodes: nodes
        )
    }

    private func interactionContext(for fixture: ControllerFixture) -> NiriInteractionContext {
        let geometry = fixture.controller.niriInteractionGeometry(for: fixture.monitor)
        return NiriInteractionContext(
            workspaceId: fixture.workspaceId,
            motion: .disabled,
            workingFrame: geometry.workingFrame,
            gaps: geometry.innerGap,
            orientation: .horizontal
        )
    }

    func testFullscreenParksOtherColumnsAndStackedSiblingsAndRestoresOnExit() throws {
        let fixture = try makeFixture(windowCount: 4, hyprVEnabled: true)
        let left = fixture.nodes[0]
        let center = fixture.nodes[1]
        let stacked = fixture.nodes[2]
        let right = fixture.nodes[3]
        let wsId = fixture.workspaceId
        let engine = fixture.engine
        let manager = fixture.controller.workspaceManager

        // Stack `stacked` into `center`'s column so we test both sibling and neighboring columns.
        manager.withEngineMutationScope(in: wsId) {
            let centerCol = engine.findColumn(containing: center, in: wsId)!
            let stackedCol = engine.findColumn(containing: stacked, in: wsId)!
            stacked.detach()
            centerCol.appendChild(stacked)
            stackedCol.detach()
            centerCol.displayMode = .tabbed
        }

        let context = interactionContext(for: fixture)
        var state = ViewportState(activeColumnIndex: 1, viewOffset: 0, selectedNodeId: center.id)
        manager.withEngineMutationScope(in: wsId) {
            _ = engine.toggleFullscreen(center, context: context, state: &state)
        }
        manager.updateNiriViewportState(state, for: wsId)
        XCTAssertTrue(center.isFullscreen)

        let area = WorkingAreaContext(
            workingFrame: fixture.monitor.visibleFrame,
            viewFrame: fixture.monitor.frame,
            scale: 2.0
        )
        let geometry = NiriLayoutGeometry(
            workingArea: area,
            gaps: LayoutGaps(horizontal: 8, vertical: 8),
            orientation: .horizontal
        )
        var result = LayoutResult(frames: [:], hiddenHandles: [:])
        engine.calculateLayoutInto(
            result: &result,
            state: state,
            workspaceId: wsId,
            geometry: geometry,
            isSettled: true,
            recordsPresentationGeometry: true
        )

        XCTAssertNil(result.hiddenHandles[center.token])
        XCTAssertEqual(result.frames[center.token], area.fullscreenLayoutFrame)
        XCTAssertEqual(result.hiddenHandles[left.token], .left)
        XCTAssertEqual(result.hiddenHandles[right.token], .right)
        XCTAssertNotNil(result.hiddenHandles[stacked.token])
        XCTAssertTrue(result.edgeHiddenFrames.isEmpty)

        let columns = engine.columns(in: wsId)
        XCTAssertTrue(columns[0].isParked)
        XCTAssertNil(columns[0].edgeHiddenFrame)
        XCTAssertFalse(columns[1].isParked)
        XCTAssertTrue(columns[2].isParked)
        XCTAssertNil(columns[2].edgeHiddenFrame)

        // Tab rails and navigable parking edge masks are suppressed during HyprV fullscreen.
        let monitorSnapshot = LayoutMonitorSnapshot(
            monitorId: fixture.monitor.id,
            displayId: fixture.monitor.displayId,
            frame: fixture.monitor.frame,
            visibleFrame: fixture.monitor.visibleFrame,
            workingFrame: area.workingFrame,
            fullscreenLayoutFrame: area.fullscreenLayoutFrame,
            scale: area.scale,
            orientation: .horizontal
        )
        let tabCommands = fixture.controller.niriLayoutHandler.niriTabRailGeometryCommands(
            engine: engine,
            workspaceId: wsId,
            monitor: monitorSnapshot,
            mode: .reserved,
            showsSharedEdgePreviews: false
        )
        XCTAssertTrue(tabCommands.isEmpty)
        let worldView = WorldView(controller: fixture.controller)
        let edgeMasks = worldView.parkingEdgeMasks()
        XCTAssertTrue(edgeMasks.allSatisfy { $0.navigation == nil })

        // Exiting fullscreen unparks visible neighbors cleanly.
        manager.withEngineMutationScope(in: wsId) {
            _ = engine.toggleFullscreen(center, context: context, state: &state)
        }
        XCTAssertFalse(center.isFullscreen)
        var restored = LayoutResult(frames: [:], hiddenHandles: [:])
        engine.calculateLayoutInto(
            result: &restored,
            state: state,
            workspaceId: wsId,
            geometry: geometry,
            isSettled: true,
            recordsPresentationGeometry: true
        )
        XCTAssertNil(restored.hiddenHandles[center.token])
        XCTAssertTrue(restored.hiddenHandles[left.token] == nil || restored.hiddenHandles[right.token] == nil)
    }

    func testSingleFullscreenExclusivityPerWorkspace() throws {
        let fixture = try makeFixture(windowCount: 3, hyprVEnabled: true)
        let context = interactionContext(for: fixture)
        var state = fixture.controller.workspaceManager.niriViewportState(for: fixture.workspaceId)

        fixture.controller.workspaceManager.withEngineMutationScope(in: fixture.workspaceId) {
            _ = fixture.engine.toggleFullscreen(fixture.nodes[0], context: context, state: &state)
            XCTAssertTrue(fixture.nodes[0].isFullscreen)
            XCTAssertTrue(fixture.engine.activeFullscreenWindow(in: fixture.workspaceId) === fixture.nodes[0])

            _ = fixture.engine.toggleFullscreen(fixture.nodes[1], context: context, state: &state)
            XCTAssertFalse(fixture.nodes[0].isFullscreen)
            XCTAssertTrue(fixture.nodes[1].isFullscreen)
            XCTAssertTrue(fixture.engine.activeFullscreenWindow(in: fixture.workspaceId) === fixture.nodes[1])
        }
    }

    func testFullscreenBlocksDirectionalNavigationCombinedNavigationWheelAndTrackpadScroll() throws {
        let fixture = try makeFixture(windowCount: 3, hyprVEnabled: true)
        let wsId = fixture.workspaceId
        let center = fixture.nodes[1]
        let context = interactionContext(for: fixture)

        fixture.controller.workspaceManager.withEngineMutationScope(in: wsId) {
            fixture.controller.workspaceManager.withNiriViewportState(for: wsId) { state in
                _ = fixture.engine.toggleFullscreen(center, context: context, state: &state)
            }
        }
        XCTAssertTrue(center.isFullscreen)

        // Directional focus does not cycle behind fullscreen (`movefocus_cycles_fullscreen = false`).
        XCTAssertFalse(fixture.controller.niriLayoutHandler.focusNeighbor(direction: .left))
        XCTAssertFalse(fixture.controller.niriLayoutHandler.focusNeighbor(direction: .right))
        XCTAssertEqual(
            fixture.controller.workspaceManager.niriViewportState(for: wsId).selectedNodeId,
            center.id
        )

        // Combined navigation and edge navigation are blocked while focused on the fullscreen window.
        fixture.controller.niriLayoutHandler.focusColumnFirstInNiri()
        fixture.controller.niriLayoutHandler.focusColumnLastInNiri()
        XCTAssertFalse(fixture.controller.niriLayoutHandler.focusAdjacentColumn(
            step: 1,
            in: wsId,
            on: fixture.monitor
        ))
        XCTAssertEqual(
            fixture.controller.workspaceManager.niriViewportState(for: wsId).selectedNodeId,
            center.id
        )

        // Trackpad horizontal viewport scroll does not start a gesture.
        fixture.controller.mouseEventHandler.applyTrackpadViewportScrollDelta(
            120,
            engine: fixture.engine,
            wsId: wsId,
            monitor: fixture.monitor,
            orientation: .horizontal
        )
        XCTAssertFalse(fixture.controller.workspaceManager.animationDriver.hasGesture(in: wsId))

        // Mouse wheel column advance is blocked.
        var wheelState = fixture.controller.workspaceManager.niriViewportState(for: wsId)
        XCTAssertFalse(fixture.controller.mouseEventHandler.advanceMouseWheelColumn(
            step: 1,
            engine: fixture.engine,
            columns: fixture.engine.projectedColumns(in: wsId),
            context: context,
            viewportState: &wheelState
        ))
        XCTAssertTrue(center.isFullscreen)
    }

    func testActivatingUnderlyingTiledWindowExitsFullscreenButFloatingWindowDoesNot() throws {
        let fixture = try makeFixture(windowCount: 3, hyprVEnabled: true)
        let wsId = fixture.workspaceId
        let center = fixture.nodes[1]
        let neighbor = fixture.nodes[2]
        let floatWindow = fixture.nodes[0]
        let manager = fixture.controller.workspaceManager
        let context = interactionContext(for: fixture)

        XCTAssertTrue(manager.setWindowMode(.floating, for: floatWindow.token))
        manager.withEngineMutationScope(in: wsId) {
            fixture.engine.removeWindow(token: floatWindow.token, in: wsId)
            manager.withNiriViewportState(for: wsId) { state in
                _ = fixture.engine.toggleFullscreen(center, context: context, state: &state)
            }
        }
        XCTAssertTrue(center.isFullscreen)

        // Focusing a floating window keeps the underlying fullscreen window fullscreen.
        XCTAssertTrue(manager.setManagedFocus(floatWindow.token, in: wsId))
        XCTAssertTrue(center.isFullscreen)

        // Activating an underlying tiled window exits fullscreen (`misc:on_focus_under_fullscreen = 2`).
        var state = manager.niriViewportState(for: wsId)
        fixture.controller.niriLayoutHandler.activateNode(
            neighbor,
            in: wsId,
            state: &state,
            options: .init(ensureVisible: false, layoutRefresh: false, axFocus: false, startAnimation: false)
        )
        XCTAssertFalse(center.isFullscreen)
        XCTAssertNil(state.fullscreenViewportRestore)
        XCTAssertEqual(state.selectedNodeId, neighbor.id)
    }

    func testCrossWorkspaceTransferPreservesFullscreenInvariants() throws {
        let fixture = try makeFixture(windowCount: 2, hyprVEnabled: true)
        let manager = fixture.controller.workspaceManager
        let ws1 = fixture.workspaceId
        let ws2 = try XCTUnwrap(manager.workspaceId(for: "2", createIfMissing: true))
        let engine = fixture.engine

        let targetToken = WindowToken(pid: 770_901, windowId: 770_902)
        _ = WindowAdmissionTestSupport.track(targetToken, in: ws2, controller: fixture.controller)
        let targetNode = manager.withEngineMutationScope(in: ws2) {
            engine.addWindow(token: targetToken, to: ws2, afterSelection: nil)
        }
        manager.updateNiriViewportState(
            ViewportState(activeColumnIndex: 0, viewOffset: 0, selectedNodeId: targetNode.id),
            for: ws2
        )
        let context2 = NiriInteractionContext(
            workspaceId: ws2,
            motion: .disabled,
            workingFrame: fixture.monitor.visibleFrame,
            gaps: 8,
            orientation: .horizontal
        )

        manager.withEngineMutationScope(in: ws2) {
            manager.withNiriViewportState(for: ws2) { state2 in
                _ = engine.toggleFullscreen(targetNode, context: context2, state: &state2)
            }
        }
        XCTAssertTrue(targetNode.isFullscreen)

        // Moving a normal window silently into a fullscreen workspace preserves the target fullscreen selection.
        let movedNormal = fixture.nodes[0]
        let normalMove = manager.withBatchedWorkspaceMove(
            sourceWorkspaceId: ws1,
            targetWorkspaceId: ws2
        ) { sourceState, targetState in
            guard let move = engine.moveWindowToWorkspace(
                movedNormal,
                from: ws1,
                to: ws2,
                sourceState: &sourceState,
                targetState: &targetState
            ) else { return nil }
            return (move, [movedNormal.token])
        }
        XCTAssertNotNil(normalMove)
        XCTAssertTrue(targetNode.isFullscreen)
        XCTAssertEqual(manager.niriViewportState(for: ws2).selectedNodeId, targetNode.id)

        // Moving a fullscreen window into a workspace with an existing fullscreen window exits the old one.
        let movedFullscreen = fixture.nodes[1]
        let context1 = interactionContext(for: fixture)
        manager.withEngineMutationScope(in: ws1) {
            manager.withNiriViewportState(for: ws1) { state1 in
                _ = engine.toggleFullscreen(movedFullscreen, context: context1, state: &state1)
            }
        }
        XCTAssertTrue(movedFullscreen.isFullscreen)
        let fullscreenMove = manager.withBatchedWorkspaceMove(
            sourceWorkspaceId: ws1,
            targetWorkspaceId: ws2
        ) { sourceState, targetState in
            guard let move = engine.moveWindowToWorkspace(
                movedFullscreen,
                from: ws1,
                to: ws2,
                sourceState: &sourceState,
                targetState: &targetState
            ) else { return nil }
            return (move, [movedFullscreen.token])
        }
        XCTAssertNotNil(fullscreenMove)
        XCTAssertFalse(targetNode.isFullscreen)
        XCTAssertTrue(movedFullscreen.isFullscreen)
        XCTAssertEqual(manager.niriViewportState(for: ws2).selectedNodeId, movedFullscreen.id)
    }

    func testNonHyprVModePreservesUpstreamFullscreenBehavior() throws {
        let fixture = try makeFixture(windowCount: 2, hyprVEnabled: false)
        let wsId = fixture.workspaceId
        let first = fixture.nodes[0]
        let second = fixture.nodes[1]
        let context = interactionContext(for: fixture)

        fixture.controller.workspaceManager.withEngineMutationScope(in: wsId) {
            fixture.controller.workspaceManager.withNiriViewportState(for: wsId) { state in
                state.activeColumnIndex = 0
                state.selectedNodeId = first.id
                _ = fixture.engine.toggleFullscreen(first, context: context, state: &state)
            }
        }
        let state = fixture.controller.workspaceManager.niriViewportState(for: wsId)
        let area = WorkingAreaContext(
            workingFrame: fixture.monitor.visibleFrame,
            viewFrame: fixture.monitor.frame,
            scale: 2.0
        )
        let geometry = NiriLayoutGeometry(
            workingArea: area,
            gaps: LayoutGaps(horizontal: 8, vertical: 8),
            orientation: .horizontal
        )
        var result = LayoutResult(frames: [:], hiddenHandles: [:])
        fixture.engine.calculateLayoutInto(
            result: &result,
            state: state,
            workspaceId: wsId,
            geometry: geometry,
            isSettled: true,
            recordsPresentationGeometry: true
        )
        XCTAssertNil(result.hiddenHandles[second.token])
        XCTAssertTrue(fixture.controller.niriLayoutHandler.focusNeighbor(direction: .right))
    }
}
