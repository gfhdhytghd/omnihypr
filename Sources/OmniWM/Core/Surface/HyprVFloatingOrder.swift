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
        watchdog?.cancel()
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

    private var pending: Task<Void, Never>?
    private var verifyTask: Task<Void, Never>?
    private var handoffs: [TimeInterval] = []
    private var attempted: Set<Move> = []

    func refresh(_ controller: WMController, retry: Bool = false) {
        guard HyprVEnabled() else { return }
        if retry {
            attempted.removeAll()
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
        verifyTask?.cancel()
        verifyTask = nil
        pending?.cancel()
        pending = nil
        attempted.removeAll()
    }

    // Do not restart the deadline on every WindowServer notification. A
    // transaction may itself produce notifications without changing ranks.
    private func verify(_ controller: WMController) {
        guard verifyTask == nil else { return }
        verifyTask = Task { @MainActor [weak controller] in
            for delay in [48, 98, 180, 260] {
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                guard let controller else { break }
                self.update(controller, checking: true)
            }
            self.verifyTask = nil
        }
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

    private func update(_ controller: WMController, checking: Bool = false, watchdogPass: Bool = false) {
        guard controller.isEnabled, !controller.isOverviewOpen(), controller.automationRefusal == nil, !controller.isLockScreenActive,
              !controller.isSystemModalFocusActive,
              !controller.hasStartedServices || !controller.isFrontmostAppLockScreen(),
              !controller.layoutRefreshController.workspaceSwipe.hasPresentation else { return }

        let manager = controller.workspaceManager
        let workspaces = manager.visibleWorkspaceIds().compactMap { id -> ([WindowState], [WindowState])? in
            let tiles = manager.tiledEntries(in: id).filter { controller.isManagedWindowDisplayable($0) }
            let floats = manager.floatingEntries(in: id).filter { manager.isFloatingWindowDisplayable($0) }
            return tiles.isEmpty || floats.isEmpty ? nil : (tiles, floats)
        }
        guard !workspaces.isEmpty else {
            persistentOverlap.removeAll()
            return
        }

        let sky = SkyLight.shared
        let ranks = sky.onScreenWindowRanksFrontToBack()
        guard let info = sky.queryWindowInfo(windowIds: Set(ranks.keys)) else { return }
        let ordered = ranks.keys.sorted { ranks[$0, default: 0] < ranks[$1, default: 0] }.compactMap { info[$0] }

        func matchingIDs(_ entries: [WindowState]) -> Set<UInt32> {
            Set(entries.compactMap { entry -> UInt32? in
                guard let id = UInt32(exactly: entry.windowId), info[id]?.pid == entry.pid else { return nil }
                return id
            })
        }

        let groups = workspaces.map { (matchingIDs($0.0), matchingIDs($0.1)) }
        let moves = groups.flatMap { tiles, floats -> [Move] in
            guard let tile = tiles.first, let entry = manager.entry(forWindowId: Int(tile)),
                  let monitor = manager.monitor(for: entry.workspaceId) else { return [] }
            let bounds = ScreenCoordinateSpace.toWindowServer(rect: monitor.visibleFrame)
            let obscured = Set(Self.covered(ordered: ordered, tiles: tiles, floats: floats, bounds: bounds))
            return Self.plan(ordered: ordered, tiles: tiles, floats: obscured)
        }
        // Order notifications from our transaction can arrive even when WindowServer
        // rejects a move. Retry it on a new focus, activation or pointer event.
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
        let outstanding = checking ? moves : moves.filter { !attempted.contains($0) }
        guard !outstanding.isEmpty else { return }
        if !checking { verify(controller) }
        // AXRaise can report success while leaving the background app behind
        // the clicked tile. Only escalate a freshly observed overlap.
        if checking, repairCoveredBatch(controller, moves: outstanding, groups: groups, ordered: ordered) {
            attempted.formUnion(outstanding)
            return
        }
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

    nonisolated static func repairOrder(
        ordered: [WindowServerInfo], floats: Set<UInt32>, covered: Set<UInt32>, owner: UInt32
    ) -> [UInt32] {
        guard let last = ordered.lastIndex(where: { covered.contains($0.id) }) else { return [] }
        let parents = Set(ordered.map(\.parentId))
        // Rebuild bottom-to-top, including floats that were already in front.
        // Otherwise lifting just the covered one reverses the user's float stack.
        return ordered[...last].reversed().compactMap {
            guard floats.contains($0.id), $0.id != owner, !$0.hasParentWindow,
                  !$0.hasModalTag, !parents.contains($0.id) else { return nil }
            return $0.id
        }
    }

    private func repairCoveredBatch(
        _ controller: WMController, moves: [Move], groups: [(Set<UInt32>, Set<UInt32>)],
        ordered: [WindowServerInfo]
    ) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        let manager = controller.workspaceManager
        handoffs.removeAll { now - $0 > 1 }
        guard handoffs.count < 3, now - (handoffs.last ?? -.infinity) > 0.24, NSEvent.pressedMouseButtons == 0,
              let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              let token = controller.axEventHandler.focusedWindowToken(for: pid)
                  ?? manager.nativeManagedFocusToken, token.pid == pid,
              let id = UInt32(exactly: token.windowId),
              let group = groups.first(where: { $0.0.contains(id) || $0.1.contains(id) }),
              let owner = ordered.first(where: { $0.id == id && $0.pid == pid }),
              !owner.hasParentWindow, !owner.hasModalTag, !ordered.contains(where: { $0.parentId == id }),
              let ref = manager.entry(for: token)?.axRef,
              controller.canFocusWindow(pid: pid, windowId: token.windowId) else { return false }
        let covered = Set(moves.map(\.window)).intersection(group.1)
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
        handoffs.append(now)
        HyprVVerifyOrder(nil)
        var changed = false
        for wid in batch {
            guard let entry = manager.entry(forWindowId: Int(wid)) else { continue }
            if controller.performWindowFronting(entry) { changed = true }
        }
        if changed {
            // Return key ownership without AXRaise on the tile.
            controller.windowFocusOperations.focusSpecificWindow(pid, id, ref.element)
            if group.1.contains(id) { controller.windowFocusOperations.raiseWindow(ref.element) }
        }
        return changed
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
