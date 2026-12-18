// SPDX-License-Identifier: GPL-2.0-only
import AppKit

enum HyprVWorkspaceCorner: CaseIterable {
    case topLeft, topRight, bottomLeft, bottomRight

    var left: Bool { self == .topLeft || self == .bottomLeft }
    var top: Bool { self == .topLeft || self == .topRight }

    func point(_ rect: CGRect) -> CGPoint {
        CGPoint(x: left ? rect.minX : rect.maxX, y: top ? rect.maxY : rect.minY)
    }

    func radius(_ radii: WindowCornerRadii) -> CGFloat {
        switch self {
        case .topLeft: radii.topLeft
        case .topRight: radii.topRight
        case .bottomLeft: radii.bottomLeft
        case .bottomRight: radii.bottomRight
        }
    }

    func frame(in bounds: CGRect, radius: CGFloat, spacing: CGFloat) -> CGRect {
        let side = min(max(0, radius + spacing), min(bounds.width, bounds.height) / 2)
        return CGRect(x: left ? bounds.minX : bounds.maxX - side,
                      y: top ? bounds.maxY - side : bounds.minY, width: side, height: side)
    }
}

@MainActor
private final class HyprVCornerView: NSView {
    var corner = HyprVWorkspaceCorner.topLeft

    override func draw(_ dirtyRect: NSRect) {
        let r = bounds.width
        let center = CGPoint(x: corner.left ? r : 0, y: corner.top ? 0 : r)
        let shape = NSBezierPath(rect: bounds)
        shape.appendOval(in: CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2))
        shape.windingRule = .evenOdd
        NSColor.black.setFill()
        shape.fill()
    }
}

@MainActor
final class HyprVWorkspaceCorners {
    private var panels: [HyprVWorkspaceCorner: NSPanel] = [:]
    private var samples: [WindowToken: WindowCornerRadii] = [:]

    func hide() {
        for panel in panels.values where panel.isVisible { panel.orderOut(nil) }
        samples.removeAll()
    }

    func refresh(controller: WMController, display: CGDirectDisplayID, bounds: CGRect) {
        let manager = controller.workspaceManager
        let id = Monitor.ID(displayId: display)
        guard let monitor = manager.monitor(byId: id), let ws = manager.activeWorkspace(on: id),
              !controller.mouseEventHandler.isPointerDisplayShowingFullscreenSpace(at: bounds.center)
        else { hide(); return }
        // Keep the source radii fixed through the preview and handoff.
        if controller.layoutRefreshController.workspaceSwipe.flights[id] != nil,
           panels.count == HyprVWorkspaceCorner.allCases.count,
           panels.values.allSatisfy({ $0.isVisible }) { return }
        let gap = controller.innerGap(for: ws.id)
        let tile = controller.niriWorkingFrame(for: monitor).insetBy(dx: gap, dy: gap)
        let spacing = max(0, tile.minX - bounds.minX)
        let entries = manager.tiledEntries(in: ws.id)
        var visible: [WindowToken: CGRect] = [:]
        for entry in entries {
            if let rect = controller.niriEngine?.findNode(for: entry.token, in: ws.id)?.renderedFrame,
               rect.intersects(bounds) { visible[entry.token] = rect }
        }
        samples = samples.filter { visible[$0.key] != nil }
        for corner in HyprVWorkspaceCorner.allCases {
            let anchor = corner.point(tile)
            let token = visible.first { _, frame in
                let p = corner.point(frame)
                return abs(p.x - anchor.x) <= 1 && abs(p.y - anchor.y) <= 1
            }?.key
            var radius = corner.radius(.systemDefault)
            if let token {
                if samples[token] == nil {
                    samples[token] = SkyLight.shared.cornerSample(forWindowId: token.windowId)?.radii ?? .systemDefault
                }
                if let radii = samples[token], corner.radius(radii) > 0 { radius = corner.radius(radii) }
            }
            let rect = corner.frame(in: bounds, radius: radius, spacing: spacing)
            let panel = panels[corner] ?? makePanel(corner)
            if panel.frame != rect {
                panel.setFrame(rect, display: false)
                panel.contentView?.needsDisplay = true
            }
            if !panel.isVisible { panel.orderFrontRegardless() }
        }
    }

    private func makePanel(_ corner: HyprVWorkspaceCorner) -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        // Swipe previews use screenSaver level and can reorder on every reveal.
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        panel.animationBehavior = .none
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        let view = HyprVCornerView()
        view.corner = corner
        panel.contentView = view
        panels[corner] = panel
        return panel
    }
}
