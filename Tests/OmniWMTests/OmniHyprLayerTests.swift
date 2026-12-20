// SPDX-License-Identifier: GPL-2.0-only
import CoreGraphics
import Darwin
import Foundation
@testable import OmniWM
import XCTest

final class OmniHyprLayerTests: XCTestCase {
    private func row(_ id: UInt32, pid: Int32 = 3, parent: UInt32 = 0) -> WindowServerInfo {
        WindowServerInfo(id: id, pid: pid, level: 0, frame: .zero, parentId: parent)
    }

    func testUnconfirmedSuccessIsNotRetriedOnEveryFrame() {
        var policy = OmniHyprLayerPolicy()
        let targets = OmniHyprLayerPolicy.targets([row(1), row(2, parent: 1), row(3)], tiles: [1, 2])
        XCTAssertEqual(targets, [.init(id: 1, pid: 3)])
        var writes = 0
        for _ in 0 ..< 10 {
            policy.apply(targets, live: [1: row(1)], read: { _ in 0 }, write: { _, _ in writes += 1; return true })
        }
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(policy.rejected, targets)
        XCTAssertTrue(policy.lowered.isEmpty)
    }

    func testRestoreOnlyOwnedChangesAndRetryFailedRestore() {
        var policy = OmniHyprLayerPolicy()
        var levels: [UInt32: Int32] = [1: 0, 2: 0, 3: -20]
        func level(_ id: UInt32) -> Int32 { levels[id]! }
        func write(_ id: UInt32, _ value: Int32) -> Bool { levels[id] = value; return true }
        let live: [UInt32: WindowServerInfo] = [1: row(1), 2: row(2), 3: row(3)]
        let targets = OmniHyprLayerPolicy.targets(Array(live.values), tiles: [1, 2, 3])
        policy.apply(targets, live: live, read: level, write: write)
        XCTAssertEqual(policy.lowered.count, 2)
        XCTAssertEqual(levels[1], -20)
        policy.apply([], live: [1: row(1), 2: row(2, pid: 4)], read: level, write: { _, _ in false })
        XCTAssertEqual(policy.lowered, [.init(id: 1, pid: 3)])
        policy.apply([], live: live, read: level, write: write)
        XCTAssertEqual(levels, [1: 0, 2: -20, 3: -20])
    }

    func testGoldenGateMultipleDisplays() {
        var state = GoldenGateOverview()
        state.update(id: 1, created: true, type: 3, name: "other")
        state.update(id: 2, created: true, type: 0, name: "SpacesBarWindowController")
        XCTAssertFalse(state.active)
        for id: UInt64 in [3, 4] {
            state.update(id: id, created: true, type: 3, name: "SpacesBarWindowController")
        }
        state.update(id: 3, created: false, type: 0, name: nil)
        XCTAssertTrue(state.active)
        state.update(id: 4, created: false, type: 0, name: nil)
        XCTAssertFalse(state.active)
    }

    func testBatchApplyAndResetRejectedAfterBackendConnects() {
        var policy = OmniHyprLayerPolicy()
        var levels: [UInt32: Int32] = [1: 0, 2: 0, 3: 0]
        let live: [UInt32: WindowServerInfo] = [1: row(1), 2: row(2), 3: row(3)]
        let targets = OmniHyprLayerPolicy.targets(Array(live.values), tiles: [1, 2])

        // Simulate direct-write rejection before Dock SA loads.
        policy.apply(targets, live: live, read: { levels[$0]! }, write: { _, _ in false })
        XCTAssertEqual(policy.rejected, targets)
        XCTAssertTrue(policy.lowered.isEmpty)

        // Dock SA connects -> resetRejected() allows immediate batch retry.
        policy.resetRejected()
        var batchCalls = 0
        let applied = policy.applyBatch(
            targets,
            live: live,
            read: { levels[$0]! },
            writeBatch: { updates in
                batchCalls += 1
                var outcomes: [UInt32: OmniHyprDockSubLevelOutcome] = [:]
                for update in updates {
                    levels[update.windowId] = update.sublevel
                    outcomes[update.windowId] = OmniHyprDockSubLevelOutcome(
                        windowId: update.windowId,
                        sublevel: update.sublevel,
                        slsError: 0
                    )
                }
                return outcomes
            }
        )
        XCTAssertTrue(applied)
        XCTAssertEqual(batchCalls, 1)
        XCTAssertEqual(policy.lowered, targets)
        XCTAssertEqual(levels[1], OmniHyprLayerPolicy.below)
        XCTAssertEqual(levels[2], OmniHyprLayerPolicy.below)
        XCTAssertEqual(levels[3], 0)

        // Now shift desired set to [2, 3]: restores 1 and lowers 3 in a single batch.
        let nextTargets = OmniHyprLayerPolicy.targets(Array(live.values), tiles: [2, 3])
        var sentUpdates: [OmniHyprDockSubLevelUpdate] = []
        let shifted = policy.applyBatch(
            nextTargets,
            live: live,
            read: { levels[$0]! },
            writeBatch: { updates in
                sentUpdates = updates
                var outcomes: [UInt32: OmniHyprDockSubLevelOutcome] = [:]
                for update in updates {
                    levels[update.windowId] = update.sublevel
                    outcomes[update.windowId] = OmniHyprDockSubLevelOutcome(
                        windowId: update.windowId,
                        sublevel: update.sublevel,
                        slsError: 0
                    )
                }
                return outcomes
            }
        )
        XCTAssertTrue(shifted)
        XCTAssertEqual(Set(sentUpdates), [
            OmniHyprDockSubLevelUpdate(windowId: 1, sublevel: 0),
            OmniHyprDockSubLevelUpdate(windowId: 3, sublevel: OmniHyprLayerPolicy.below)
        ])
        XCTAssertEqual(levels, [1: 0, 2: OmniHyprLayerPolicy.below, 3: OmniHyprLayerPolicy.below])
    }

    func testDockClientRoundTripBatchAndChunkingOverUnixSocket() throws {
        let socketPath = "/tmp/omnihypr-swift-test-\(getpid())-\(UInt32.random(in: 1 ... 999_999)).socket"
        defer { unlink(socketPath) }

        let server = try MockDockSocketServer(socketPath: socketPath, dockPID: 4242)
        defer { server.stop() }

        let client = OmniHyprDockClient(socketPath: socketPath, retryInterval: 0)
        XCTAssertTrue(client.connectIfNeeded(now: 1.0))
        XCTAssertTrue(client.isConnected)
        XCTAssertEqual(client.connectedDockPID, 4242)
        XCTAssertEqual(client.connectionEpoch, 1)

        // Send 70 updates to verify >64 batch chunking.
        let updates = (1 ... 70).map { wid in
            OmniHyprDockSubLevelUpdate(windowId: UInt32(wid), sublevel: OmniHyprLayerPolicy.below)
        }
        let outcomes = try XCTUnwrap(client.setSublevels(updates))
        XCTAssertEqual(outcomes.count, 70)
        XCTAssertEqual(outcomes[1]?.sublevel, OmniHyprLayerPolicy.below)
        XCTAssertEqual(outcomes[70]?.sublevel, OmniHyprLayerPolicy.below)

        let queried = try XCTUnwrap(client.getSublevel(windowId: 42))
        XCTAssertEqual(queried.sublevel, OmniHyprLayerPolicy.below)
        XCTAssertTrue(queried.succeeded)

        client.restoreSessionAndDisconnect()
        XCTAssertFalse(client.isConnected)
        XCTAssertEqual(server.sublevel(for: 42), 0)

        // Reconnect bumps epoch.
        XCTAssertTrue(client.connectIfNeeded(now: 2.0))
        XCTAssertEqual(client.connectionEpoch, 2)
        client.disconnect()
    }
}

private final class MockDockSocketServer: @unchecked Sendable {
    private let listenFD: Int32
    private let dockPID: Int32
    private let lock = NSLock()
    private var levels: [UInt32: Int32] = [:]
    private var stopped = false
    private let queue = DispatchQueue(label: "test.omnihypr.mock-dock-server")

    init(socketPath: String, dockPID: Int32) throws {
        self.dockPID = dockPID
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        unlink(socketPath)

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for idx in 0 ..< bytes.count { buf[idx] = bytes[idx] }
            buf[bytes.count] = 0
        }
        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindRC == 0, listen(fd, 4) == 0 else {
            close(fd)
            throw POSIXError(.EADDRINUSE)
        }
        listenFD = fd
        queue.async { [weak self] in self?.acceptLoop() }
    }

    func sublevel(for wid: UInt32) -> Int32 {
        lock.lock()
        defer { lock.unlock() }
        return levels[wid] ?? 0
    }

    func stop() {
        lock.lock()
        stopped = true
        lock.unlock()
        shutdown(listenFD, SHUT_RDWR)
        close(listenFD)
    }

    private func acceptLoop() {
        while true {
            let clientFD = accept(listenFD, nil, nil)
            if clientFD < 0 { break }
            handleClient(clientFD)
            close(clientFD)
        }
    }

    private func handleClient(_ fd: Int32) {
        var owned: Set<UInt32> = []
        while let req = readBytes(fd, count: 16) {
            let opcode = req[6]
            let count = req.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 8, as: UInt32.self) }
            switch opcode {
            case 1: // PING
                sendReply(fd, status: 0, count: 0, results: [])
            case 2: // GET_SUBLEVEL
                guard count == 1, let body = readBytes(fd, count: 8) else { return }
                let wid = body.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self) }
                let value = sublevel(for: wid)
                sendReply(fd, status: 0, count: 1, results: [(wid, value, 0)])
            case 3, 4: // SET_SUBLEVEL / BATCH
                guard count > 0, count <= 64, let body = readBytes(fd, count: Int(count) * 8) else { return }
                var res: [(UInt32, Int32, Int32)] = []
                lock.lock()
                for idx in 0 ..< Int(count) {
                    let wid = body.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: idx * 8, as: UInt32.self) }
                    let target = body.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: idx * 8 + 4, as: Int32.self) }
                    levels[wid] = target
                    if target == 0 { owned.remove(wid) } else { owned.insert(wid) }
                    res.append((wid, target, 0))
                }
                lock.unlock()
                sendReply(fd, status: 0, count: count, results: res)
            case 5: // RESTORE_SESSION
                lock.lock()
                for wid in owned { levels[wid] = 0 }
                owned.removeAll()
                lock.unlock()
                sendReply(fd, status: 0, count: 0, results: [])
            default:
                sendReply(fd, status: 2, count: 0, results: [])
                return
            }
        }
    }

    private func sendReply(_ fd: Int32, status: UInt8, count: UInt32, results: [(UInt32, Int32, Int32)]) {
        var bytes = [UInt8](repeating: 0, count: 16 + results.count * 12)
        write(UInt32(0x4F48_4453), to: &bytes, at: 0)
        write(UInt16(1), to: &bytes, at: 4)
        bytes[6] = status
        write(count, to: &bytes, at: 8)
        write(dockPID, to: &bytes, at: 12)
        for (idx, item) in results.enumerated() {
            let offset = 16 + idx * 12
            write(item.0, to: &bytes, at: offset)
            write(item.1, to: &bytes, at: offset + 4)
            write(item.2, to: &bytes, at: offset + 8)
        }
        bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < raw.count {
                let n = send(fd, base.advanced(by: sent), raw.count - sent, 0)
                if n <= 0 { break }
                sent += n
            }
        }
    }

    private func readBytes(_ fd: Int32, count: Int) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: count)
        let ok = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            var got = 0
            while got < count {
                let n = recv(fd, base.advanced(by: got), count - got, 0)
                if n <= 0 { return false }
                got += n
            }
            return true
        }
        return ok ? bytes : nil
    }

    private func write<Value>(_ value: Value, to bytes: inout [UInt8], at offset: Int) {
        withUnsafeBytes(of: value) { raw in
            for idx in 0 ..< raw.count { bytes[offset + idx] = raw[idx] }
        }
    }
}
