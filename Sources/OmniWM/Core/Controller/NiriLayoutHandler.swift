// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 OmniNull — https://github.com/OmniNull/OmniWM

import AppKit
import Foundation
import QuartzCore

@MainActor func hasPendingNiriAnimationWork(
    state: ViewportState,
    driver: AnimationDriver,
    engine: NiriLayoutEngine,
    workspaceId: WorkspaceDescriptor.ID
) -> Bool {
    state.hasPendingOffsetAnimation
        || driver.hasMotion(in: workspaceId)
        || engine.hasAnyWindowAnimationsRunning(in: workspaceId)
        || engine.hasAnyColumnAnimationsRunning(in: workspaceId)
}

struct StructuralMutation: Equatable {
    let sourceWorkspaceId: WorkspaceDescriptor.ID
    let destinationWorkspaceId: WorkspaceDescriptor.ID
    let selectedHandle: WindowHandle
    let scrollWorkspaceId: WorkspaceDescriptor.ID?
    var preservesViewport = false

    var affectedWorkspaceIds: Set<WorkspaceDescriptor.ID> {
        if sourceWorkspaceId == destinationWorkspaceId {
            return [sourceWorkspaceId]
        }
        return [sourceWorkspaceId, destinationWorkspaceId]
    }
}

enum StructuralMutationOutcome: Equatable {
    case changed(StructuralMutation)
    case atWorkspaceEdge
    case unchanged

    var mutation: StructuralMutation? {
        guard case let .changed(mutation) = self else { return nil }
        return mutation
    }

    var didMutate: Bool {
        mutation != nil
    }
}

@MainActor final class NiriLayoutHandler {
    weak var controller: WMController?
    var layoutStepClock: @MainActor () -> TimeInterval = { CACurrentMediaTime() }
    var overflowReports: [WindowToken: TimeInterval] = [:]
    var isOverflowCheckScheduled = false
    var unshownOverflowMessage: UnshownOverflowMessage?
    var preservedOverviewViewports: Set<WorkspaceDescriptor.ID> = []

    struct NiriLayoutPass {
        let motion: MotionSnapshot
        let wsId: WorkspaceDescriptor.ID
        let engine: NiriLayoutEngine
        let monitor: Monitor
        let orientation: Monitor.Orientation
        let insetFrame: CGRect
        let gap: CGFloat
        let windows: [LayoutWindowSnapshot]
        let windowTokens: [WindowToken]

        var interactionContext: NiriInteractionContext {
            NiriInteractionContext(
                workspaceId: wsId, motion: motion, workingFrame: insetFrame,
                gaps: gap, orientation: orientation
            )
        }

        var primarySpanKeyPath: KeyPath<NiriContainer, CGFloat> {
            switch orientation {
            case .horizontal: \.cachedWidth
            case .vertical: \.cachedHeight
            }
        }
    }

    struct RemovalContext {
        var existingHandleIds: Set<WindowToken>
        var wasEmptyBeforeSync: Bool
        var removalResult: NiriLayoutEngine.NiriRemovalResult
        var externallyRemovedColumn: Bool

        var removedColumn: Bool {
            externallyRemovedColumn || !removalResult.removedColumnIndicesBefore.isEmpty
        }
    }

    struct InsertionContext {
        var newTokens: [WindowToken]
        var tabLocalTokens: Set<WindowToken>
        var viewOriginBeforeInsertion: CGFloat?
    }

    struct ArrivalContext {
        var activateWindowToken: WindowToken?
        var rememberedFocusToken: WindowToken?
        var hasNewWindowArrival: Bool
        var shouldStartScrollForNewWindow: Bool
    }

    struct NiriStructuralMutation {
        let operation: LayoutOperation
        var stackSwap: (oldFrames: [WindowToken: CGRect], yContainmentFrame: CGRect?)?
    }

    enum WindowTarget {
        case focused
        case window(WindowHandle)
    }

    private struct PendingLanding: Equatable {
        let workspace: WorkspaceDescriptor.ID
        let token: WindowToken
        let source: WindowToken?
        let origin: ManagedFocusOrigin
    }

    private var pendingLanding: PendingLanding?
    private var landingFrameWait: Task<Void, Never>?

    func hasPendingLanding(in workspace: WorkspaceDescriptor.ID) -> Bool {
        pendingLanding?.workspace == workspace
    }

    func pendingLandingToken(in workspace: WorkspaceDescriptor.ID) -> WindowToken? {
        guard let pendingLanding, pendingLanding.workspace == workspace else { return nil }
        return pendingLanding.token
    }

    func hasPendingHoverLanding(for token: WindowToken) -> Bool {
        pendingLanding?.origin == .focusFollowsMouse && pendingLanding?.token == token
    }

    func shouldFinishLandingBeforeHoverReplay(in workspace: WorkspaceDescriptor.ID) -> Bool {
        guard let pendingLanding, pendingLanding.workspace == workspace else { return false }
        return pendingLanding.origin != .focusFollowsMouse
    }

    func cancelLanding(in workspace: WorkspaceDescriptor.ID? = nil) {
        guard let pendingLanding, workspace == nil || pendingLanding.workspace == workspace else { return }
        self.pendingLanding = nil
        landingFrameWait?.cancel()
        landingFrameWait = nil
    }

    func deferWhileScrolling(
        _ window: NiriWindow, in ws: WorkspaceDescriptor.ID, origin: ManagedFocusOrigin
    ) -> Bool {
        guard !window.isFullscreen, let controller, controller.motionPolicy.animationsEnabled,
              let engine = controller.niriEngine, engine.isHyprVEnabled(),
              let monitor = controller.workspaceManager.monitor(for: ws),
              resolvedOrientation(for: ws, monitor: monitor, engine: engine) == .horizontal,
              controller.workspaceManager.animationDriver.hasMotion(in: ws),
              !controller.workspaceManager.animationDriver.hasGesture(in: ws),
              origin == .pointerHover || !controller.workspaceManager.animationDriver.hasUserMotion(in: ws)
        else { return false }
        if !hasScrollAnimation(for: ws) {
            controller.layoutRefreshController.startScrollAnimation(for: ws)
        }
        guard hasScrollAnimation(for: ws) else { return false }
        landingFrameWait?.cancel()
        landingFrameWait = nil
        pendingLanding = PendingLanding(
            workspace: ws, token: window.token, source: controller.workspaceManager.nativeManagedFocusToken,
            origin: origin
        )
        return true
    }

    func finishLanding(in ws: WorkspaceDescriptor.ID) {
        guard let landing = pendingLanding, landing.workspace == ws else { return }
        if let controller, controller.axManager.hasOutstandingFrameWrite(for: landing.token),
           landing.origin != .focusFollowsMouse || !landedAtTarget(landing, in: controller)
        {
            landingFrameWait = Task { @MainActor [weak self] in
                // AX workers can still be applying the final viewport after the display link stops.
                for _ in 0 ..< 40 {
                    do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
                    guard let self, pendingLanding == landing, let controller = self.controller else { return }
                    if !controller.axManager.hasOutstandingFrameWrite(for: landing.token)
                        || (landing.origin == .focusFollowsMouse && landedAtTarget(landing, in: controller))
                    {
                        completeLanding(landing)
                        return
                    }
                }
                self?.completeLanding(landing)
            }
        } else {
            completeLanding(landing)
        }
    }

    private func landedAtTarget(_ landing: PendingLanding, in controller: WMController) -> Bool {
        guard let target = controller.niriEngine?.findNode(for: landing.token, in: landing.workspace)?.renderedFrame,
              let native = SkyLight.shared.currentWindowBounds(UInt32(landing.token.windowId))
        else { return false }
        let actual = ScreenCoordinateSpace.toAppKit(rect: native)
        return abs(actual.minX - target.minX) <= FrameTolerance.frameWrite
    }

    private func completeLanding(_ landing: PendingLanding) {
        guard pendingLanding == landing else { return }
        defer { cancelLanding(in: landing.workspace) }
        guard let controller, controller.activeWorkspace()?.id == landing.workspace,
              controller.automationRefusal == nil, !controller.isSystemModalFocusActive,
              controller.workspaceManager.nativeManagedFocusToken == landing.source,
              controller.isManagedWindowDisplayable(landing.token),
              let node = controller.niriEngine?.findNode(for: landing.token, in: landing.workspace),
              controller.workspaceManager.niriViewportState(for: landing.workspace).selectedNodeId == node.id
        else { return }
        if let target = node.renderedFrame,
           let monitor = controller.workspaceManager.monitor(for: landing.workspace),
           let native = SkyLight.shared.currentWindowBounds(UInt32(landing.token.windowId)) {
            let actual = ScreenCoordinateSpace.toAppKit(rect: native)
            let viewport = controller.niriWorkingFrame(for: monitor)
            let isAtTarget = abs(actual.minX - target.minX) <= FrameTolerance.frameWrite
            let isFullyVisible = actual.minX >= viewport.minX && actual.maxX <= viewport.maxX
            guard isAtTarget || isFullyVisible else { return }
        }
        controller.focusWindow(
            landing.token, origin: landing.origin, raisesWindow: false, defersRetryRaise: true,
            requiresWorkerRaise: true, queuesCoveredFocus: true
        )
    }

    var scrollAnimationByDisplay: [CGDirectDisplayID: WorkspaceDescriptor.ID] = [:]
    var laidOutExclusions: [WorkspaceDescriptor.ID: Set<WindowToken>] = [:]
    var stackFramesBeforeExclusion: [WorkspaceDescriptor.ID: [WindowToken: CGRect]] = [:]
    var viewsBeforeExclusion: [WorkspaceDescriptor.ID: [NodeId: ExcludedColumnView]] = [:]

    struct ExcludedColumnView {
        let before: CGFloat
        let columnIds: [NodeId]
        let widths: [ProportionalSize]
    }

    init(controller: WMController?) {
        self.controller = controller
    }

    func requestLayoutCommandRelayout(
        in workspaceId: WorkspaceDescriptor.ID,
        postLayout: LayoutRefreshController.PostLayoutAction? = nil
    ) {
        controller?.layoutRefreshController.requestLayoutCommandRelayout(
            affectedWorkspaceIds: [workspaceId],
            postLayout: postLayout
        )
    }

    func recordLayoutOperation(
        _ operation: LayoutOperation,
        in workspaceId: WorkspaceDescriptor.ID,
        source: WMEventSource = .command
    ) {
        controller?.workspaceManager.recordLayoutOperation(operation, in: workspaceId, source: source)
    }

    func focusSelectedWindowAndRequestRelayout(
        in workspaceId: WorkspaceDescriptor.ID,
        raisesWindow: Bool = true,
        defersRetryRaise: Bool = false,
        queuesCoveredFocus: Bool = false,
        checksLandingCoverage: Bool = false
    ) {
        guard let controller else { return }
        let viewportState = controller.workspaceManager.niriViewportState(for: workspaceId)
        if let selectedNodeId = viewportState.selectedNodeId,
           let selectedWindow = controller.niriEngine?.findNode(
               by: selectedNodeId,
               in: workspaceId
           ) as? NiriWindow,
           controller.workspaceManager.entry(for: selectedWindow.token)?.workspaceId == workspaceId,
           !controller.isManagedWindowSuppressedByMacOS(selectedWindow.token)
        {
            let primaryNavigation = !raisesWindow && defersRetryRaise
            let crossesFullscreen = primaryNavigation && hasFullscreenOverlap(with: selectedWindow, in: workspaceId)
            let origin: ManagedFocusOrigin = primaryNavigation && !crossesFullscreen
                ? .primaryNavigation : .keyboardOrProgrammatic
            if !crossesFullscreen, !selectedWindow.isFullscreen,
               deferWhileScrolling(selectedWindow, in: workspaceId, origin: origin) {
                requestLayoutCommandRelayout(in: workspaceId)
                return
            }
            cancelLanding()
            controller.focusWindow(
                selectedWindow.token,
                origin: origin,
                raisesWindow: raisesWindow,
                defersRetryRaise: defersRetryRaise,
                requiresWorkerRaise: crossesFullscreen,
                queuesCoveredFocus: queuesCoveredFocus,
                checksNiriLandingCoverage: checksLandingCoverage && !crossesFullscreen
            )
        }
        requestLayoutCommandRelayout(in: workspaceId)
    }

    private func hasFullscreenOverlap(
        with selectedWindow: NiriWindow,
        in workspaceId: WorkspaceDescriptor.ID
    ) -> Bool {
        guard let controller,
              let windows = controller.niriEngine?.root(for: workspaceId)?.allWindows,
              selectedWindow.isFullscreen || windows.contains(where: \.isFullscreen),
              let monitor = controller.workspaceManager.monitor(for: workspaceId),
              let selectedFrame = selectedWindow.renderedFrame,
              let selectedEntry = controller.workspaceManager.entry(for: selectedWindow.token),
              selectedEntry.layoutReason == .standard,
              selectedEntry.hiddenState == nil || selectedEntry.hiddenState?.offscreenSide != nil
        else { return false }
        let viewport = controller.niriWorkingFrame(for: monitor)
        let visibleSelectedFrame = selectedFrame.intersection(viewport)
        let enteringViewport = selectedEntry.hiddenState != nil || visibleSelectedFrame.isEmpty
        let overlapArea = enteringViewport ? viewport : visibleSelectedFrame

        return windows.contains { window in
            guard window !== selectedWindow,
                  window.isFullscreen || (selectedWindow.isFullscreen && !enteringViewport),
                  let entry = controller.workspaceManager.entry(for: window.token),
                  entry.workspaceId == workspaceId,
                  entry.mode == .tiling,
                  entry.layoutReason == .standard,
                  entry.hiddenState == nil,
                  !controller.workspaceManager.isWindowSuppressedByMacOS(entry),
                  let frame = window.renderedFrame
            else { return false }
            let overlap = frame.intersection(overlapArea)
            return !overlap.isEmpty
        }
    }

    func activatePointerHoveredWindow(
        _ window: NiriWindow,
        in workspaceId: WorkspaceDescriptor.ID
    ) {
        guard let controller, let engine = controller.niriEngine else { return }
        var shouldStartScrollAnimation = false
        var shouldRequestRelayout = false

        controller.workspaceManager.withNiriViewportState(for: workspaceId) { state in
            activateNode(
                window,
                in: workspaceId,
                state: &state,
                options: .init(
                    layoutRefresh: false,
                    axFocus: false,
                    startAnimation: false
                )
            )
            // Keep the same spring as directional navigation. Its epsilon
            // determines the entire duration, not just the final pixel.
            shouldStartScrollAnimation = state.hasPendingOffsetAnimation
            shouldRequestRelayout = state.offsetTransition.kind == .jump
        }

        if shouldStartScrollAnimation {
            startScrollAnimationIfNeeded(
                for: workspaceId,
                state: controller.workspaceManager.niriViewportState(for: workspaceId),
                engine: engine
            )
        }
        if deferWhileScrolling(window, in: workspaceId, origin: .focusFollowsMouse) { return }
        cancelLanding()
        // Keep cross-app focus IPC off the display-link thread during pointer-driven scrolling.
        controller.focusWindow(
            window.token, origin: .focusFollowsMouse,
            raisesWindow: !shouldStartScrollAnimation,
            requiresWorkerRaise: shouldStartScrollAnimation,
            queuesCoveredFocus: shouldStartScrollAnimation
        )
        if shouldRequestRelayout && !shouldStartScrollAnimation {
            requestLayoutCommandRelayout(in: workspaceId)
        }
    }
}

struct NodeActivationOptions {
    var activateWindow: Bool = true
    var ensureVisible: Bool = true
    var preserveViewportAnchor: Bool = false
    var updateTimestamp: Bool = true
    var layoutRefresh: Bool = true
    var axFocus: Bool = true
    var focusOrigin: ManagedFocusOrigin = .keyboardOrProgrammatic
    var startAnimation: Bool = true
    var clickFocusWithoutScrolling: Bool = false
}

@MainActor struct NiriOperationContext {
    let controller: WMController
    let engine: NiriLayoutEngine
    let motion: MotionSnapshot
    let wsId: WorkspaceDescriptor.ID
    let windowNode: NiriWindow
    let monitor: Monitor
    let orientation: Monitor.Orientation
    let workingFrame: CGRect
    let gaps: CGFloat

    func interactionContext(motion: MotionSnapshot) -> NiriInteractionContext {
        NiriInteractionContext(
            workspaceId: wsId, motion: motion, workingFrame: workingFrame,
            gaps: gaps, orientation: orientation
        )
    }

    func preparePredictedAnimation(
        state: ViewportState,
        oldFrames: [WindowToken: CGRect],
        yContainmentFrame: CGRect? = nil,
        edgeTuck: NiriEdgeTuck = .settledOnly
    ) {
        let animationTime = (engine.animationClock?.now() ?? CACurrentMediaTime()) + 2.0
        _ = engine.triggerMoveAnimations(
            in: wsId,
            oldFrames: oldFrames,
            newFrames: predictedFrames(state: state, at: animationTime, edgeTuck: edgeTuck),
            motion: motion,
            yContainmentFrame: yContainmentFrame
        )
    }

    func tuckForStackSwap(before: ViewportState, after: ViewportState) -> NiriEdgeTuck {
        guard before.activeColumnIndex == after.activeColumnIndex,
              before.viewOffset == after.viewOffset,
              !after.hasPendingOffsetAnimation,
              !controller.workspaceManager.animationDriver.hasMotion(in: wsId),
              !engine.hasAnyColumnAnimationsRunning(in: wsId)
        else { return .settledOnly }
        return .windowAnimations(engine.windowAnimationAxes(in: wsId))
    }

    func predictedFrames(
        state: ViewportState, at animationTime: TimeInterval, edgeTuck: NiriEdgeTuck = .settledOnly
    ) -> [WindowToken: CGRect] {
        let scale = NSScreen.screens.first(where: { $0.displayId == monitor.displayId })?
            .backingScaleFactor ?? 2.0
        let layoutFrames = controller.layoutFrames(for: monitor, scale: scale)
        let workingArea = WorkingAreaContext(
            workingFrame: workingFrame,
            singleWindowFrame: layoutFrames.workingFrame,
            borderSafeFillFrame: layoutFrames.borderSafeFillFrame,
            fullscreenLayoutFrame: controller.niriFullscreenLayoutFrame(
                layoutFrames.fullscreenLayoutFrame,
                workingFrame: layoutFrames.workingFrame,
                roomGapLimits: layoutFrames.roomGapLimits,
                monitor: monitor,
                gap: gaps
            ),
            viewFrame: monitor.frame,
            scale: scale
        )
        let layoutGaps = LayoutGaps(
            horizontal: gaps,
            vertical: gaps
        )
        return engine.calculateCombinedLayoutUsingPools(
            in: wsId,
            monitor: monitor,
            gaps: layoutGaps,
            state: state,
            workingArea: workingArea,
            animationTime: animationTime,
            edgeTuck: edgeTuck
        ).frames
    }

    func settledFrames(state: ViewportState) -> [WindowToken: CGRect] {
        predictedFrames(state: state, at: .infinity)
    }

    func preparePredictedSizeAnimation(state: ViewportState, oldFrames: [WindowToken: CGRect]) {
        let now = engine.animationClock?.now() ?? CACurrentMediaTime()
        engine.animateFilledSizeChanges(
            in: wsId,
            oldFrames: oldFrames,
            newFrames: engine.framesIncludingSizeAnimations(settledFrames(state: state), in: wsId, at: now),
            motion: motion,
            orientation: orientation
        )
    }

    func prepareCapturedAnimation(oldFrames: [WindowToken: CGRect]) {
        let newFrames = engine.captureWindowFrames(in: wsId)
        _ = engine.triggerMoveAnimations(
            in: wsId,
            oldFrames: oldFrames,
            newFrames: newFrames,
            motion: motion
        )
    }
}

extension NiriLayoutHandler: LayoutSizable {}
