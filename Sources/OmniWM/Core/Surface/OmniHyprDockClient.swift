// SPDX-License-Identifier: GPL-2.0-only
// Scripting addition client adapted from yabai (MIT).
// Copyright (c) 2019 Åsmund Vikane. See Resources/Licenses/yabai-LICENSE.txt.

import Darwin
import Foundation

struct OmniHyprDockStatus: Equatable, Sendable {
    let dockPID: Int32
    let protocolVersion: UInt16
}

struct OmniHyprDockSubLevelUpdate: Hashable, Sendable {
    let windowId: UInt32
    let sublevel: Int32
}

struct OmniHyprDockSubLevelOutcome: Equatable, Sendable {
    let windowId: UInt32
    let sublevel: Int32
    let slsError: Int32

    var succeeded: Bool { slsError == 0 }
}

private enum OmniHyprDockWire {
    static let magic: UInt32 = 0x4F48_4453
    static let version: UInt16 = 1
    static let maxBatch = 64

    static let opPing: UInt8 = 1
    static let opGetSubLevel: UInt8 = 2
    static let opSetSubLevel: UInt8 = 3
    static let opSetSubLevelBatch: UInt8 = 4
    static let opRestoreSession: UInt8 = 5

    static let flagPersist: UInt8 = 1

    static let statusOK: UInt8 = 0

    static let requestHeaderSize = 16
    static let windowOpSize = 8
    static let replyHeaderSize = 16
    static let windowResultSize = 12

    struct ReplyHeader {
        let magic: UInt32
        let version: UInt16
        let status: UInt8
        let count: UInt32
        let dockPID: Int32
    }

    static func encodeRequestHeader(
        opcode: UInt8,
        flags: UInt8,
        count: UInt32
    ) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: requestHeaderSize)
        write(magic, to: &bytes, at: 0)
        write(version, to: &bytes, at: 4)
        bytes[6] = opcode
        bytes[7] = flags
        write(count, to: &bytes, at: 8)
        return bytes
    }

    static func encodeWindowOps(_ updates: [OmniHyprDockSubLevelUpdate]) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: updates.count * windowOpSize)
        for (index, item) in updates.enumerated() {
            let offset = index * windowOpSize
            write(item.windowId, to: &bytes, at: offset)
            write(item.sublevel, to: &bytes, at: offset + 4)
        }
        return bytes
    }

    static func decodeReplyHeader(_ bytes: [UInt8]) -> ReplyHeader? {
        guard bytes.count == replyHeaderSize else { return nil }
        return ReplyHeader(
            magic: read(UInt32.self, from: bytes, at: 0),
            version: read(UInt16.self, from: bytes, at: 4),
            status: bytes[6],
            count: read(UInt32.self, from: bytes, at: 8),
            dockPID: read(Int32.self, from: bytes, at: 12)
        )
    }

    static func decodeResults(_ bytes: [UInt8], count: Int) -> [OmniHyprDockSubLevelOutcome]? {
        guard bytes.count == count * windowResultSize else { return nil }
        var outcomes: [OmniHyprDockSubLevelOutcome] = []
        outcomes.reserveCapacity(count)
        for index in 0 ..< count {
            let offset = index * windowResultSize
            outcomes.append(
                OmniHyprDockSubLevelOutcome(
                    windowId: read(UInt32.self, from: bytes, at: offset),
                    sublevel: read(Int32.self, from: bytes, at: offset + 4),
                    slsError: read(Int32.self, from: bytes, at: offset + 8)
                )
            )
        }
        return outcomes
    }

    private static func write<Value>(_ value: Value, to bytes: inout [UInt8], at offset: Int) {
        withUnsafeBytes(of: value) { raw in
            for idx in 0 ..< raw.count {
                bytes[offset + idx] = raw[idx]
            }
        }
    }

    private static func read<Value>(_ type: Value.Type, from bytes: [UInt8], at offset: Int) -> Value {
        bytes.withUnsafeBytes { raw in
            raw.loadUnaligned(fromByteOffset: offset, as: type)
        }
    }
}

final class OmniHyprDockClient {
    let socketPath: String
    let retryInterval: TimeInterval

    private var fd: Int32 = -1
    private var lastAttemptTime: TimeInterval = -.infinity
    private(set) var connectedDockPID: Int32?
    private(set) var connectionEpoch: UInt64 = 0

    var isConnected: Bool { fd >= 0 && connectedDockPID != nil }

    static func defaultSocketPath(uid: uid_t = getuid()) -> String {
        "/tmp/omnihypr-dock-\(uid).socket"
    }

    init(
        socketPath: String = OmniHyprDockClient.defaultSocketPath(),
        retryInterval: TimeInterval = 1.0
    ) {
        self.socketPath = socketPath
        self.retryInterval = retryInterval
    }

    deinit {
        if fd >= 0 {
            close(fd)
        }
    }

    func disconnect() {
        if fd >= 0 {
            close(fd)
            fd = -1
        }
        connectedDockPID = nil
        lastAttemptTime = -.infinity
    }

    @discardableResult
    func connectIfNeeded(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        if isConnected { return true }
        if now - lastAttemptTime < retryInterval { return false }
        lastAttemptTime = now

        guard access(socketPath, F_OK) == 0 else { return false }
        guard let opened = openSocket(path: socketPath) else { return false }

        fd = opened
        guard let status = performPing() else {
            close(fd)
            fd = -1
            connectedDockPID = nil
            return false
        }

        connectedDockPID = status.dockPID
        connectionEpoch &+= 1
        return true
    }

    func ping() -> OmniHyprDockStatus? {
        guard isConnected else { return nil }
        guard let status = performPing() else {
            disconnect()
            return nil
        }
        connectedDockPID = status.dockPID
        return status
    }

    func getSublevel(windowId: UInt32) -> OmniHyprDockSubLevelOutcome? {
        guard isConnected else { return nil }
        let update = OmniHyprDockSubLevelUpdate(windowId: windowId, sublevel: 0)
        guard let outcomes = sendWindowRequest(
            opcode: OmniHyprDockWire.opGetSubLevel,
            flags: 0,
            updates: [update]
        ), let first = outcomes.first else {
            disconnect()
            return nil
        }
        return first
    }

    func setSublevels(
        _ updates: [OmniHyprDockSubLevelUpdate],
        persist: Bool = false
    ) -> [UInt32: OmniHyprDockSubLevelOutcome]? {
        guard isConnected else { return nil }
        guard !updates.isEmpty else { return [:] }

        let flags: UInt8 = persist ? OmniHyprDockWire.flagPersist : 0
        var map: [UInt32: OmniHyprDockSubLevelOutcome] = [:]
        map.reserveCapacity(updates.count)

        var start = 0
        while start < updates.count {
            let end = min(start + OmniHyprDockWire.maxBatch, updates.count)
            let chunk = Array(updates[start ..< end])
            let opcode = chunk.count == 1
                ? OmniHyprDockWire.opSetSubLevel
                : OmniHyprDockWire.opSetSubLevelBatch
            guard let outcomes = sendWindowRequest(opcode: opcode, flags: flags, updates: chunk) else {
                disconnect()
                return nil
            }
            for item in outcomes {
                map[item.windowId] = item
            }
            start = end
        }
        return map
    }

    func restoreSessionAndDisconnect() {
        if isConnected {
            let header = OmniHyprDockWire.encodeRequestHeader(
                opcode: OmniHyprDockWire.opRestoreSession,
                flags: 0,
                count: 0
            )
            if writeAll(header) {
                _ = readReplyHeader()
            }
        }
        disconnect()
    }

    private func performPing() -> OmniHyprDockStatus? {
        let header = OmniHyprDockWire.encodeRequestHeader(
            opcode: OmniHyprDockWire.opPing,
            flags: 0,
            count: 0
        )
        guard writeAll(header),
              let reply = readReplyHeader(),
              reply.magic == OmniHyprDockWire.magic,
              reply.version == OmniHyprDockWire.version,
              reply.status == OmniHyprDockWire.statusOK,
              reply.count == 0
        else { return nil }
        return OmniHyprDockStatus(dockPID: reply.dockPID, protocolVersion: reply.version)
    }

    private func sendWindowRequest(
        opcode: UInt8,
        flags: UInt8,
        updates: [OmniHyprDockSubLevelUpdate]
    ) -> [OmniHyprDockSubLevelOutcome]? {
        var payload = OmniHyprDockWire.encodeRequestHeader(
            opcode: opcode,
            flags: flags,
            count: UInt32(updates.count)
        )
        payload.append(contentsOf: OmniHyprDockWire.encodeWindowOps(updates))
        guard writeAll(payload),
              let reply = readReplyHeader(),
              reply.magic == OmniHyprDockWire.magic,
              reply.version == OmniHyprDockWire.version,
              reply.count == UInt32(updates.count)
        else { return nil }

        let resultBytesCount = updates.count * OmniHyprDockWire.windowResultSize
        guard let rawResults = readExact(count: resultBytesCount) else { return nil }
        return OmniHyprDockWire.decodeResults(rawResults, count: updates.count)
    }

    private func openSocket(path: String) -> Int32? {
        let sock = socket(AF_UNIX, SOCK_STREAM, 0)
        guard sock >= 0 else { return nil }

        var one: Int32 = 1
        _ = setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 0, tv_usec: 150_000)
        _ = setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(sock, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8)
        let maxPathLength = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count < maxPathLength else {
            close(sock)
            return nil
        }

        withUnsafeMutableBytes(of: &addr.sun_path) { buffer in
            for idx in 0 ..< pathBytes.count {
                buffer[idx] = pathBytes[idx]
            }
            buffer[pathBytes.count] = 0
        }

        let connectResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                connect(sock, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connectResult == 0 else {
            close(sock)
            return nil
        }
        return sock
    }

    private func readReplyHeader() -> OmniHyprDockWire.ReplyHeader? {
        guard let raw = readExact(count: OmniHyprDockWire.replyHeaderSize) else { return nil }
        return OmniHyprDockWire.decodeReplyHeader(raw)
    }

    private func writeAll(_ bytes: [UInt8]) -> Bool {
        guard fd >= 0 else { return false }
        return bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            var sent = 0
            while sent < raw.count {
                let written = Darwin.send(fd, base.advanced(by: sent), raw.count - sent, 0)
                if written < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if written == 0 { return false }
                sent += written
            }
            return true
        }
    }

    private func readExact(count: Int) -> [UInt8]? {
        guard fd >= 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: count)
        let success = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            var received = 0
            while received < count {
                let got = Darwin.recv(fd, base.advanced(by: received), count - received, 0)
                if got < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if got == 0 { return false }
                received += got
            }
            return true
        }
        return success ? bytes : nil
    }
}
