// SPDX-License-Identifier: GPL-2.0-only
import AppKit
import OmniWMAutomation
import QuartzCore

struct HyprVMenuTitle: Equatable, Sendable {
    let name: String
    let left: CGFloat
    let width: CGFloat

    func rect(in area: CGRect) -> CGRect {
        CGRect(x: left - area.minX + 54, y: 0, width: width, height: area.height)
    }
}

struct HyprVStripLayout {
    let area: CGRect
    let count: Int
    let expanded: Bool

    static func area(screen: CGRect, visible: CGRect, left: CGRect?) -> CGRect? {
        let height = screen.maxY - visible.maxY
        guard height >= 20, height <= 48 else { return nil }
        let start = screen.minX + 44
        let end = left?.maxX ?? screen.midX
        guard end - start >= 340 else { return nil }
        return CGRect(x: start, y: visible.maxY, width: floor(end - start), height: height)
    }

    var step: CGFloat { min(28, (area.width - 68) / CGFloat(max(1, count))) }
    func highlight(_ index: Int, digits: Int) -> CGRect {
        let slot = cell(index)
        let diameter = min(23, slot.height - 4, step - 2)
        let width = digits <= 2 ? diameter : step
        return CGRect(x: slot.midX - width / 2, y: slot.midY - diameter / 2, width: width, height: diameter)
    }
    // SF's narrow 1 carries less ink than its neighbor. Balance the
    // pair by one Retina pixel without moving the selection or hit area.
    static func opticalOffset(_ label: String) -> CGFloat {
        guard label.count == 2, label != "11" else { return 0 }
        if label.first == "1" { return -0.5 }
        if label.last == "1" { return 0.5 }
        return 0
    }
    static func visibleWorkspaceNames(
        workspaces: [(name: String, occupied: Bool, visible: Bool)],
        active: String
    ) -> [String] {
        var seen: Set<String> = []
        var names: [String] = []
        for workspace in workspaces {
            guard !workspace.name.hasPrefix("special:"),
                  !workspace.name.hasPrefix("viewflow-")
            else { continue }
            guard workspace.occupied || workspace.visible || workspace.name == active else { continue }
            if seen.insert(workspace.name).inserted {
                names.append(workspace.name)
            }
        }
        if !active.isEmpty,
           !active.hasPrefix("special:"),
           !active.hasPrefix("viewflow-"),
           seen.insert(active).inserted
        {
            names.append(active)
        }
        names.sort { WorkspaceIDPolicy.sortsBefore($0, $1) }
        return names.isEmpty ? [active] : names
    }
    var frame: CGRect { area }
    func fits(_ titles: [HyprVMenuTitle]) -> Bool {
        !titles.isEmpty && titles.allSatisfy {
            let box = $0.rect(in: area)
            return box.width > 0 && box.minX >= dots.maxX + 2 && box.maxX <= area.width
        }
    }
    var dots: CGRect {
        let height = min(21, area.height - 5)
        return CGRect(x: expanded ? 6 : 14 + CGFloat(count) * step, y: (area.height - height) / 2,
                      width: 42, height: height)
    }
    func cell(_ index: Int) -> CGRect {
        CGRect(x: 5 + CGFloat(index) * step, y: 0, width: step, height: area.height)
    }
}

private final class StripView: NSView {
    var layoutInfo: HyprVStripLayout?
    var items: [String] = []
    var titles: [HyprVMenuTitle] = []
    var highlightedTitle: Int? {
        didSet { if oldValue != highlightedTitle { needsDisplay = true } }
    }

    func transition(toMenu: Bool) {
        guard let layer, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let fade = CATransition()
        fade.type = .fade
        fade.duration = 0.16
        fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(fade, forKey: "content")
        let slide = CABasicAnimation(keyPath: "transform.translation.x")
        slide.fromValue = toMenu ? 26 : -26
        slide.toValue = 0
        slide.duration = 0.21
        slide.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.85, 0.25, 1)
        layer.add(slide, forKey: "slide")
    }
    var active = ""
    var onToggle: (() -> Void)?
    var onMenu: ((String, CGPoint) -> Void)?
    var onSelect: ((String) -> Void)?
    private var hover: Int? {
        didSet { if oldValue != hover { needsDisplay = true } }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for tracking in trackingAreas { removeTrackingArea(tracking) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect,
            .mouseEnteredAndExited, .mouseMoved], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
    override func mouseExited(with event: NSEvent) {
        hover = nil
        highlightedTitle = nil
    }
    override func mouseMoved(with event: NSEvent) {
        guard let info = layoutInfo else { return }
        let point = convert(event.locationInWindow, from: nil)
        if info.dots.insetBy(dx: -3, dy: -6).contains(point) {
            hover = nil
            onToggle?()
        } else {
            if info.expanded {
                highlightedTitle = titles.firstIndex { $0.rect(in: info.area).contains(point) }
            } else {
                hover = items.indices.first { info.cell($0).contains(point) }
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard let info = layoutInfo else { return }
        let point = convert(event.locationInWindow, from: nil)
        if info.dots.insetBy(dx: -3, dy: -6).contains(point) {
            onToggle?()
        } else if info.expanded {
            guard let title = titles.first(where: { $0.rect(in: info.area).contains(point) }) else { return }
            let x = info.area.minX + title.rect(in: info.area).minX
            onMenu?(title.name, CGPoint(x: x, y: info.area.minY))
        } else if let index = items.indices.first(where: { info.cell($0).contains(point) }) {
            onSelect?(items[index])
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let info = layoutInfo else { return }
        if info.expanded {
            for (index, title) in titles.enumerated() {
                let cell = title.rect(in: info.area)
                if highlightedTitle == index {
                    NSColor.white.withAlphaComponent(0.16).setFill()
                    NSBezierPath(roundedRect: cell.insetBy(dx: 1, dy: 3), xRadius: 9, yRadius: 9).fill()
                }
                let text = NSAttributedString(string: title.name, attributes: [
                    .font: NSFont.systemFont(ofSize: 13, weight: index == 0 ? .bold : .medium),
                    .foregroundColor: NSColor.white
                ])
                let size = text.size()
                NSGraphicsContext.saveGraphicsState()
                NSBezierPath(rect: cell).addClip()
                text.draw(at: CGPoint(x: cell.midX - size.width / 2, y: cell.midY - size.height / 2))
                NSGraphicsContext.restoreGraphicsState()
            }
        } else {
            for (i, label) in items.enumerated() {
                let cell = info.cell(i)
                let selected = label == active
                if selected || hover == i {
                    let box = info.highlight(i, digits: label.count)
                    NSColor.white.withAlphaComponent(selected ? 0.93 : 0.17).setFill()
                    NSBezierPath(roundedRect: box, xRadius: box.height / 2, yRadius: box.height / 2).fill()
                }
                let color = selected ? NSColor(calibratedWhite: 0.14, alpha: 1)
                    : NSColor.white.withAlphaComponent(hover == i ? 1 : 0.72)
                let text = NSAttributedString(string: label, attributes: [
                    .font: NSFont.systemFont(ofSize: label.count > 2 ? 11 : 13, weight: .semibold),
                    .foregroundColor: color
                ])
                let size = text.size()
                let x = cell.midX - size.width / 2 + HyprVStripLayout.opticalOffset(label)
                text.draw(at: CGPoint(x: x, y: cell.midY - size.height / 2))
            }
        }
        let box = info.dots
        let shape = NSBezierPath(roundedRect: box, xRadius: box.height / 2, yRadius: box.height / 2)
        NSColor.black.withAlphaComponent(info.expanded ? 0.46 : 0.12).setFill()
        shape.fill()
        NSColor.white.withAlphaComponent(0.65).setStroke()
        shape.lineWidth = 1
        shape.stroke()
        NSColor.white.setFill()
        for dx in [-9.0, 0, 9.0] {
            NSBezierPath(ovalIn: CGRect(x: box.midX + dx - 1.7, y: box.midY - 1.7, width: 3.4, height: 3.4)).fill()
        }
    }
}

@MainActor
final class HyprVMenuStrip {
    private weak var controller: WMController?
    private let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false)
    private let corners = HyprVWorkspaceCorners()
    private let rail = HyprVStatusRail()
    private let strip = StripView()
    private var timer: Timer?
    private var presentingMenu = false
    private var expanded = false
    private var lastInside: TimeInterval = 0
    private var menuPID: pid_t?
    private var titles: [HyprVMenuTitle]?
    private var measurement: Task<Void, Never>?

    init(controller: WMController) {
        self.controller = controller
        panel.level = .statusBar
        panel.isOpaque = true
        panel.backgroundColor = .black
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isMovable = false
        panel.acceptsMouseMovedEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        let root = NSView()
        panel.contentView = root
        strip.wantsLayer = true
        root.addSubview(strip)
        strip.onToggle = { [weak self] in
            guard let self else { return }
            expanded.toggle()
            lastInside = ProcessInfo.processInfo.systemUptime
            refresh()
        }
        strip.onMenu = { [weak self] name, anchor in
            guard let self, !presentingMenu, let app = NSWorkspace.shared.frontmostApplication,
                  app.processIdentifier == menuPID else { return }
            presentingMenu = true
            let shown = MenuAnywhereController.shared.showStripMenu(for: app, title: name, at: anchor)
            presentingMenu = false
            lastInside = ProcessInfo.processInfo.systemUptime
            if !shown {
                titles = nil
                panel.orderOut(nil)
            }
        }
        strip.onSelect = { [weak self, weak controller] name in
            guard let controller, let id = controller.workspaceManager.workspaceId(named: name) else { return }
            controller.noteUserAction()
            controller.focusWorkspaceFromBar(id: id)
            self?.refresh()
        }
        let tick = Timer(timeInterval: 0.15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        tick.tolerance = 0.025
        timer = tick
        RunLoop.main.add(tick, forMode: .common)
        refresh()
    }

    func stop() {
        corners.hide()
        rail.hide()
        timer?.invalidate()
        timer = nil
        measurement?.cancel()
        panel.orderOut(nil)
    }

    private func refresh() {
        guard !presentingMenu else { return }
        guard let controller, controller.isEnabled, !controller.isLockScreenActive, !controller.isOverviewOpen(),
              let screen = NSScreen.screens.first, let display = screen.displayId,
              let area = HyprVStripLayout.area(screen: screen.frame, visible: screen.visibleFrame,
                                              left: screen.auxiliaryTopLeftArea)
        else {
            expanded = false
            corners.hide()
            rail.hide()
            if panel.isVisible { panel.orderOut(nil) }
            return
        }
        corners.refresh(controller: controller, display: display, bounds: screen.visibleFrame)
        rail.refresh(area: area, screen: screen.frame, rightArea: screen.auxiliaryTopRightArea)
        let manager = controller.workspaceManager
        let monitor = Monitor.ID(displayId: display)
        guard let active = controller.activeWorkspace() ?? manager.activeWorkspace(on: monitor) else {
            panel.orderOut(nil)
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        if expanded {
            let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier
            if area.insetBy(dx: -3, dy: -2).contains(NSEvent.mouseLocation) || NSEvent.pressedMouseButtons != 0 {
                lastInside = now
            } else if now - lastInside > 0.28 {
                let bar = CGRect(x: screen.frame.minX, y: area.minY, width: screen.frame.width, height: area.height)
                if let pid, HiddenBarMenuGuard.isAnyMenuOpen(
                    menuOwnerPIDs: [pid], menuBarFrames: [ScreenCoordinateSpace.toWindowServer(rect: bar)]
                ) == true {
                    lastInside = now
                } else {
                    expanded = false
                }
            }
            if panel.isVisible, let layout = strip.layoutInfo, layout.expanded {
                let point = self.panel.convertPoint(fromScreen: NSEvent.mouseLocation)
                self.strip.highlightedTitle = self.strip.titles.firstIndex { $0.rect(in: area).contains(point) }
                if layout.dots.insetBy(dx: -3, dy: -5).contains(point), NSEvent.pressedMouseButtons == 0 {
                    expanded = false
                }
            }
            if expanded, let pid, pid != menuPID {
                measureMenu(pid)
            }
        }
        if !expanded {
            menuPID = nil
            titles = nil
            measurement?.cancel()
            measurement = nil
        }
        // Hold the previous frame until the AX read finishes, avoiding a flash
        // of the unstyled menu between the two presentations.
        if expanded, measurement != nil { return }
        let visibleIds = manager.visibleWorkspaceIds()
        let labels = HyprVStripLayout.visibleWorkspaceNames(
            workspaces: manager.workspaces.map {
                (name: $0.name, occupied: manager.isOccupied($0.id), visible: visibleIds.contains($0.id))
            },
            active: active.name
        )
        let info = HyprVStripLayout(area: area, count: labels.count, expanded: expanded)
        // When an app fills the notch shoulder, leave every native menu clickable.
        guard info.step >= 22,
              !expanded || info.fits(titles ?? [])
        else {
            if panel.isVisible { panel.orderOut(nil) }
            return
        }
        if panel.frame != info.frame || strip.titles != (titles ?? []) || strip.layoutInfo?.expanded != expanded ||
            strip.items != labels || strip.active != active.name {
            if panel.isVisible, strip.layoutInfo?.expanded != expanded {
                strip.transition(toMenu: expanded)
            }
            strip.titles = titles ?? []
            strip.layoutInfo = info
            strip.items = labels
            strip.active = active.name
            panel.setFrame(info.frame, display: false)
            strip.frame = CGRect(origin: .zero, size: info.frame.size)
            strip.needsDisplay = true
        }
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    private func measureMenu(_ pid: pid_t) {
        menuPID = pid
        titles = nil
        measurement?.cancel()
        measurement = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { Self.readTitles(pid) }.value
            guard !Task.isCancelled, let self, self.menuPID == pid else { return }
            self.titles = result
            self.measurement = nil
            self.refresh()
        }
    }

    nonisolated private static func readTitles(_ pid: pid_t) -> [HyprVMenuTitle]? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.10)
        func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
            var result: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success else { return nil }
            return result
        }
        guard let bar = attribute(app, kAXMenuBarAttribute), CFGetTypeID(bar) == AXUIElementGetTypeID(),
              let items = attribute(bar as! AXUIElement, kAXChildrenAttribute) as? [AXUIElement],
              items.count > 1 else { return nil }
        var result: [HyprVMenuTitle] = []
        let deadline = ProcessInfo.processInfo.systemUptime + 0.15
        for item in items.dropFirst() {
            guard ProcessInfo.processInfo.systemUptime < deadline else { return nil }
            AXUIElementSetMessagingTimeout(item, 0.08)
            var values: CFArray?
            let keys = [kAXTitleAttribute, kAXPositionAttribute, kAXSizeAttribute] as CFArray
            guard AXUIElementCopyMultipleAttributeValues(item, keys, [], &values) == .success,
                  let fields = values as? [AnyObject], fields.count == 3,
                  let name = fields[0] as? String, !name.isEmpty,
                  CFGetTypeID(fields[1]) == AXValueGetTypeID(),
                  CFGetTypeID(fields[2]) == AXValueGetTypeID() else { return nil }
            var point = CGPoint.zero
            var size = CGSize.zero
            guard AXValueGetValue(fields[1] as! AXValue, .cgPoint, &point),
                  AXValueGetValue(fields[2] as! AXValue, .cgSize, &size) else { return nil }
            result.append(HyprVMenuTitle(name: name, left: point.x, width: size.width))
        }
        return result
    }
}
