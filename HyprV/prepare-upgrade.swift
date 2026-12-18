// SPDX-License-Identifier: GPL-2.0-only
import AppKit

let bundle = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL
let cli = bundle.appendingPathComponent("Contents/MacOS/omniwmctl")
let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/hyprv/upgrade.json")
func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}
func query(_ group: String, _ flag: String) throws -> [[String: Any]] {
    let process = Process(), pipe = Pipe()
    process.executableURL = cli
    process.arguments = ["query", group, flag]
    process.standardOutput = pipe
    try process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0,
          let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
          let result = root["result"] as? [String: Any],
          let payload = result["payload"] as? [String: Any],
          let rows = payload[group] as? [[String: Any]] else { fail("Cannot read the running layout") }
    return rows
}
guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "app.hyprv.OmniWM")
    .first(where: { $0.bundleURL?.standardizedFileURL.path == bundle.path }) else {
    print("idle")
    exit(0)
}
guard let active = try query("workspaces", "--current").first?["rawName"] as? String else {
    fail("Cannot identify the active workspace")
}
var state: [String: Any] = ["created": Date().timeIntervalSince1970, "active": active, "views": [:]]
if let window = try query("windows", "--focused").first,
   let pid = window["pid"] as? Int, let id = window["windowId"] as? Int {
    state["focus"] = ["pid": pid, "windowId": id]
}
if CommandLine.arguments.contains("--check") {
    print("workspace \(active), focused window recorded: \(state["focus"] != nil)")
    exit(0)
}
try JSONSerialization.data(withJSONObject: state).write(to: url, options: .atomic)
func cancel() -> Never {
    try? FileManager.default.removeItem(at: url)
    fail("OmniWM did not quit cleanly. Keeping the existing app.")
}
guard app.terminate() else { cancel() }
// NSRunningApplication can lag the actual process exit in a CLI run loop.
func exited() -> Bool {
    if kill(app.processIdentifier, 0) == -1 && errno == ESRCH { return true }
    return app.isTerminated && NSRunningApplication(processIdentifier: app.processIdentifier) == nil
}
let deadline = Date().addingTimeInterval(15)
while !exited() && Date() < deadline {
    RunLoop.current.run(until: Date().addingTimeInterval(0.05))
}
guard exited() else { cancel() }
print("restart")
