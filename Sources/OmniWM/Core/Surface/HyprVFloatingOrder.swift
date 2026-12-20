// SPDX-License-Identifier: GPL-2.0-only
import AppKit
import CoreGraphics
import Foundation
import HyprVInput

@MainActor
final class HyprVFloatingOrder {
    struct Move: Hashable {
        let window: UInt32
        let tile: UInt32
    }

    static let shared = HyprVFloatingOrder()
    private var watchdog: Task<Void, Never>?
    private var persistentOverlap: Set<Move> = []
    private var watchdogAttempts = 0

    // Some apps reorder themselves after the last activation notification.
    // Only sample WindowServer when a visible workspace actually mixes modes.
    func start(_ controller: WMController) {
        stop()
        watchdog = Task { @MainActor [weak controller] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
                guard let controller else { return }
                guard verifyTask == nil, pending == nil, NSEvent.pressedMouseButtons == 0,
                      controller.hasStartedServices, !controller.isLockScreenActive else { continue }
                update(controller, checking: true, watchdogPass: true)
            }
        }
    }

    func stop() {
        watchdog?.cancel()
        watchdog = nil
        cancel()
    }

    // A pending sample becomes invalid if the workspace changes or management stops.
    struct OrderPass {
        private var generation: UInt64 = 0
        private var active = false
        private var dirty = false
        enum Result { case discarded, resample, verify }

        mutating func begin() -> UInt64? {
            if active { dirty = true; return nil }
            active = true
            generation &+= 1
            return generation
        }
        mutating func finish(_ ticket: UInt64) -> Result {
            guard ticket == generation, active else { return .discarded }
            active = false
            defer { dirty = false }
            return dirty ? .resample : .verify
        }
        mutating func invalidate() {
            active = false
            dirty = false
            generation &+= 1
        }
    }

    private var pass = OrderPass()
    private var restoreTask: Task<Void, Never>?
    private var pending: Task<Void, Never>?
    private var verifyTask: Task<Void, Never>?
    // An activation we generate is not a new user action. Even a transient
    // correct rank during the handoff must not rearm the same float.
    struct RepairGate {
        private var click: UInt32?
        private var repaired: [UInt32: TimeInterval] = [:]
        private var sampleTime: TimeInterval = 0
        private var clearSince: TimeInterval?

        mutating func observe(click: UInt32, clear: Bool, now: TimeInterval) {
            sampleTime = now
            if self.click != click {
                self.click = click
                repaired.removeAll()
                clearSince = nil
            }
            if clear {
                if let since = clearSince {
                    if now - since >= 0.4 { repaired.removeAll() }
                } else { clearSince = now }
            } else { clearSince = nil }
        }

        func allows(_ window: UInt32) -> Bool {
            guard let first = repaired[window] else { return true }
            return sampleTime - first >= 0.12
        }
        func isRetry(_ window: UInt32) -> Bool { repaired[window] != nil }
        mutating func record(_ windows: Set<UInt32>) {
            // Permit one delayed retry if WindowServer still shows an inversion.
            for window in windows {
                repaired[window] = repaired[window] == nil ? sampleTime : .infinity
            }
        }
    }

    private var gate = RepairGate()
    private var restoringFocus: Bool { restoreTask != nil }
    private var lastHandoff = -TimeInterval.infinity
    private var attempted: Set<Move> = []

    func refresh(_ controller: WMController, retry: Bool = false) {
        guard HyprVEnabled(), controller.isEnabled, controller.hasStartedServices, !OmniHyprLayers.shared.inOverview else { return }
        if retry {
            if controller.workspaceManager.visibleWorkspaceIds().contains(where: {
                controller.workspaceManager.floatingEntries(in: $0).contains(where: {
                    controller.workspaceManager.isFloatingWindowDisplayable($0)
                })
            }) { verify(controller) }
        }
        guard pending == nil else { return }
        pending = Task { @MainActor [weak controller] in
            try? await Task.sleep(for: .milliseconds(8))
            guard !Task.isCancelled else { return }
            self.pending = nil
            if let controller { self.update(controller) }
        }
    }

    func cancel() {
        HyprVVerifyOrder(nil)
        pass.invalidate()
        persistentOverlap.removeAll()
        watchdogAttempts = 0
        lastHandoff = -.infinity
        restoreTask?.cancel()
        restoreTask = nil
        verifyTask?.cancel()
        verifyTask = nil
        pending?.cancel()
        pending = nil
        attempted.removeAll()
        gate = RepairGate()
    }

    // Do not restart the deadline on every WindowServer notification. A
    // transaction may itself produce notifications without changing ranks.
    private func verify(_ controller: WMController) {
        guard verifyTask == nil else { return }
        verifyTask = Task { @MainActor [weak controller] in
            for delay in [24, 40, 96, 240] {
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                guard let controller else { break }
                self.update(controller, checking: true)
            }
            self.verifyTask = nil
        }
    }

    // A single observation, even a scheduled check, cannot justify a focus change.
    nonisolated static func confirmedMoves(_ current: [Move], after previous: Set<Move>) -> [Move] {
        current.filter { previous.contains($0) }
    }

    // Only repair actual overlap. An off-screen strip or an attached sheet
    // must never cause an application activation.
    nonisolated static func covered(
        ordered: [WindowServerInfo], tiles: Set<UInt32>, floats: Set<UInt32>, bounds: CGRect
    ) -> [UInt32] {
        let parents = Set(ordered.map(\.parentId))
        var blockers: [WindowServerInfo] = []
        var result: [UInt32] = []
        for item in ordered {
            guard !item.hasModalTag, !item.hasParentWindow, !parents.contains(item.id),
                  item.frame.intersects(bounds) else { continue }
            if tiles.contains(item.id) {
                blockers.append(item)
            } else if floats.contains(item.id), blockers.contains(where: {
                $0.level == item.level && !$0.frame.intersection(item.frame).intersection(bounds).isEmpty
            }) {
                result.append(item.id)
            }
        }
        return result
    }

    private func update(
        _ controller: WMController, checking: Bool = false, watchdogPass: Bool = false,
        verified: Bool = false
    ) {
        guard !restoringFocus, !OmniHyprLayers.shared.inOverview, controller.isEnabled,
              !controller.isOverviewOpen(), controller.automationRefusal == nil, !controller.isLockScreenActive,
              !controller.isSystemModalFocusActive,
              controller.hasStartedServices, !controller.isFrontmostAppLockScreen(),
              !controller.layoutRefreshController.workspaceSwipe.hasPresentation else { return }

        let manager = controller.workspaceManager
        let workspaces = manager.visibleWorkspaceIds().compactMap { id -> ([WindowState], [WindowState])? in
            let tiles = manager.tiledEntries(in: id).filter { controller.isManagedWindowDisplayable($0) }
            let floats = manager.floatingEntries(in: id).filter { manager.isFloatingWindowDisplayable($0) }
            return tiles.isEmpty || floats.isEmpty ? nil : (tiles, floats)
        }
        guard !workspaces.isEmpty else {
            if !verified { submit(controller, tiles: [], info: [:], checking: checking, watchdogPass: watchdogPass) }
            HyprVVerifyOrder(nil)
            gate = RepairGate()
            attempted.removeAll()
            persistentOverlap.removeAll()
            return
        }

        let sky = SkyLight.shared
        let ranks = sky.onScreenWindowRanksFrontToBack()
        guard !ranks.isEmpty, let info = sky.queryWindowInfo(windowIds: Set(ranks.keys)) else { return }

        func matchingIDs(_ entries: [WindowState]) -> Set<UInt32> {
            Set(entries.compactMap { entry -> UInt32? in
                guard let id = UInt32(exactly: entry.windowId), info[id]?.pid == entry.pid else { return nil }
                return id
            })
        }

        let groups = workspaces.map { (matchingIDs($0.0), matchingIDs($0.1)) }
        if !verified {
            let targets = Set(groups.filter { !$0.1.isEmpty }.flatMap { $0.0 })
            submit(controller, tiles: targets, info: info, checking: checking, watchdogPass: watchdogPass)
            return
        }

        // The pre-change rank list is never used for focus or raising decisions.
        let ordered = ranks.sorted { $0.value < $1.value }.compactMap { info[$0.key] }
        let moves = groups.flatMap { tiles, floats -> [Move] in
            guard let tile = tiles.first, let entry = manager.entry(forWindowId: Int(tile)),
                  let monitor = manager.monitor(for: entry.workspaceId) else { return [] }
            let bounds = ScreenCoordinateSpace.toWindowServer(rect: monitor.visibleFrame)
            let obscured = Set(Self.covered(ordered: ordered, tiles: tiles, floats: floats, bounds: bounds))
            return Self.plan(ordered: ordered, tiles: tiles, floats: obscured)
        }
        // Order notifications from our transaction can arrive even when WindowServer
        // rejects a move. Retry it on a new focus, activation or pointer event.
        let click = CGEventSource.counterForEventType(.combinedSessionState, eventType: .leftMouseDown)
        gate.observe(click: click, clear: moves.isEmpty, now: ProcessInfo.processInfo.systemUptime)
        if moves.isEmpty {
            HyprVVerifyOrder(nil)
            attempted.removeAll()
            persistentOverlap.removeAll()
            watchdogAttempts = 0
            return
        }
        if watchdogPass {
            let key = Set(moves)
            if key != persistentOverlap {
                persistentOverlap = key
                watchdogAttempts = 0
            }
            guard !key.isEmpty, watchdogAttempts < 3 else { return }
            watchdogAttempts += 1
        }
        attempted.formIntersection(moves)
        let outstanding = checking ? moves : moves.filter { gate.allows($0.window) }
        guard NSEvent.pressedMouseButtons == 0 else { return }
        guard !outstanding.isEmpty else { return }
        let confirmed = Self.confirmedMoves(outstanding, after: attempted)
        if !checking || confirmed.isEmpty { verify(controller) }
        if !confirmed.isEmpty, repairCoveredBatch(controller, moves: confirmed, groups: groups, ordered: ordered) {
            return
        }
        guard checking || !attempted.isSuperset(of: outstanding) else { return }
        let tiles = Set(outstanding.map(\.tile)).map { String($0) }.joined(separator: ",")
        // First pass uses non-activating AXRaise and relative ordering.
        let floats = outstanding.compactMap { move -> String? in
            guard let pid = info[move.window]?.pid else { return nil }
            return "\(move.window)=\(pid)"
        }.joined(separator: ",")
        // A correctly stacked frontmost panel may own focus while another
        // float is covered. Include it for validation, never as a raise target.
        let eligible = Self.focusOwners(for: outstanding, groups: groups)
        let owners = eligible.map { String($0) }.joined(separator: ",")
        HyprVVerifyOrder("order:" + tiles + ":" + floats + ":" + owners)
        attempted.formUnion(outstanding)
        _ = sky.withTransaction { transaction in
            for move in outstanding {
                sky.transactions.transactionOrderWindow(transaction, move.window, SkyLightWindowOrder.above.rawValue, move.tile)
            }
        }
    }

    private func submit(
        _ controller: WMController, tiles: Set<UInt32>, info: [UInt32: WindowServerInfo],
        checking: Bool, watchdogPass: Bool
    ) {
        guard let ticket = pass.begin() else { return }
        let click = CGEventSource.counterForEventType(.combinedSessionState, eventType: .leftMouseDown)
        let visible = controller.workspaceManager.visibleWorkspaceIds()
        let focus = controller.workspaceManager.nativeManagedFocusToken
        OmniHyprLayers.shared.reconcile(tiles, info: info) { [weak controller] in
            let result = self.pass.finish(ticket)
            guard result != .discarded, let controller else { return }
            guard result == .verify, visible == controller.workspaceManager.visibleWorkspaceIds(),
                  focus == controller.workspaceManager.nativeManagedFocusToken,
                  CGEventSource.counterForEventType(.combinedSessionState, eventType: .leftMouseDown) == click
            else {
                self.refresh(controller, retry: true)
                return
            }
            self.update(controller, checking: checking, watchdogPass: watchdogPass, verified: true)
        }
    }

    nonisolated static func repairOrder(
        ordered: [WindowServerInfo], floats: Set<UInt32>, covered: Set<UInt32>, owner: UInt32
    ) -> [UInt32] {
        guard let last = ordered.lastIndex(where: { covered.contains($0.id) }) else { return [] }
        let parents = Set(ordered.map(\.parentId))
        // Rebuild bottom-to-top, including floats that were already in front.
        // Otherwise lifting just the covered one reverses the user's float stack.
        var lifted: [WindowServerInfo] = []
        for row in ordered[...last].reversed() {
            guard floats.contains(row.id), row.id != owner, !row.hasParentWindow,
                  !row.hasModalTag, !parents.contains(row.id) else { continue }
            // Disjoint panels need no activation to preserve visual order.
            if covered.contains(row.id) || lifted.contains(where: {
                row.frame.isEmpty || $0.frame.isEmpty || !$0.frame.intersection(row.frame).isEmpty
            }) { lifted.append(row) }
        }
        return lifted.map(\.id)
    }

    private func repairCoveredBatch(
        _ controller: WMController, moves: [Move], groups: [(Set<UInt32>, Set<UInt32>)],
        ordered: [WindowServerInfo]
    ) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        let manager = controller.workspaceManager
        guard now - lastHandoff > 0.08, NSEvent.pressedMouseButtons == 0,
              let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              let token = controller.axEventHandler.focusedWindowToken(for: pid)
                  ?? manager.nativeManagedFocusToken, token.pid == pid,
              let id = UInt32(exactly: token.windowId),
              let group = groups.first(where: { $0.0.contains(id) || $0.1.contains(id) }),
              let owner = ordered.first(where: { $0.id == id && $0.pid == pid }),
              !owner.hasParentWindow, !owner.hasModalTag, !ordered.contains(where: { $0.parentId == id }),
              let ref = manager.entry(for: token)?.axRef,
              controller.canFocusWindow(pid: pid, windowId: token.windowId) else { return false }
        let covered = Set(moves.map(\.window)).intersection(group.1).filter { gate.allows($0) }
        guard !covered.isEmpty else { return false }
        let candidates = Set(ordered.compactMap { row -> UInt32? in
            guard row.level == owner.level, group.1.contains(row.id),
                  let entry = manager.entry(forWindowId: Int(row.id)), entry.pid == row.pid,
                  entry.axRef != nil, manager.isFloatingWindowDisplayable(entry) else { return nil }
            return row.id
        })
        let batch = Self.repairOrder(ordered: ordered, floats: candidates,
                                     covered: covered.intersection(candidates), owner: id)
        guard !batch.isEmpty, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              NSEvent.pressedMouseButtons == 0 else { return false }
        lastHandoff = now
        let retry = covered.contains(where: { gate.isRetry($0) })
        let click = CGEventSource.counterForEventType(.combinedSessionState, eventType: .leftMouseDown)
        HyprVVerifyOrder(nil)
        var raised = Set<UInt32>()
        for wid in batch {
            guard let entry = manager.entry(forWindowId: Int(wid)) else { continue }
            if controller.performWindowFronting(entry) { raised.insert(wid) }
        }
        guard !raised.isEmpty else { return false }
        gate.record(covered.intersection(raised))
        if retry, let last = batch.last(where: { raised.contains($0) }),
           let lastPID = manager.entry(forWindowId: Int(last))?.pid {
            // Some apps apply AXRaise on their next run loop. Returning the
            // keyboard immediately can cancel the raise. Yield only on retry.
            restoreTask = Task { @MainActor [weak controller] in
                do { try await Task.sleep(for: .milliseconds(32)) } catch { return }
                defer { self.restoreTask = nil }
                guard let controller, controller.isEnabled, !OmniHyprLayers.shared.inOverview, !controller.isLockScreenActive,
                      !controller.isOverviewOpen(), !controller.isSystemModalFocusActive,
                      !controller.layoutRefreshController.workspaceSwipe.hasPresentation,
                      NSEvent.pressedMouseButtons == 0,
                      CGEventSource.counterForEventType(.combinedSessionState, eventType: .leftMouseDown) == click,
                      NSWorkspace.shared.frontmostApplication?.processIdentifier == lastPID,
                      let current = controller.axEventHandler.focusedWindowToken(for: lastPID),
                      current.windowId == Int(last),
                      let entry = controller.workspaceManager.entry(for: token),
                      controller.workspaceManager.visibleWorkspaceIds().contains(entry.workspaceId),
                      let liveRef = entry.axRef,
                      controller.canFocusWindow(pid: pid, windowId: token.windowId) else { return }
                controller.windowFocusOperations.focusSpecificWindow(pid, id, liveRef.element)
                if group.1.contains(id) { controller.windowFocusOperations.raiseWindow(liveRef.element) }
            }
        } else {
            // Return key ownership without AXRaise on the tile.
            controller.windowFocusOperations.focusSpecificWindow(pid, id, ref.element)
            if group.1.contains(id) { controller.windowFocusOperations.raiseWindow(ref.element) }
        }
        return true
    }

    nonisolated static func focusOwners(
        for moves: [Move], groups: [(Set<UInt32>, Set<UInt32>)]
    ) -> Set<UInt32> {
        var owners = Set<UInt32>()
        for (tiles, floats) in groups where moves.contains(where: {
            tiles.contains($0.tile) && floats.contains($0.window)
        }) {
            owners.formUnion(tiles)
            owners.formUnion(floats)
        }
        return owners
    }

    nonisolated static func plan(
        ordered: [WindowServerInfo],
        tiles: Set<UInt32>,
        floats: Set<UInt32>
    ) -> [Move] {
        let parents = Set(ordered.lazy.map(\.parentId).filter { $0 != 0 })
        var firstTileByLevel: [Int32: UInt32] = [:]
        var moves: [Move] = []
        for window in ordered {
            guard !window.hasModalTag, !window.hasParentWindow else { continue }
            if tiles.contains(window.id) {
                if firstTileByLevel[window.level] == nil {
                    firstTileByLevel[window.level] = window.id
                }
            } else if floats.contains(window.id), !parents.contains(window.id),
                      let tile = firstTileByLevel[window.level] {
                // Inserting each float directly above the tile preserves their front-to-back order.
                moves.append(Move(window: window.id, tile: tile))
            }
        }
        return moves
    }
}
