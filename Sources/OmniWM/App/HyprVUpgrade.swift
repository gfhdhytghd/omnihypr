// SPDX-License-Identifier: GPL-2.0-only
import AppKit

// Short-lived supplement to the normal restore catalog. Never replay a
// viewport against a different set of windows or a resized display.
struct HyprVUpgrade: Codable {
    struct Identity: Codable, Equatable {
        let pid: pid_t
        let windowId: Int
        init(_ token: WindowToken) { pid = token.pid; windowId = token.windowId }
        var token: WindowToken { WindowToken(pid: pid, windowId: windowId) }
    }
    struct View: Codable {
        let columns: [[Identity]]
        let selected: Identity?
        let index: Int
        let offset: CGFloat
        let frame: CGRect

        func matches(_ windows: [[Identity]], on bounds: CGRect) -> Bool {
            frame == bounds && columns == windows && columns.indices.contains(index) && offset.isFinite
        }
    }
    let created: TimeInterval
    let active: String
    let focus: Identity?
    var views: [String: View]

    // A reused process ID must not inherit a previous launch's keyboard focus.
    func predatesHandoff(_ launched: Date?) -> Bool {
        guard let launched else { return false }
        return launched.timeIntervalSince1970 <= created
    }

    static var url: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/hyprv/upgrade.json")
    }

    static func pending() -> Self? {
        guard let data = try? Data(contentsOf: url),
              let saved = try? JSONDecoder().decode(Self.self, from: data),
              (0...90).contains(Date().timeIntervalSince1970 - saved.created) else { return nil }
        return saved
    }

    @MainActor static func prepare(_ controller: WMController) {
        guard var saved = pending() else { return }
        let manager = controller.workspaceManager
        manager.flushPersistedWindowRestoreCatalogNow()
        guard let engine = controller.niriEngine else { return }
        for ws in manager.workspaces {
            let columns = engine.columns(in: ws.id)
            guard !columns.isEmpty, let monitor = manager.monitor(for: ws.id) else { continue }
            let state = manager.niriViewportState(for: ws.id)
            let selected = columns.lazy.flatMap(\.windowNodes).first { $0.id == state.selectedNodeId }
            saved.views[ws.name] = View(
                columns: columns.map { $0.windowNodes.map { Identity($0.token) } },
                selected: selected.map { Identity($0.token) }, index: state.activeColumnIndex,
                offset: state.viewOffset, frame: monitor.visibleFrame
            )
        }
        try? JSONEncoder().encode(saved).write(to: url, options: .atomic)
    }

    @MainActor static func resume(_ controller: WMController) {
        guard let saved = pending() else { return }
        let actions = controller.userActionCount
        Task { @MainActor [weak controller] in
            defer {
                if pending()?.created == saved.created { try? FileManager.default.removeItem(at: url) }
            }
            let focus = saved.focus.flatMap { identity in
                saved.predatesHandoff(NSRunningApplication(processIdentifier: identity.pid)?.launchDate)
                    ? identity.token : nil
            }
            // Wait for the initial AX scan. A user command always wins.
            for attempt in 0..<30 {
                try? await Task.sleep(for: .milliseconds(100))
                guard let controller, controller.userActionCount == actions else { return }
                let manager = controller.workspaceManager
                guard controller.hasStartedServices, let id = manager.workspaceId(named: saved.active) else { continue }
                if let focus, manager.workspace(for: focus) != id, attempt < 29 { continue }
                if attempt < 4 { continue }
                if controller.activeWorkspace()?.id != id {
                    _ = controller.workspaceNavigationHandler.switchWorkspace(
                        rawWorkspaceID: saved.active, affectedWorkspaces: [id]
                    )
                }
                if let token = focus, manager.workspace(for: token) == id,
                   manager.nativeManagedFocusToken != token {
                    controller.focusWindow(token)
                }
                break
            }
            var remaining = saved.views
            for _ in 0..<15 where !remaining.isEmpty {
                try? await Task.sleep(for: .milliseconds(100))
                guard let controller, controller.userActionCount == actions, let engine = controller.niriEngine else { return }
                let manager = controller.workspaceManager
                var changed = Set<WorkspaceDescriptor.ID>()
                for (name, view) in remaining {
                    guard let id = manager.workspaceId(named: name), let monitor = manager.monitor(for: id) else { continue }
                    let columns = engine.columns(in: id)
                    guard view.matches(columns.map { $0.windowNodes.map { Identity($0.token) } },
                                       on: monitor.visibleFrame) else { continue }
                    let pids = Set(view.columns.flatMap { $0 }.map(\.pid))
                    guard pids.allSatisfy({ saved.predatesHandoff(NSRunningApplication(processIdentifier: $0)?.launchDate) })
                    else { remaining.removeValue(forKey: name); continue }
                    let selected = view.selected.flatMap { engine.findNode(for: $0.token, in: id) }
                    manager.withNiriViewportState(for: id) { state in
                        state.activeColumnIndex = view.index
                        if let selected { state.selectedNodeId = selected.id }
                        state.jumpOffset(to: view.offset)
                        state.preservesGestureOffset = true
                    }
                    changed.insert(id)
                    remaining.removeValue(forKey: name)
                }
                if !changed.isEmpty {
                    controller.layoutRefreshController.requestLayoutCommandRelayout(affectedWorkspaceIds: changed)
                }
            }
        }
    }
}
