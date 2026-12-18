#!/usr/bin/swift
// SPDX-License-Identifier: GPL-2.0-only
// Compare the WM model with the live stack without collecting titles or screenshots.
import AppKit

struct Row {
    let id: Int
    let pid: Int
    let workspace: String
    let floating: Bool
    let level: Int
    let frame: CGRect
}

func inversions(_ rows: [Row], screens: [CGRect]) -> [String] {
    var result: [String] = []
    for (i, panel) in rows.enumerated() where panel.floating {
        for tile in rows.prefix(i) where !tile.floating && tile.workspace == panel.workspace && tile.level == panel.level {
            let overlap = tile.frame.intersection(panel.frame)
            guard screens.contains(where: { !$0.intersection(overlap).isEmpty }) else { continue }
            result.append("workspace=\(panel.workspace) tile=\(tile.pid)/\(tile.id) above float=\(panel.pid)/\(panel.id)")
        }
    }
    return result
}

if CommandLine.arguments.contains("--self-test") {
    let box = CGRect(x: 0, y: 0, width: 600, height: 400)
    let tile = Row(id: 1, pid: 10, workspace: "2", floating: false, level: 0, frame: box)
    let panel = Row(id: 2, pid: 20, workspace: "2", floating: true, level: 0, frame: box)
    precondition(inversions([tile, panel], screens: [box]).count == 1)
    precondition(inversions([panel, tile], screens: [box]).isEmpty)
    precondition(inversions([tile, panel], screens: [box.offsetBy(dx: 600, dy: 0)]).isEmpty)
    print("ok")
    exit(0)
}
guard !NSRunningApplication.runningApplications(withBundleIdentifier: "app.hyprv.OmniWM").isEmpty else {
    print("OmniWM HyprV is stopped")
    exit(0)
}
let command = Process(), output = Pipe()
command.executableURL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Applications/OmniWM HyprV.app/Contents/MacOS/omniwmctl")
command.arguments = ["query", "windows", "--visible", "--fields", "pid,window-id,mode,workspace,is-focused"]
command.standardOutput = output
try command.run()
let data = output.fileHandleForReading.readDataToEndOfFile()
command.waitUntilExit()
guard command.terminationStatus == 0,
      let root = try JSONSerialization.jsonObject(with: data) as? NSDictionary,
      let windows = root.value(forKeyPath: "result.payload.windows") as? [[String: Any]],
      let stack = CGWindowListCopyWindowInfo(.optionOnScreenOnly, 0) as? [[String: Any]] else {
    print("Window data unavailable")
    exit(1)
}
let rows: [Row] = stack.compactMap { item in
    guard let id = item["kCGWindowNumber"] as? Int, let pid = item["kCGWindowOwnerPID"] as? Int,
          let window = windows.first(where: { $0["windowId"] as? Int == id && $0["pid"] as? Int == pid }),
          let workspace = window["workspace"] as? [String: Any], let name = workspace["rawName"] as? String,
          let mode = window["mode"] as? String, let level = item["kCGWindowLayer"] as? Int,
          let bounds = item["kCGWindowBounds"] as? NSDictionary,
          let frame = CGRect(dictionaryRepresentation: bounds) else { return nil }
    print("workspace=\(name) \(mode)=\(pid)/\(id) level=\(level) focus=\(window["isFocused"] as? Bool == true)")
    return Row(id: id, pid: pid, workspace: name, floating: mode == "floating", level: level, frame: frame)
}
let screens = NSScreen.screens.compactMap { screen in
    (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32).map(CGDisplayBounds)
}
let findings = inversions(rows, screens: screens)
print("matched=\(rows.count)/\(windows.count) inversions=\(findings.count)")
for finding in findings { print(finding) }
