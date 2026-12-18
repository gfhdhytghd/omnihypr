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
    private var pending: Task<Void, Never>?
    private var verifyTask: Task<Void, Never>?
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

    private func update(_ controller: WMController, checking: Bool = false) {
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
        guard !workspaces.isEmpty else { return }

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
        attempted.formIntersection(moves)
        let outstanding = checking ? moves : moves.filter { !attempted.contains($0) }
        guard !outstanding.isEmpty else { return }
        if !checking { verify(controller) }
        let tiles = Set(outstanding.map(\.tile)).map { String($0) }.joined(separator: ",")
        // Spaceman separates raise_window from focus_window. Do not activate a
        // background app or synthesize a key-window handoff for stacking.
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
