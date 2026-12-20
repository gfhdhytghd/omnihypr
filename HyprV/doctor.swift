#!/usr/bin/swift
// SPDX-License-Identifier: GPL-2.0-only
// Compare the WM model with the live stack without collecting titles or screenshots.
import AppKit
import Darwin

private let querySubLevel: ((UInt32) -> Int32)? = {
    typealias MainConn = @convention(c) () -> Int32
    typealias GetSubLevel = @convention(c) (Int32, UInt32) -> Int32
    guard let handle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY),
          let mainSym = dlsym(handle, "SLSMainConnectionID"),
          let subSym = dlsym(handle, "SLSGetWindowSubLevel")
    else { return nil }
    let mainConn = unsafeBitCast(mainSym, to: MainConn.self)
    let getSub = unsafeBitCast(subSym, to: GetSubLevel.self)
    let cid = mainConn()
    return { getSub(cid, $0) }
}()

struct Row {
    let id: Int
    let pid: Int
    let workspace: String
    let floating: Bool
    let level: Int
    let frame: CGRect
}

struct OrderCheck {
    let matched: Int
    let expected: Int
    var comparisons = 0
    var findings: [String] = []

    var verdict: String {
        if !findings.isEmpty { return "covered" }
        if matched != expected { return "incomplete" }
        if comparisons == 0 { return "no-overlap" }
        return "ordered"
    }

    var exitStatus: Int32 {
        if !findings.isEmpty { return 1 }
        return verdict == "ordered" ? 0 : 2
    }
}

func checkOrder(_ rows: [Row], expected: Int, screens: [CGRect]) -> OrderCheck {
    var result = OrderCheck(matched: rows.count, expected: expected)
    for (i, panel) in rows.enumerated() where panel.floating {
        for (j, tile) in rows.enumerated() where !tile.floating && tile.workspace == panel.workspace {
            let overlap = tile.frame.intersection(panel.frame)
            guard screens.contains(where: { !$0.intersection(overlap).isEmpty }) else { continue }
            result.comparisons += 1
            if j < i {
                result.findings.append("workspace=\(panel.workspace) tile=\(tile.pid)/\(tile.id) above float=\(panel.pid)/\(panel.id)")
            }
        }
    }
    return result
}

if CommandLine.arguments.contains("--self-test") {
    let box = CGRect(x: 0, y: 0, width: 600, height: 400)
    let tile = Row(id: 1, pid: 10, workspace: "2", floating: false, level: 0, frame: box)
    let panel = Row(id: 2, pid: 20, workspace: "2", floating: true, level: 0, frame: box)
    let covered = checkOrder([tile, panel], expected: 2, screens: [box])
    precondition(covered.exitStatus == 1 && covered.findings.count == 1)
    let normal = checkOrder([panel, tile], expected: 2, screens: [box])
    precondition(normal.exitStatus == 0 && normal.comparisons == 1)
    precondition(checkOrder([panel, tile], expected: 3, screens: [box]).exitStatus == 2)
    precondition(checkOrder([], expected: 0, screens: [box]).exitStatus == 2)
    precondition(checkOrder([tile], expected: 1, screens: [box]).exitStatus == 2)
    precondition(checkOrder([tile, panel], expected: 2, screens: [box.offsetBy(dx: 600, dy: 0)]).exitStatus == 2)
    let other = Row(id: 3, pid: 10, workspace: "3", floating: false, level: 0, frame: box)
    precondition(checkOrder([other, panel], expected: 2, screens: [box]).exitStatus == 2)
    print("ok")
    exit(0)
}
let managers = NSRunningApplication.runningApplications(withBundleIdentifier: "app.hyprv.OmniWM")
guard managers.count == 1, let bundle = managers.first?.bundleURL else {
    print(managers.isEmpty ? "verdict=stopped" : "verdict=ambiguous")
    exit(2)
}
let command = Process(), output = Pipe()
command.executableURL = bundle.appendingPathComponent("Contents/MacOS/omniwmctl")
command.arguments = ["query", "windows", "--visible", "--fields", "pid,window-id,mode,workspace,is-focused"]
command.standardOutput = output
do {
    try command.run()
} catch {
    print("verdict=unavailable")
    exit(2)
}
let data = output.fileHandleForReading.readDataToEndOfFile()
command.waitUntilExit()
guard command.terminationStatus == 0,
      let root = try JSONSerialization.jsonObject(with: data) as? NSDictionary,
      let windows = root.value(forKeyPath: "result.payload.windows") as? [[String: Any]],
      let stack = CGWindowListCopyWindowInfo(.optionOnScreenOnly, 0) as? [[String: Any]] else {
    print("verdict=unavailable")
    exit(2)
}
let rows: [Row] = stack.compactMap { item in
    guard let id = item["kCGWindowNumber"] as? Int, let pid = item["kCGWindowOwnerPID"] as? Int,
          let window = windows.first(where: { $0["windowId"] as? Int == id && $0["pid"] as? Int == pid }),
          let workspace = window["workspace"] as? [String: Any], let name = workspace["rawName"] as? String,
          let mode = window["mode"] as? String, mode == "tiling" || mode == "floating",
          let level = item["kCGWindowLayer"] as? Int,
          let bounds = item["kCGWindowBounds"] as? NSDictionary,
          let frame = CGRect(dictionaryRepresentation: bounds) else { return nil }
    let sublevel = querySubLevel?(UInt32(id))
    let subText = sublevel.map { " sublevel=\($0)" } ?? ""
    print("workspace=\(name) \(mode)=\(pid)/\(id) level=\(level)\(subText) focus=\(window["isFocused"] as? Bool == true)")
    return Row(id: id, pid: pid, workspace: name, floating: mode == "floating", level: level, frame: frame)
}
let screens = NSScreen.screens.compactMap { screen in
    (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32).map(CGDisplayBounds)
}
let result = checkOrder(rows, expected: windows.count, screens: screens)
let saSocket = "/tmp/omnihypr-dock-\(getuid()).socket"
let dockSAState = FileManager.default.fileExists(atPath: saSocket) ? "socket-present" : "socket-absent"
print("matched=\(rows.count)/\(windows.count) pairs=\(result.comparisons) inversions=\(result.findings.count) dock_sa=\(dockSAState) verdict=\(result.verdict)")
for finding in result.findings { print(finding) }
exit(result.exitStatus)
