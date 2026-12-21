// SPDX-License-Identifier: GPL-2.0-only
import AppKit

// Keep the system hit regions. Even a third-party status item with custom
// modifier-click or drag behavior continues receiving its original events.
struct HyprVStatusSlot: Equatable, Sendable {
    let frame: CGRect
    let pid: pid_t
    let identifier: String
    let label: String
    let value: String
    let title: String
    let ordinal: Int
    let isInputSource: Bool

    init(
        frame: CGRect,
        pid: pid_t,
        identifier: String,
        label: String,
        value: String,
        title: String = "",
        ordinal: Int = 0,
        isInputSource: Bool = false
    ) {
        self.frame = frame
        self.pid = pid
        self.identifier = identifier
        self.label = label
        self.value = value
        self.title = title
        self.ordinal = ordinal
        self.isInputSource = isInputSource
    }

    var isActivity: Bool { identifier.hasPrefix("live-activity-pill-") }
    var isClock: Bool { identifier.hasSuffix(".clock") }
    var isBattery: Bool { identifier.lowercased().split(separator: ".").last == "battery" }
    var isOverflowIndicator: Bool {
        identifier == "menu-bar-overflow-indicator" || identifier == "menu-bar-overflow-indicator-expanded"
    }

    static func formattedTitle(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { line in
                line.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    func displayText(forWidth width: CGFloat) -> String? {
        guard !title.isEmpty else { return nil }
        return width >= 38 || title.count <= 4 ? title : nil
    }

    var batteryPercentageText: String? {
        guard isBattery else { return nil }
        let digits = value.drop(while: { !$0.isNumber }).prefix(while: { $0.isNumber })
        guard !digits.isEmpty, let percent = Int(digits), (0 ... 100).contains(percent) else { return nil }
        return "\(percent)%"
    }

    static func inputSourceBadge(for raw: String) -> String? {
        let text = formattedTitle(raw)
        guard !text.isEmpty else { return nil }
        let lower = text.lowercased()
        if text.contains("双拼") { return "双" }
        if text.contains("五笔") { return "五" }
        if text.contains("仓颉") { return "仓" }
        if text.contains("注音") { return "注" }
        if text.contains("拼音") || text.contains("简体") || text.contains("中文") { return "拼" }
        if text.contains("搜狗") { return "搜" }
        if text.contains("微信") { return "微" }
        if text.contains("鼠须管") || lower.contains("squirrel") || lower.contains("rime") { return "鼠" }
        if text.contains("日") || lower.contains("hiragana") || lower.contains("japanese") || lower.contains("kana") {
            return "あ"
        }
        if text.contains("韩") || lower.contains("korean") || lower.contains("hangul") { return "한" }
        if text == "ABC" || lower.contains("u.s.") || lower.contains("english") || lower.contains("british")
            || lower.contains("australian") || lower.contains("canadian") || lower.contains("romaji")
        {
            return "ABC"
        }
        if text.contains("输入法") { return "拼" }
        return String(text.prefix(3))
    }

    var inputBadge: String? {
        if isInputSource {
            return Self.inputSourceBadge(for: label.isEmpty ? title : label)
        }
        if label.contains("拼音") || label.contains("输入法") || label == "ABC" || label.contains("U.S.") {
            return Self.inputSourceBadge(for: label)
        }
        return nil
    }

    static func enclosingAppURL(for bundleURL: URL) -> URL? {
        var candidate = bundleURL
        var outermost: URL?
        while candidate.path != "/" {
            if candidate.pathExtension == "app" {
                outermost = candidate
            }
            candidate.deleteLastPathComponent()
        }
        return outermost
    }

    static func bundleHasExplicitIcon(_ bundleURL: URL) -> Bool {
        guard let info = Bundle(url: bundleURL)?.infoDictionary else { return false }
        if let file = info["CFBundleIconFile"] as? String, !file.isEmpty { return true }
        if let name = info["CFBundleIconName"] as? String, !name.isEmpty { return true }
        return false
    }

    @MainActor
    static func resolvedAppPresentation(for pid: pid_t) -> (name: String, icon: NSImage?)? {
        guard let app = NSRunningApplication(processIdentifier: pid),
              !app.isTerminated,
              app.bundleIdentifier != "com.apple.MenuBarAgent"
        else { return nil }
        if let url = app.bundleURL, !bundleHasExplicitIcon(url),
           let parent = enclosingAppURL(for: url), parent != url
        {
            let parentName = FileManager.default.displayName(atPath: parent.path)
                .replacingOccurrences(of: ".app", with: "", options: [.anchored, .backwards])
            let name = parentName.isEmpty ? (app.localizedName ?? app.bundleIdentifier ?? "Application") : parentName
            return (name: name, icon: NSWorkspace.shared.icon(forFile: parent.path))
        }
        let name = app.localizedName ?? app.bundleIdentifier ?? "Application"
        return (name: name, icon: app.icon)
    }

    var symbol: String? {
        let lowerId = identifier.lowercased()
        let lowerLabel = label.lowercased()
        let lowerValue = value.lowercased()
        if lowerId.hasPrefix("av-module-pill-") {
            if lowerId.contains("mic") || lowerLabel.contains("麦克风") || lowerLabel.contains("microphone") {
                return "mic.fill"
            }
            return "video.fill"
        }
        switch lowerId.split(separator: ".").last {
        case "wifi":
            if label.contains("未接入") || label.contains("关闭")
                || lowerLabel.contains("off") || lowerLabel.contains("not connected")
                || lowerLabel.contains("disconnected")
            {
                return "wifi.slash"
            }
            return "wifi"
        case "battery":
            if value.contains("正在充电") || lowerValue.contains("charging") { return "battery.100.bolt" }
            let digits = value.drop(while: { !$0.isNumber }).prefix(while: { $0.isNumber })
            let percent = Int(digits) ?? 100
            return "battery.\(min(4, max(0, (percent + 12) / 25)) * 25)"
        case "controlcenter": return "switch.2"
        case "focusmode": return "moon.fill"
        case "volume", "sound":
            if label.contains("静音") || value.contains("静音")
                || lowerLabel.contains("muted") || lowerValue.contains("muted")
                || lowerValue == "0%" || lowerValue == "0"
            {
                return "speaker.slash.fill"
            }
            return "speaker.wave.2.fill"
        case "display": return "display"
        case "bluetooth": return "wave.3.right"
        case "spotlight": return "magnifyingglass"
        case "siri": return "sparkles"
        case "airdrop": return "dot.radiowaves.left.and.right"
        case "nowplaying": return "music.note"
        case "screenmirroring", "airplay": return "rectangle.on.rectangle"
        case "timemachine": return "clock.arrow.circlepath"
        case "vpn": return "lock.shield"
        case "keyboardbrightness": return "light.max"
        case "accessibility", "hearing": return "accessibility"
        case "userswitcher", "fastuserswitching": return "person.crop.circle"
        case "weather": return "cloud.sun.fill"
        case "stagemanager": return "squares.leading.rectangle"
        case "menu-bar-overflow-indicator": return "chevron.left.2"
        case "menu-bar-overflow-indicator-expanded": return "chevron.right.2"
        default: return nil
        }
    }

    var avIndicatorColor: NSColor? {
        let lowerId = identifier.lowercased()
        guard lowerId.hasPrefix("av-module-pill-") else { return nil }
        let lowerLabel = label.lowercased()
        if lowerId.contains("mic") || lowerLabel.contains("麦克风") || lowerLabel.contains("microphone") {
            return .systemOrange
        }
        return .systemBlue
    }

    nonisolated private static func fallbackExtrasTitle(pid: pid_t, frame: CGRect) -> String {
        let app = MenuBarItemLocator.bounded(AXUIElementCreateApplication(pid))
        var extrasRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, "AXExtrasMenuBar" as CFString, &extrasRef) == .success,
              let extras = extrasRef, CFGetTypeID(extras) == AXUIElementGetTypeID()
        else { return "" }
        var childrenRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            MenuBarItemLocator.bounded(extras as! AXUIElement),
            kAXChildrenAttribute as CFString,
            &childrenRef
        ) == .success, let children = childrenRef as? [AXUIElement], !children.isEmpty
        else { return "" }
        let target: AXUIElement?
        if children.count == 1 {
            target = children[0]
        } else {
            target = children.first { child in
                guard let childFrame = MenuBarItemLocator.frame(of: MenuBarItemLocator.bounded(child)) else {
                    return false
                }
                return abs(childFrame.minX - frame.minX) <= 2 && abs(childFrame.width - frame.width) <= 2
            }
        }
        guard let target else { return "" }
        let keys = [kAXTitleAttribute, kAXValueAttribute, kAXChildrenAttribute] as CFArray
        var valuesRef: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(
            MenuBarItemLocator.bounded(target), keys, [], &valuesRef
        ) == .success, let fields = valuesRef as? [Any], fields.count == 3 else { return "" }
        let direct = formattedTitle((fields[0] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (fields[1] as? String ?? ""))
        if !direct.isEmpty { return direct }
        var texts: [String] = []
        for child in (fields[2] as? [AXUIElement] ?? []).prefix(4) {
            let subKeys = [kAXRoleAttribute, kAXTitleAttribute, kAXValueAttribute] as CFArray
            var subRef: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(
                MenuBarItemLocator.bounded(child), subKeys, [], &subRef
            ) == .success, let sub = subRef as? [Any], sub.count == 3,
                  (sub[0] as? String) == kAXStaticTextRole
            else { continue }
            let piece = formattedTitle((sub[2] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (sub[1] as? String ?? ""))
            if !piece.isEmpty { texts.append(piece) }
        }
        return texts.joined(separator: "\n")
    }

    nonisolated static func snapshot() -> [Self] {
        guard let agent = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.MenuBarAgent")
            .first?.processIdentifier else { return [] }
        let inputAgent = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.TextInputMenuAgent")
            .first?.processIdentifier
        let tree = NativeMenuBarOverflow.Tree<AXUIElement>.live(pid: agent)
        let keys = [kAXRoleAttribute, kAXIdentifierAttribute, kAXDescriptionAttribute,
                    kAXValueAttribute, kAXTitleAttribute, kAXChildrenAttribute] as CFArray
        var slots: [Self] = []
        var ordinalByPID: [pid_t: Int] = [:]
        func visit(_ element: AXUIElement, depth: Int) {
            guard depth <= 3 else { return }
            var owner: pid_t = 0
            var values: CFArray?
            guard AXUIElementGetPid(element, &owner) == .success,
                  AXUIElementCopyMultipleAttributeValues(MenuBarItemLocator.bounded(element), keys, [], &values) == .success,
                  let fields = values as? [Any], fields.count == 6 else { return }
            let role = fields[0] as? String ?? ""
            let id = fields[1] as? String ?? ""
            if owner == agent && role == kAXGroupRole && id.isEmpty {
                for child in fields[5] as? [AXUIElement] ?? [] { visit(child, depth: depth + 1) }
                return
            }
            guard let frame = tree.frame(element), frame.width >= 8, frame.height > 0, frame.height <= 48 else { return }
            let ordinal = ordinalByPID[owner, default: 0]
            ordinalByPID[owner] = ordinal + 1
            let isInput = owner == inputAgent || id.lowercased().contains("textinput")
            let label = fields[2] as? String ?? ""
            let rawValue = fields[3] as? String ?? ""
            let rawTitle = fields[4] as? String ?? ""
            let lowerId = id.lowercased()
            let value: String
            if lowerId.hasSuffix(".clock") {
                value = rawValue.isEmpty ? rawTitle : rawValue
            } else if lowerId.hasSuffix(".battery") || lowerId.hasSuffix(".sound") || lowerId.hasSuffix(".volume") {
                value = rawValue
            } else {
                value = ""
            }
            var title = ""
            if owner != agent && !isInput {
                title = Self.formattedTitle(rawTitle.isEmpty ? rawValue : rawTitle)
                if title.isEmpty && frame.width >= 38 {
                    title = Self.fallbackExtrasTitle(pid: owner, frame: frame)
                }
            } else if isInput {
                title = Self.formattedTitle(rawTitle)
            }
            // Retain only the fields needed for rendering, never app tooltip contents.
            let description = owner == agent || isInput || label.contains("拼音") || label == "ABC" ? label : ""
            slots.append(Self(
                frame: frame,
                pid: owner,
                identifier: id,
                label: description,
                value: value,
                title: title,
                ordinal: ordinal,
                isInputSource: isInput
            ))
        }
        for window in tree.menuBars() {
            for item in tree.children(window) { visit(item, depth: 1) }
        }
        return slots.sorted { $0.frame.minX < $1.frame.minX }
    }

    static func extras(_ slots: [Self], in region: CGRect) -> [Self] {
        guard let arrow = slots.first(where: {
            $0.identifier == "menu-bar-overflow-indicator" && region.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY))
        }) else { return [] }
        return slots.filter {
            !$0.isActivity && !$0.isOverflowIndicator
                && region.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY))
                && $0.frame.midX < arrow.frame.maxX
        }
    }

    static func visible(_ slots: [Self], in region: CGRect) -> [Self] {
        let bar = slots.filter { region.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) }
        // macOS stacks collapsed extras underneath the overflow chevron.
        let edge = bar.first { $0.identifier == "menu-bar-overflow-indicator" }?.frame.maxX
        return bar.filter { slot in
            if slot.isActivity { return false }
            guard let edge, !slot.isOverflowIndicator else { return true }
            return slot.frame.midX >= edge
        }
    }

    struct LaidOutEntry: Equatable, Sendable {
        let slot: HyprVStatusSlot
        let frame: CGRect
        let interactive: Bool
    }

    struct RailLayout: Equatable, Sendable {
        let entries: [LaidOutEntry]
        let overflowButtonFrame: CGRect?
        let overflowSlots: [HyprVStatusSlot]
    }

    static func unpackedWidth(for slot: Self) -> CGFloat {
        if slot.isClock { return max(28, ceil(slot.frame.width)) }
        if slot.batteryPercentageText != nil, slot.frame.width >= 48 { return ceil(slot.frame.width) }
        if slot.displayText(forWidth: slot.frame.width) != nil {
            return max(30, min(110, ceil(slot.frame.width)))
        }
        return 28
    }

    // Reclaim the bar space macOS reserves beside the notch for Live Activities
    // (which HyprV hides) by unpacking collapsed extras right-to-left until the
    // notch shoulder, keeping only truly overflowing items inside the chevron.
    static func layout(_ slots: [Self], in region: CGRect, minX: CGFloat) -> RailLayout {
        let bar = slots.filter { region.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) }
        guard let arrow = bar.first(where: { $0.identifier == "menu-bar-overflow-indicator" }) else {
            let entries = bar.filter { !$0.isActivity }.map {
                LaidOutEntry(slot: $0, frame: $0.frame, interactive: false)
            }
            return RailLayout(entries: entries, overflowButtonFrame: nil, overflowSlots: [])
        }
        let nativeVisible = bar.filter {
            !$0.isActivity && !$0.isOverflowIndicator && $0.frame.midX >= arrow.frame.maxX
        }
        let collapsed = bar.filter {
            !$0.isActivity && !$0.isOverflowIndicator && $0.frame.midX < arrow.frame.maxX
        }
        guard !collapsed.isEmpty else {
            let entries = nativeVisible.map { LaidOutEntry(slot: $0, frame: $0.frame, interactive: false) }
            return RailLayout(entries: entries, overflowButtonFrame: nil, overflowSlots: [])
        }

        let itemGap: CGFloat = 2
        let buttonWidth: CGFloat = max(20, ceil(arrow.frame.width))
        let buttonGap: CGFloat = 4
        let leftBound = max(region.minX, ceil(minX))
        let rightBound = floor((nativeVisible.first?.frame.minX ?? (arrow.frame.maxX + 4)) - 4)

        let widths = collapsed.map(unpackedWidth(for:))
        let totalWidth = widths.reduce(0, +) + itemGap * CGFloat(max(0, collapsed.count - 1))

        var unpackedReversed: [LaidOutEntry] = []
        var remainingReversed: [HyprVStatusSlot] = []
        var cursor = rightBound

        if rightBound - totalWidth >= leftBound {
            for (slot, width) in zip(collapsed, widths).reversed() {
                let x = cursor - width
                let frame = CGRect(x: x, y: arrow.frame.minY, width: width, height: arrow.frame.height)
                unpackedReversed.append(LaidOutEntry(slot: slot, frame: frame, interactive: true))
                cursor = x - itemGap
            }
            let entries = unpackedReversed.reversed() + nativeVisible.map {
                LaidOutEntry(slot: $0, frame: $0.frame, interactive: false)
            }
            return RailLayout(entries: entries, overflowButtonFrame: nil, overflowSlots: [])
        }

        let itemsLeftBound = leftBound + buttonWidth + buttonGap
        for (slot, width) in zip(collapsed, widths).reversed() {
            if remainingReversed.isEmpty, cursor - width >= itemsLeftBound {
                let x = cursor - width
                let frame = CGRect(x: x, y: arrow.frame.minY, width: width, height: arrow.frame.height)
                unpackedReversed.append(LaidOutEntry(slot: slot, frame: frame, interactive: true))
                cursor = x - itemGap
            } else {
                remainingReversed.append(slot)
            }
        }

        let overflowFrame: CGRect
        if let leftmost = unpackedReversed.last {
            overflowFrame = CGRect(
                x: leftmost.frame.minX - buttonGap - buttonWidth,
                y: arrow.frame.minY,
                width: buttonWidth,
                height: arrow.frame.height
            )
        } else {
            overflowFrame = arrow.frame
        }
        let indicatorSlot = HyprVStatusSlot(
            frame: overflowFrame,
            pid: arrow.pid,
            identifier: arrow.identifier,
            label: arrow.label,
            value: arrow.value
        )
        var entries: [LaidOutEntry] = [LaidOutEntry(slot: indicatorSlot, frame: overflowFrame, interactive: false)]
        entries.append(contentsOf: unpackedReversed.reversed())
        entries.append(contentsOf: nativeVisible.map {
            LaidOutEntry(slot: $0, frame: $0.frame, interactive: false)
        })
        return RailLayout(
            entries: entries,
            overflowButtonFrame: overflowFrame,
            overflowSlots: Array(remainingReversed.reversed())
        )
    }
}

@MainActor
private final class HyprVStatusView: NSView {
    var entries: [HyprVStatusSlot.LaidOutEntry] = []
    var apple = false
    private let clock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "M月d日 EEE  HH:mm"
        return formatter
    }()

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.setFill()
        bounds.fill()
        if apple {
            drawSymbol("apple.logo", in: bounds.offsetBy(dx: 5, dy: 0), size: 16)
            return
        }
        guard let window else { return }
        for entry in entries where !entry.slot.isActivity {
            let slot = entry.slot
            let cell = CGRect(x: entry.frame.minX - window.frame.minX, y: 0,
                              width: entry.frame.width, height: bounds.height)
            guard cell.intersects(bounds) else { continue }
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(rect: cell).addClip()
            defer { NSGraphicsContext.restoreGraphicsState() }
            if slot.isClock {
                drawText(slot.value.isEmpty ? clock.string(from: Date()) : slot.value, in: cell, size: 13)
            } else if let icon = slot.symbol {
                if let percent = slot.batteryPercentageText, cell.width >= 48 {
                    let symbolRect = CGRect(x: cell.maxX - 24, y: cell.minY, width: 22, height: cell.height)
                    let textRect = CGRect(x: cell.minX + 2, y: cell.minY, width: cell.width - 27, height: cell.height)
                    drawSymbol(icon, in: symbolRect, size: 16)
                    if let fitted = fittedLine(percent, maxWidth: textRect.width, maxSize: 11.5, minSize: 9) {
                        let size = fitted.size()
                        fitted.draw(at: CGPoint(x: textRect.maxX - size.width, y: textRect.midY - size.height / 2))
                    }
                } else {
                    drawSymbol(icon, in: cell, size: icon.hasPrefix("battery") ? 17 : 14)
                }
                if let dotColor = slot.avIndicatorColor {
                    dotColor.setFill()
                    NSBezierPath(ovalIn: CGRect(x: cell.midX + 10, y: cell.midY + 5, width: 5, height: 5)).fill()
                }
            } else if let badge = slot.inputBadge {
                drawText(badge, in: cell, size: badge.count == 1 ? 13 : 10)
            } else if let app = HyprVStatusSlot.resolvedAppPresentation(for: slot.pid) {
                if let text = slot.displayText(forWidth: cell.width) {
                    drawStatusItem(text: text, icon: app.icon, in: cell)
                } else if let icon = app.icon {
                    let side = min(18, cell.width - 2)
                    icon.draw(in: CGRect(x: cell.midX - side / 2, y: cell.midY - side / 2, width: side, height: side))
                } else {
                    drawSymbol("circle.grid.2x2.fill", in: cell, size: 13)
                }
            } else if let text = slot.displayText(forWidth: cell.width) {
                drawStatusItem(text: text, icon: nil, in: cell)
            } else {
                drawSymbol("circle.grid.2x2.fill", in: cell, size: 13)
            }
        }
    }

    private func drawStatusItem(text: String, icon: NSImage?, in cell: CGRect) {
        let lines = text.split(separator: "\n", maxSplits: 1).map(String.init)
        if lines.count > 1 {
            if let icon, cell.width >= 66 {
                let side: CGFloat = 15
                let textRect = CGRect(x: cell.minX + side + 6, y: cell.minY,
                                      width: cell.width - side - 9, height: cell.height)
                if let fitted = fittedStack(lines, maxWidth: textRect.width, maxSize: 9.5, minSize: 8) {
                    icon.draw(in: CGRect(x: cell.minX + 3, y: cell.midY - side / 2, width: side, height: side))
                    drawStack(fitted, in: textRect, rightAligned: true)
                    return
                }
            }
            if let fitted = fittedStack(lines, maxWidth: max(1, cell.width - 4), maxSize: 9.5, minSize: 7.5) {
                drawStack(fitted, in: cell, rightAligned: false)
                return
            }
        }
        let single = lines.joined(separator: " ")
        if let icon, cell.width >= 54 {
            let side: CGFloat = 15
            let textRect = CGRect(x: cell.minX + side + 6, y: cell.minY,
                                  width: cell.width - side - 9, height: cell.height)
            if let fitted = fittedLine(single, maxWidth: textRect.width, maxSize: 11.5, minSize: 9) {
                icon.draw(in: CGRect(x: cell.minX + 3, y: cell.midY - side / 2, width: side, height: side))
                let size = fitted.size()
                fitted.draw(at: CGPoint(x: textRect.maxX - size.width, y: textRect.midY - size.height / 2))
                return
            }
        }
        let fitted = fittedLine(single, maxWidth: max(1, cell.width - 4), maxSize: 12, minSize: 8.5)
            ?? NSAttributedString(string: single, attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 8.5, weight: .medium),
                .foregroundColor: NSColor.white
            ])
        let size = fitted.size()
        fitted.draw(at: CGPoint(x: cell.midX - size.width / 2, y: cell.midY - size.height / 2))
    }

    private func fittedLine(_ text: String, maxWidth: CGFloat, maxSize: CGFloat, minSize: CGFloat) -> NSAttributedString? {
        var size = maxSize
        while size >= minSize - 0.01 {
            let font = NSFont.monospacedDigitSystemFont(ofSize: size, weight: .medium)
            let string = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor.white])
            if string.size().width <= maxWidth { return string }
            size -= 0.5
        }
        return nil
    }

    private func fittedStack(
        _ lines: [String],
        maxWidth: CGFloat,
        maxSize: CGFloat,
        minSize: CGFloat
    ) -> [NSAttributedString]? {
        var size = maxSize
        while size >= minSize - 0.01 {
            let font = NSFont.monospacedDigitSystemFont(ofSize: size, weight: .medium)
            let rendered = lines.map {
                NSAttributedString(string: $0, attributes: [.font: font, .foregroundColor: NSColor.white])
            }
            if rendered.allSatisfy({ $0.size().width <= maxWidth }) { return rendered }
            size -= 0.5
        }
        return nil
    }

    private func drawStack(_ lines: [NSAttributedString], in rect: CGRect, rightAligned: Bool) {
        let gap: CGFloat = 1
        let sizes = lines.map { $0.size() }
        let totalHeight = sizes.reduce(0) { $0 + $1.height } + gap * CGFloat(max(0, lines.count - 1))
        var top = rect.midY + totalHeight / 2
        for (line, size) in zip(lines, sizes) {
            top -= size.height
            let x = rightAligned ? rect.maxX - size.width : rect.midX - size.width / 2
            line.draw(at: CGPoint(x: x, y: top))
            top -= gap
        }
    }

    private func drawText(_ text: String, in cell: CGRect, size: CGFloat) {
        let font = NSFont.systemFont(ofSize: size, weight: .medium)
        let string = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor.white])
        let measured = string.size()
        if measured.width > cell.width - 2, size > 10 {
            drawText(text, in: cell, size: size - 1)
            return
        }
        string.draw(at: CGPoint(x: cell.midX - measured.width / 2, y: cell.midY - measured.height / 2))
    }

    private func drawSymbol(_ name: String, in cell: CGRect, size: CGFloat) {
        let configuration = NSImage.SymbolConfiguration(pointSize: size, weight: .medium)
            .applying(.init(paletteColors: [.white]))
        guard let icon = (NSImage(systemSymbolName: name, accessibilityDescription: nil)
            ?? NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil))?
            .withSymbolConfiguration(configuration) else { return }
        let extent = icon.size
        icon.draw(in: CGRect(x: cell.midX - extent.width / 2, y: cell.midY - extent.height / 2,
                             width: extent.width, height: extent.height))
    }
}

@MainActor
private final class HyprVTrayButton: NSView {
    var unpackedEntries: [HyprVStatusSlot.LaidOutEntry] = [] {
        didSet { if oldValue != unpackedEntries { hoverRect = nil; needsDisplay = true } }
    }
    var overflowButtonFrame: CGRect? {
        didSet { if oldValue != overflowButtonFrame { hoverRect = nil; needsDisplay = true } }
    }
    var slots: [HyprVStatusSlot] = []
    private var shown: [HyprVStatusSlot] = []
    private var selection: HyprVStatusSlot?
    private var hoverRect: CGRect? {
        didSet { if oldValue != hoverRect { needsDisplay = true } }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for tracking in trackingAreas { removeTrackingArea(tracking) }
        addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited, .mouseMoved],
            owner: self
        ))
    }

    private func localRect(for screenRect: CGRect) -> CGRect? {
        guard let window else { return nil }
        return CGRect(x: screenRect.minX - window.frame.minX, y: 0, width: screenRect.width, height: bounds.height)
    }

    private func target(at point: CGPoint) -> (rect: CGRect, slot: HyprVStatusSlot?)? {
        if let overflowButtonFrame, let rect = localRect(for: overflowButtonFrame),
           rect.insetBy(dx: -2, dy: 0).contains(point)
        {
            return (rect, nil)
        }
        for entry in unpackedEntries {
            guard let rect = localRect(for: entry.frame), rect.insetBy(dx: -1, dy: 0).contains(point) else {
                continue
            }
            return (rect, entry.slot)
        }
        return nil
    }

    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
    override func mouseExited(with event: NSEvent) {
        hoverRect = nil
        toolTip = nil
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let hit = target(at: point) else {
            hoverRect = nil
            toolTip = nil
            return
        }
        hoverRect = hit.rect
        if let slot = hit.slot {
            let resolved = HyprVStatusSlot.resolvedAppPresentation(for: slot.pid)
            let base = resolved?.name ?? (slot.inputBadge ?? (slot.label.isEmpty ? "Application" : slot.label))
            toolTip = slot.title.isEmpty ? base : "\(base) (\(slot.title))"
        } else {
            toolTip = nil
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let hoverRect else { return }
        NSColor.white.withAlphaComponent(0.16).setFill()
        NSBezierPath(roundedRect: hoverRect.insetBy(dx: 1, dy: 4), xRadius: 7, yRadius: 7).fill()
    }

    override func rightMouseDown(with event: NSEvent) {
        handleClick(event, preferMenu: true)
    }

    override func mouseDown(with event: NSEvent) {
        handleClick(event, preferMenu: false)
    }

    private func handleClick(_ event: NSEvent, preferMenu: Bool) {
        guard let window, shown.isEmpty else { return }
        let point = convert(event.locationInWindow, from: nil)
        if let hit = target(at: point), let slot = hit.slot {
            Self.activate(slot, preferMenu: preferMenu)
            return
        }
        guard !slots.isEmpty else { return }
        shown = slots
        defer { shown = []; selection = nil }
        let menu = NSMenu()
        menu.autoenablesItems = false
        let icons = NSStackView()
        icons.orientation = .horizontal
        icons.spacing = 3
        icons.edgeInsets = NSEdgeInsets(top: 3, left: 7, bottom: 3, right: 7)
        for (index, slot) in shown.enumerated() {
            let resolved = HyprVStatusSlot.resolvedAppPresentation(for: slot.pid)
            let fallbackSymbol = NSImage(systemSymbolName: slot.symbol ?? "circle.grid.2x2.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 16, weight: .medium).applying(.init(paletteColors: [.white])))
            guard let image = (resolved?.icon?.copy() as? NSImage) ?? fallbackSymbol else { continue }
            let baseTitle = resolved?.name ?? (slot.inputBadge ?? (slot.label.isEmpty ? "Application" : slot.label))
            let title = slot.title.isEmpty ? baseTitle : "\(baseTitle) (\(slot.title))"
            image.size = NSSize(width: 24, height: 24)
            let button = NSButton(image: image, target: self, action: #selector(choose(_:)))
            button.tag = index
            button.imagePosition = .imageOnly
            button.isBordered = false
            button.showsBorderOnlyWhileMouseInside = true
            button.toolTip = title
            button.setAccessibilityLabel(title)
            button.widthAnchor.constraint(equalToConstant: 32).isActive = true
            button.heightAnchor.constraint(equalToConstant: 32).isActive = true
            icons.addArrangedSubview(button)
        }
        guard !icons.arrangedSubviews.isEmpty else { return }
        let item = NSMenuItem()
        icons.setFrameSize(icons.fittingSize)
        item.view = icons
        menu.addItem(item)
        menu.appearance = NSAppearance(named: .darkAqua)
        trackingMenu = menu
        defer { trackingMenu = nil }
        let anchorX = overflowButtonFrame?.midX ?? window.frame.midX
        menu.popUp(positioning: nil, at: CGPoint(x: anchorX - menu.size.width / 2,
                                                y: window.frame.minY), in: nil)
        guard let slot = selection else { return }
        Self.activate(slot, preferMenu: preferMenu)
    }

    private static func activate(_ slot: HyprVStatusSlot, preferMenu: Bool) {
        Task.detached(priority: .userInitiated) {
            // Resolve the selected app again. All collapsed icons overlap, so
            // injecting a coordinate click could activate a different app.
            let index = MenuBarItemLocator.HostedItemIndex()
            guard let items = index.items(for: slot.pid) else { return }
            let matches = items.filter { $0.frame == slot.frame }
            let item: MenuBarItemLocator.MenuBarItemElement?
            if matches.count == 1 {
                item = matches[0]
            } else if items.indices.contains(slot.ordinal) {
                item = items[slot.ordinal]
            } else {
                item = items.first
            }
            guard let item else { return }
            let element = MenuBarItemLocator.bounded(item.element)
            let primary = (preferMenu ? kAXShowMenuAction : kAXPressAction) as CFString
            let fallback = (preferMenu ? kAXPressAction : kAXShowMenuAction) as CFString
            if AXUIElementPerformAction(element, primary) == .actionUnsupported {
                AXUIElementPerformAction(element, fallback)
            }
        }
    }

    private weak var trackingMenu: NSMenu?

    @objc private func choose(_ item: NSButton) {
        if shown.indices.contains(item.tag) { selection = shown[item.tag] }
        trackingMenu?.cancelTracking()
    }
}

@MainActor
final class HyprVStatusRail {
    private let tray = HyprVTrayButton()
    private lazy var trigger: NSPanel = {
        let button = Self.panel(tray)
        button.isOpaque = false
        button.backgroundColor = .clear
        button.ignoresMouseEvents = false
        button.acceptsMouseMovedEvents = true
        button.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        return button
    }()
    private let apple = HyprVStatusView()
    private let status = HyprVStatusView()
    private lazy var leading = Self.panel(apple)
    private lazy var trailing = Self.panel(status)
    private var pending: Task<Void, Never>?
    private var nextRead: TimeInterval = 0
    private var misses = 0
    private let overflow = NativeMenuBarOverflowWatcher()

    init() {
        overflow.onChange = { [weak self] in self?.nextRead = 0 }
    }

    private static func panel(_ view: NSView) -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.isOpaque = true
        panel.backgroundColor = .black
        panel.ignoresMouseEvents = true
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        panel.contentView = view
        return panel
    }

    func hide() {
        overflow.setActive(false)
        pending?.cancel()
        pending = nil
        if trigger.isVisible { trigger.orderOut(nil) }
        if leading.isVisible { leading.orderOut(nil) }
        if trailing.isVisible { trailing.orderOut(nil) }
        nextRead = 0
    }

    func refresh(area: CGRect, screen: CGRect, rightArea: CGRect? = nil) {
        overflow.setActive(true)
        apple.apple = true
        let first = CGRect(x: screen.minX, y: area.minY, width: area.minX - screen.minX, height: area.height)
        if leading.frame != first { leading.setFrame(first, display: true) }
        if !leading.isVisible { leading.orderFrontRegardless() }
        let now = ProcessInfo.processInfo.systemUptime
        guard pending == nil, now >= nextRead else { return }
        let hasLiveReadout = status.entries.contains { !$0.slot.title.isEmpty }
        nextRead = now + (!overflow.overflow.itemFrames.isEmpty ? 0.25 : (hasLiveReadout ? 0.5 : 1))
        let frame = CGRect(x: area.maxX, y: area.minY, width: screen.maxX - area.maxX, height: area.height)
        let native = ScreenCoordinateSpace.toWindowServer(rect: frame)
        let unpackMinX = (rightArea?.minX ?? area.maxX) + 6
        pending = Task { [weak self] in
            let all = await Task.detached(priority: .utility) { HyprVStatusSlot.snapshot() }.value
            guard !Task.isCancelled, let self else { return }
            pending = nil
            let layout = HyprVStatusSlot.layout(all, in: native, minX: unpackMinX)
            guard layout.entries.contains(where: { $0.slot.isClock }) else {
                misses += 1
                if misses >= 2 { trailing.orderOut(nil); trigger.orderOut(nil) }
                return
            }
            misses = 0
            if status.entries != layout.entries || trailing.frame != frame {
                status.entries = layout.entries
                trailing.setFrame(frame, display: false)
                status.needsDisplay = true
            }
            if !trailing.isVisible { trailing.orderFrontRegardless() }
            let interactiveEntries = layout.entries.filter(\.interactive)
            tray.unpackedEntries = interactiveEntries
            tray.overflowButtonFrame = layout.overflowButtonFrame
            tray.slots = layout.overflowSlots
            var interactiveRects = interactiveEntries.map(\.frame)
            if let overflowFrame = layout.overflowButtonFrame {
                interactiveRects.append(overflowFrame)
            }
            if let minX = interactiveRects.map(\.minX).min(),
               let maxX = interactiveRects.map(\.maxX).max()
            {
                let hit = CGRect(
                    x: floor(minX - 3),
                    y: area.minY,
                    width: ceil(maxX - minX + 6),
                    height: area.height
                )
                if trigger.frame != hit { trigger.setFrame(hit, display: false) }
                if !trigger.isVisible { trigger.orderFrontRegardless() }
            } else if trigger.isVisible {
                trigger.orderOut(nil)
            }
        }
    }
}
