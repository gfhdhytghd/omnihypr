// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 OmniNull — https://github.com/OmniNull/OmniWM

import AppKit
import Foundation
import HyprVInput

extension MouseEventHandler {
    var hasLatestFocusFollowsMouseSample: Bool {
        state.latestFocusFollowsMouseSample != nil
    }

    private var externalFocusBlocksFocusFollowsMouse: Bool {
        guard let workspaceManager = controller?.workspaceManager else { return false }
        switch workspaceManager.nativeFocusOwner {
        case .ownedSurface:
            return true
        case .external:
            return workspaceManager.activeNativeFullscreenFocusOwnerToken == nil
        case .managed,
             .none:
            return false
        }
    }

    private enum FocusFollowsMouseTarget {
        case niri(workspaceId: WorkspaceDescriptor.ID, window: NiriWindow)
        case dwindle(workspaceId: WorkspaceDescriptor.ID, token: WindowToken)
        case floating(token: WindowToken)
    }

    func handleMouseMovedFromTap(
        at location: CGPoint,
        modifiersRawValue: UInt64,
        windowIdUnderPointer: Int?
    ) {
        state.hoverSettleTask?.cancel()
        state.hoverSettleTask = nil
        state.deferredHoverWorkspace = nil
        guard let controller else { return }
        guard controller.isEnabled else {
            cancelActiveMouseInteraction()
            return
        }
        if controller.isOverviewOpen() {
            cancelActiveMouseInteraction()
            return
        }

        controller.workspaceBarManager.handleAutoHideMouseMoved(at: location)

        guard controller.focusFollowsMouseEnabled || state.isResizing else {
            resetHoveredEdgesIfNeeded()
            return
        }

        if !state.isResizing, let windowIdUnderPointer, windowIdUnderPointer > 0,
           let focused = controller.workspaceManager.nativeManagedFocusToken,
           focused.windowId == windowIdUnderPointer, controller.workspaceManager.workspace(for: focused) != nil
        {
            if controller.focusFollowsMouseEnabled,
               !controller.settings.focus.lockModifier.isHeld(inRawFlags: modifiersRawValue),
               !state.isMoving, !isTrackpadSwipeSessionActive,
               let ws = workspaceIdForPointer(at: location)
            {
                if controller.niriLayoutHandler.hasScrollAnimation(for: ws) {
                    if controller.niriEngine?.isHyprVEnabled() == true {
                        state.deferredHoverWorkspace = ws
                    }
                } else {
                    scheduleHyprVHoverSettleIfNeeded(in: ws, controller: controller)
                }
            }
            resetHoveredEdgesIfNeeded()
            return
        }

        if shouldBlockOwnWindowHover(at: location, windowIdUnderPointer: windowIdUnderPointer) {
            resetHoveredEdgesIfNeeded()
            return
        }

        if controller.focusFollowsMouseEnabled,
           !controller.settings.focus.lockModifier.isHeld(inRawFlags: modifiersRawValue),
           !state.isMoving, !state.isResizing, !isTrackpadSwipeSessionActive
        {
            if let workspaceId = workspaceIdForPointer(at: location),
               controller.niriLayoutHandler.hasScrollAnimation(for: workspaceId)
            {
                if controller.niriEngine?.isHyprVEnabled() == true {
                    state.deferredHoverWorkspace = workspaceId
                }
            } else {
                handleFocusFollowsMouse(at: location, windowIdUnderPointer: windowIdUnderPointer)
                if let ws = workspaceIdForPointer(at: location) {
                    scheduleHyprVHoverSettleIfNeeded(in: ws, controller: controller)
                }
            }
        }

        guard !state.isResizing else { return }
        resetHoveredEdgesIfNeeded()
    }

    private func scheduleHyprVHoverSettleIfNeeded(
        in workspaceId: WorkspaceDescriptor.ID,
        controller: WMController
    ) {
        guard controller.niriEngine?.isHyprVEnabled() == true,
              !controller.niriLayoutHandler.hasScrollAnimation(for: workspaceId)
        else { return }
        // Keep the leading event immediate. A fast crossing may end with
        // a stale routed window and no further mouseMoved to correct it.
        let action = controller.userActionCount
        state.hoverSettleTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(48)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.recheckStoppedPointer(in: workspaceId, after: action)
        }
    }

    func resumeHoverAfterScroll(in workspaceId: WorkspaceDescriptor.ID) {
        guard state.deferredHoverWorkspace == workspaceId else { return }
        state.deferredHoverWorkspace = nil
        recheckHover(in: workspaceId, afterScroll: true)
    }

    func recheckStoppedPointer(in workspaceId: WorkspaceDescriptor.ID, after action: UInt64) {
        guard let controller, controller.userActionCount == action,
              !controller.niriLayoutHandler.hasScrollAnimation(for: workspaceId),
              !controller.niriLayoutHandler.hasPendingLanding(in: workspaceId)
        else { return }
        recheckHover(in: workspaceId, afterScroll: false)
    }

    private func recheckHover(in workspaceId: WorkspaceDescriptor.ID, afterScroll: Bool) {
        guard let controller, let sample = state.latestFocusFollowsMouseSample,
              !isInputSuppressed, controller.isEnabled, controller.focusFollowsMouseEnabled,
              !controller.isOverviewOpen(), !state.isMoving, !state.isResizing, !isTrackpadSwipeSessionActive,
              pressedMouseButtonsProvider() == 0,
              !controller.settings.focus.lockModifier.isHeld(inRawFlags: sample.modifiersRawValue),
              !controller.settings.focus.lockModifier.isHeld(inRawFlags: CGEventSource.flagsState(.combinedSessionState).rawValue)
        else { return }
        let point = controller.currentMouseLocation()
        guard workspaceIdForPointer(at: point) == workspaceId,
              let windowId = topmostWindowIdProvider(point),
              !shouldBlockOwnWindowHover(at: point, windowIdUnderPointer: windowId)
        else { return }
        state.latestFocusFollowsMouseSample = .init(
            location: point, modifiersRawValue: sample.modifiersRawValue, windowIdUnderPointer: windowId
        )
        handleFocusFollowsMouse(
            at: point,
            windowIdUnderPointer: windowId,
            afterScroll: afterScroll,
            skipActiveManagedRequest: true
        )
    }

    func workspaceIdForPointer(at location: CGPoint) -> WorkspaceDescriptor.ID? {
        guard let controller else { return nil }
        guard let monitor = location.monitorApproximation(in: controller.workspaceManager.monitors) else {
            return controller.activeWorkspace()?.id
        }
        return controller.workspaceManager.activeWorkspaceOrFirst(on: monitor.id)?.id
    }

    func resolvedNiriOrientation(
        engine: NiriLayoutEngine,
        workspaceId: WorkspaceDescriptor.ID,
        monitor: Monitor
    ) -> Monitor.Orientation {
        controller?.settings.monitors.effectiveOrientation(for: monitor)
            ?? engine.monitorForWorkspace(workspaceId)?.orientation
            ?? monitor.autoOrientation
    }

    func shouldBlockOwnWindowInput(
        at location: CGPoint, windowIdUnderPointer: Int? = nil, excludingWindow: NSWindow? = nil
    ) -> Bool {
        guard let controller, controller.isPointInOwnWindow(location, excludingWindow: excludingWindow)
        else { return false }
        if let windowIdUnderPointer, windowIdUnderPointer > 0,
           excludingWindow != nil || !controller.isOwnedWindow(windowNumber: windowIdUnderPointer)
        {
            return controller.ownedWindowRegistry.contains(
                point: location, excluding: [.niriEdgePicture], excludingWindow: excludingWindow
            )
        }
        return true
    }

    private func shouldBlockOwnWindowHover(at location: CGPoint, windowIdUnderPointer: Int?) -> Bool {
        let hostedWindow = windowIdUnderPointer.flatMap {
            controller?.shellAppWindowManager.window(withWindowNumber: $0)
        }
        return shouldBlockOwnWindowInput(
            at: location, windowIdUnderPointer: windowIdUnderPointer, excludingWindow: hostedWindow
        )
    }

    func shouldBlockOwnWindowGestureInput(at location: CGPoint) -> Bool {
        controller?.ownedWindowRegistry.contains(point: location, excluding: SurfaceKind.gestureTransparent) == true
    }

    private func handleFocusFollowsMouse(
        at location: CGPoint,
        windowIdUnderPointer: Int?,
        afterScroll: Bool = false,
        skipActiveManagedRequest: Bool = false
    ) {
        guard let controller else { return }
        guard !externalFocusBlocksFocusFollowsMouse,
              !hasPendingNativeFullscreenTransition(at: location),
              !isPointerDisplayShowingFullscreenSpace(at: location)
        else {
            return
        }

        let now = Date()
        guard HyprVEnabled() || now.timeIntervalSince(state.lastFocusFollowsMouseTime) >= state.focusFollowsMouseDebounce else {
            return
        }
        guard let target = resolveFocusFollowsMouseTarget(
            at: location,
            windowIdUnderPointer: windowIdUnderPointer,
            afterScroll: afterScroll
        ) else { return }
        let token = focusFollowsMouseToken(for: target)
        if skipActiveManagedRequest, controller.intentLedger.activeManagedRequest?.token == token {
            return
        }

        // Native focus is intentionally delayed. Moving back to the source
        // during the reveal can therefore require scrolling without a focus change.
        let returningToSource: Bool
        if afterScroll, case let .niri(ws, _) = target {
            returningToSource = controller.niriLayoutHandler.hasPendingLanding(in: ws)
        } else {
            returningToSource = false
        }
        guard returningToSource || token != controller.workspaceManager.nativeManagedFocusToken,
              !controller.niriLayoutHandler.hasPendingHoverLanding(for: token)
        else { return }
        controller.focusPolicyEngine.performIfFocusFollowsMouseAllowed {
            state.lastFocusFollowsMouseTime = now
            activateFocusFollowsMouseTarget(target)
        }
    }

    func hasPendingNativeFullscreenTransition(at location: CGPoint) -> Bool {
        guard let workspaceManager = controller?.workspaceManager else { return false }
        guard let monitor = location.monitorApproximation(in: workspaceManager.monitors),
              let workspace = workspaceManager.activeWorkspaceOrFirst(on: monitor.id)
        else {
            return workspaceManager.hasPendingNativeFullscreenTransition
        }
        return workspaceManager.hasPendingNativeFullscreenTransition(in: workspace.id)
    }

    func isPointerDisplayShowingFullscreenSpace(at location: CGPoint) -> Bool {
        guard let controller else { return false }
        let workspaceManager = controller.workspaceManager
        guard workspaceManager.hasNativeFullscreenLifecycleContext else { return false }
        let topology = workspaceManager.spaceTopology
        guard topology.isPopulated,
              let monitor = location.monitorApproximation(in: workspaceManager.monitors)
        else { return true }
        return topology.isDisplayShowingFullscreenSpace(on: monitor) ?? true
    }

    private func resolveFocusFollowsMouseTarget(
        at location: CGPoint,
        windowIdUnderPointer: Int?,
        afterScroll: Bool = false
    ) -> FocusFollowsMouseTarget? {
        guard let controller else { return nil }

        if let windowIdUnderPointer, windowIdUnderPointer != 0 {
            return routedFocusFollowsMouseTarget(
                windowIdUnderPointer,
                at: location,
                afterScroll: afterScroll,
                controller: controller
            )
        }

        guard let workspaceId = workspaceIdForPointer(at: location),
              let workspace = controller.workspaceManager.descriptor(for: workspaceId)
        else {
            return nil
        }

        switch controller.settings.workspaces.layoutType(for: workspace.name) {
        case .niri,
             .defaultLayout:
            guard let engine = controller.niriEngine else { return nil }
            if controller.settings.focus.followsMouseOnlyFullyVisible {
                return fullyVisibleNiriHoverTarget(at: location, in: workspaceId, engine: engine)
            }
            guard let window = engine.hitTestFocusableWindow(point: location, in: workspaceId)
            else {
                return nil
            }
            return niriFocusFollowsMouseTarget(window, in: workspaceId, at: location)

        case .dwindle:
            guard let engine = controller.dwindleEngine else { return nil }
            let presentationTime = controller.animationClock.now()
            guard let token = engine.hitTestFocusableWindow(
                point: location,
                in: workspaceId,
                at: presentationTime
            ) else {
                return nil
            }
            return .dwindle(workspaceId: workspaceId, token: token)
        }
    }

    private func routedFocusFollowsMouseTarget(
        _ windowIdUnderPointer: Int,
        at location: CGPoint,
        afterScroll: Bool,
        controller: WMController
    ) -> FocusFollowsMouseTarget? {
        guard windowIdUnderPointer > 0,
              let entry = controller.workspaceManager.entry(
                  forWindowId: windowIdUnderPointer,
                  inVisibleWorkspaces: true
              ),
              let workspace = controller.workspaceManager.descriptor(for: entry.workspaceId)
        else {
            return nil
        }

        if !controller.isManagedWindowDisplayable(entry) {
            guard !controller.settings.focus.followsMouseOnlyFullyVisible,
                  entry.mode == .tiling,
                  entry.hiddenState != nil,
                  let engine = controller.niriEngine,
                  engine.isHyprVEnabled() || afterScroll || controller.axManager.hasOutstandingFrameWrite(for: entry.token)
            else {
                return nil
            }
            switch controller.settings.workspaces.layoutType(for: workspace.name) {
            case .niri,
                 .defaultLayout:
                return settledDisplayableNiriHoverTarget(
                    at: location,
                    in: entry.workspaceId,
                    engine: engine,
                    controller: controller
                )
            case .dwindle:
                return nil
            }
        }

        switch entry.mode {
        case .floating:
            return .floating(token: entry.token)

        case .tiling:
            switch controller.settings.workspaces.layoutType(for: workspace.name) {
            case .niri,
                 .defaultLayout:
                guard let engine = controller.niriEngine,
                      let window = engine.findNode(
                          for: entry.token,
                          in: entry.workspaceId
                      ), engine.isProjectedFocusableWindow(
                          window,
                          in: entry.workspaceId
                      ) else {
                    return nil
                }
                return routedNiriFocusFollowsMouseTarget(
                    window,
                    in: entry.workspaceId,
                    at: location,
                    afterScroll: afterScroll,
                    engine: engine,
                    controller: controller
                )

            case .dwindle:
                guard controller.dwindleEngine?.findNode(
                    for: entry.token,
                    in: entry.workspaceId
                ) != nil else {
                    return nil
                }
                return .dwindle(workspaceId: entry.workspaceId, token: entry.token)
            }
        }
    }

    private func routedNiriFocusFollowsMouseTarget(
        _ window: NiriWindow,
        in workspaceId: WorkspaceDescriptor.ID,
        at location: CGPoint,
        afterScroll: Bool,
        engine: NiriLayoutEngine,
        controller: WMController
    ) -> FocusFollowsMouseTarget? {
        if !controller.settings.focus.followsMouseOnlyFullyVisible,
           engine.isHyprVEnabled() || afterScroll || controller.axManager.hasOutstandingFrameWrite(for: window.token)
        {
            let isParked = engine.column(of: window)?.isParked == true
            let outsideRenderedFrame: Bool
            if let renderedFrame = window.renderedFrame, !renderedFrame.isEmpty {
                outsideRenderedFrame = !renderedFrame
                    .insetBy(dx: -FrameTolerance.frameWrite, dy: -FrameTolerance.frameWrite)
                    .contains(location)
            } else {
                outsideRenderedFrame = false
            }
            if isParked || outsideRenderedFrame {
                // WindowServer hit-testing can lag behind Niri's settled layout while a slow
                // client's AX frame write is still in flight. Resolve against Niri's settled
                // displayable geometry so a lagging window cannot bounce focus back.
                return settledDisplayableNiriHoverTarget(
                    at: location,
                    in: workspaceId,
                    engine: engine,
                    controller: controller
                )
            }
        }
        return niriFocusFollowsMouseTarget(window, in: workspaceId, at: location)
    }

    private func settledDisplayableNiriHoverTarget(
        at location: CGPoint,
        in workspaceId: WorkspaceDescriptor.ID,
        engine: NiriLayoutEngine,
        controller: WMController
    ) -> FocusFollowsMouseTarget? {
        var firstMatch: NiriWindow?
        for projected in engine.projectedColumns(in: workspaceId) {
            guard !projected.column.isParked else { continue }
            for window in projected.windows where firstMatch == nil || window.isFullscreen {
                guard engine.isProjectedFocusableWindow(window, in: workspaceId),
                      controller.isManagedWindowDisplayable(window.token),
                      let frame = window.renderedFrame ?? window.frame,
                      !frame.isEmpty,
                      frame.contains(location)
                else { continue }
                if window.isFullscreen {
                    return niriFocusFollowsMouseTarget(window, in: workspaceId, at: location)
                }
                firstMatch = window
            }
        }
        guard let firstMatch else { return nil }
        return niriFocusFollowsMouseTarget(firstMatch, in: workspaceId, at: location)
    }

    private func niriFocusFollowsMouseTarget(
        _ window: NiriWindow,
        in workspaceId: WorkspaceDescriptor.ID,
        at location: CGPoint
    ) -> FocusFollowsMouseTarget? {
        guard let controller else { return nil }
        if controller.settings.focus.followsMouseOnlyFullyVisible {
            guard let monitor = controller.workspaceManager.monitor(for: workspaceId),
                  let entry = controller.workspaceManager.entry(for: window.token),
                  let frame = entry.axRef.flatMap(nativeWindowFrameProvider)
                  ?? controller.shellAppWindowManager.frame(for: entry.token),
                  !frame.isEmpty,
                  monitor.frame.contains(frame),
                  frame.contains(location)
            else { return nil }
        }
        return .niri(workspaceId: workspaceId, window: window)
    }

    private func fullyVisibleNiriHoverTarget(
        at location: CGPoint,
        in workspaceId: WorkspaceDescriptor.ID,
        engine: NiriLayoutEngine
    ) -> FocusFollowsMouseTarget? {
        var firstMatch: FocusFollowsMouseTarget?
        for column in engine.projectedColumns(in: workspaceId) {
            for window in column.windows where firstMatch == nil || window.isFullscreen {
                guard engine.isProjectedFocusableWindow(window, in: workspaceId),
                      let target = niriFocusFollowsMouseTarget(window, in: workspaceId, at: location)
                else { continue }
                if window.isFullscreen { return target }
                firstMatch = target
            }
        }
        return firstMatch
    }

    private func focusFollowsMouseToken(for target: FocusFollowsMouseTarget) -> WindowToken {
        switch target {
        case let .niri(_, window):
            window.token
        case let .dwindle(_, token):
            token
        case let .floating(token):
            token
        }
    }

    func latestFocusFollowsMouseToken() -> WindowToken? {
        guard let controller,
              let sample = state.latestFocusFollowsMouseSample,
              !isInputSuppressed,
              controller.isEnabled,
              controller.focusFollowsMouseEnabled,
              !controller.isOverviewOpen(),
              !shouldBlockOwnWindowHover(at: sample.location, windowIdUnderPointer: sample.windowIdUnderPointer),
              !controller.settings.focus.lockModifier.isHeld(inRawFlags: sample.modifiersRawValue),
              !state.isMoving,
              !state.isResizing,
              !isTrackpadSwipeSessionActive,
              controller.focusPolicyEngine.evaluate(.focusFollowsMouse).allowsFocusChange,
              !externalFocusBlocksFocusFollowsMouse,
              !hasPendingNativeFullscreenTransition(at: sample.location),
              !isPointerDisplayShowingFullscreenSpace(at: sample.location),
              let target = resolveFocusFollowsMouseTarget(
                  at: sample.location,
                  windowIdUnderPointer: sample.windowIdUnderPointer
              )
        else {
            return nil
        }
        return focusFollowsMouseToken(for: target)
    }

    private func activateFocusFollowsMouseTarget(_ target: FocusFollowsMouseTarget) {
        guard let controller else { return }

        switch target {
        case let .niri(workspaceId, window):
            controller.niriLayoutHandler.activatePointerHoveredWindow(
                window,
                in: workspaceId
            )
        case let .dwindle(workspaceId, token):
            controller.niriLayoutHandler.cancelLanding()
            controller.dwindleLayoutHandler.activateWindow(
                token,
                in: workspaceId,
                origin: .focusFollowsMouse,
                layoutRefresh: false
            )
        case let .floating(token):
            controller.niriLayoutHandler.cancelLanding()
            controller.focusWindow(token, origin: .focusFollowsMouse)
        }
    }
}
