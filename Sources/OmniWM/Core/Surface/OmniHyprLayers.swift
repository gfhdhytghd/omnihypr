// SPDX-License-Identifier: GPL-2.0-only
// Layer policy and Golden Gate detection adapted from yabai (MIT).
// Copyright (c) 2019 Åsmund Vikane. See Resources/Licenses/yabai-LICENSE.txt.

import AppKit
import CoreGraphics
import Foundation

struct OmniHyprLayerPolicy {
    struct Owner: Hashable {
        let id: UInt32
        let pid: Int32
    }

    static let below = CGWindowLevelForKey(.backstopMenu)
    private(set) var lowered = Set<Owner>()
    private(set) var rejected = Set<Owner>()

    // Only lower normal roots. Leave sheets, popovers, and native levels alone.
    static func targets(_ ordered: [WindowServerInfo], tiles: Set<UInt32>) -> Set<Owner> {
        Set(ordered.compactMap { row in
            guard tiles.contains(row.id), row.level == 0, !row.hasParentWindow,
                  !row.hasModalTag, !row.hasPreventsActivationTag, !row.hasFloatingTag
            else { return nil }
            return Owner(id: row.id, pid: row.pid)
        })
    }

    mutating func resetRejected() {
        rejected.removeAll()
    }

    mutating func apply(
        _ desired: Set<Owner>,
        live: [UInt32: WindowServerInfo],
        read: (UInt32) -> Int32,
        write: (UInt32, Int32) -> Bool
    ) {
        rejected.formIntersection(desired)
        for owner in lowered.subtracting(desired) {
            if live[owner.id]?.pid == owner.pid, read(owner.id) == Self.below {
                guard write(owner.id, 0), read(owner.id) == 0 else { continue }
            }
            lowered.remove(owner)
        }
        for owner in desired.subtracting(rejected) where live[owner.id]?.pid == owner.pid {
            let current = read(owner.id)
            if current == Self.below { continue }
            lowered.remove(owner)
            guard current == 0 else { continue }
            if write(owner.id, Self.below), read(owner.id) == Self.below {
                lowered.insert(owner)
            } else {
                rejected.insert(owner)
            }
        }
    }

    mutating func applyBatch(
        _ desired: Set<Owner>,
        live: [UInt32: WindowServerInfo],
        read: (UInt32) -> Int32,
        writeBatch: ([OmniHyprDockSubLevelUpdate]) -> [UInt32: OmniHyprDockSubLevelOutcome]?
    ) -> Bool {
        rejected.formIntersection(desired)

        var restoreOwners: [Owner] = []
        for owner in lowered.subtracting(desired) {
            if live[owner.id]?.pid == owner.pid, read(owner.id) == Self.below {
                restoreOwners.append(owner)
            } else {
                lowered.remove(owner)
            }
        }

        var lowerOwners: [Owner] = []
        for owner in desired.subtracting(rejected) where live[owner.id]?.pid == owner.pid {
            let current = read(owner.id)
            if current == Self.below { continue }
            lowered.remove(owner)
            guard current == 0 else { continue }
            lowerOwners.append(owner)
        }

        var updates: [OmniHyprDockSubLevelUpdate] = []
        updates.reserveCapacity(restoreOwners.count + lowerOwners.count)
        for owner in restoreOwners {
            updates.append(OmniHyprDockSubLevelUpdate(windowId: owner.id, sublevel: 0))
        }
        for owner in lowerOwners {
            updates.append(OmniHyprDockSubLevelUpdate(windowId: owner.id, sublevel: Self.below))
        }
        guard !updates.isEmpty else { return true }
        guard let outcomes = writeBatch(updates) else { return false }

        for owner in restoreOwners {
            if let outcome = outcomes[owner.id], outcome.succeeded, outcome.sublevel == 0 {
                lowered.remove(owner)
            }
        }
        for owner in lowerOwners {
            if let outcome = outcomes[owner.id], outcome.succeeded, outcome.sublevel == Self.below {
                lowered.insert(owner)
            } else {
                rejected.insert(owner)
            }
        }
        return true
    }
}

struct GoldenGateOverview {
    private var spaces = Set<UInt64>()
    var active: Bool { !spaces.isEmpty }
    mutating func reset() { spaces.removeAll() }

    mutating func update(id: UInt64, created: Bool, type: Int32, name: String?) {
        if !created { spaces.remove(id) }
        else if id != 0, type == 3, name == "SpacesBarWindowController" { spaces.insert(id) }
    }
}

private func omniHyprSpaceEvent(
    _ event: UInt32,
    _ data: UnsafeMutableRawPointer?,
    _ length: Int,
    _: UnsafeMutableRawPointer?,
    _: Int32
) {
    guard let data, length >= MemoryLayout<UInt64>.size else { return }
    let id = data.loadUnaligned(as: UInt64.self)
    DispatchQueue.main.async { OmniHyprLayers.shared.observe(id: id, created: event == 1327) }
}

@MainActor
final class OmniHyprLayers {
    static let shared = OmniHyprLayers()
    typealias ReadLevel = @convention(c) (Int32, UInt32) -> Int32
    typealias WriteLevel = @convention(c) (Int32, UInt32, Int32) -> Int32
    typealias SpaceType = @convention(c) (Int32, UInt64) -> Int32
    typealias SpaceName = @convention(c) (Int32, UInt64) -> Unmanaged<CFString>?

    private let spaceType: SpaceType?
    private let spaceName: SpaceName?
    private var dockObserver: NSObjectProtocol?
    private var overview = GoldenGateOverview()
    private weak var controller: WMController?
    private var registered = false
    private let worker: WindowLayerWorker
    private var tail: Task<Void, Never>?
    private var autoLoadTask: Task<Void, Never>?
    private var serial: UInt64 = 0
    private var generation: UInt64 = 0
    private var loweredIDs = Set<UInt32>()

    var inOverview: Bool { overview.active }

    private init() {
        var resolver = SkyLightSymbolResolver()
        let read = resolver.resolveOptional("SLSGetWindowSubLevel", as: ReadLevel.self)
        let write = resolver.resolveOptional("SLSSetWindowSubLevel", as: WriteLevel.self)
        worker = WindowLayerWorker(read: read, write: write)
        spaceType = resolver.resolveOptional("SLSSpaceGetType", as: SpaceType.self)
        spaceName = resolver.resolveOptional("SLSSpaceCopyName", as: SpaceName.self)
    }

    func start(_ wm: WMController) {
        guard controller !== wm else { return }
        generation &+= 1
        controller = wm
        triggerAutoLoad(delayMs: 0)
        if dockObserver == nil {
            dockObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didLaunchApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      app.bundleIdentifier == "com.apple.dock"
                else { return }
                MainActor.assumeIsolated {
                    self?.handleDockRelaunch()
                }
            }
        }
        guard #available(macOS 27, *), !registered, spaceType != nil, spaceName != nil else { return }
        let sky = SkyLight.shared
        let cid = sky.getMainConnectionID()
        guard sky.notifications.registerConnectionNotifyProc(cid, omniHyprSpaceEvent, 1328, nil) == 0 else { return }
        registered = sky.notifications.registerConnectionNotifyProc(cid, omniHyprSpaceEvent, 1327, nil) == 0
        if !registered { _ = sky.notifications.unregisterConnectionNotifyProc(cid, omniHyprSpaceEvent, 1328) }
    }

    private func handleDockRelaunch() {
        generation &+= 1
        overview.reset()
        controller?.layoutRefreshController.workspaceSwipe.setMissionControlActive(false)
        HyprVFloatingOrder.shared.cancel()
        enqueue { [worker] in await worker.reset() }
        triggerAutoLoad(delayMs: 250)
        if let controller {
            HyprVFloatingOrder.shared.refresh(controller, retry: true)
        }
    }

    private func triggerAutoLoad(delayMs: Int) {
        guard let loaderPath = Bundle.main.executableURL?
            .deletingLastPathComponent()
            .appendingPathComponent("omnihypr-dock-sa").path,
            FileManager.default.isExecutableFile(atPath: loaderPath)
        else { return }
        autoLoadTask?.cancel()
        autoLoadTask = Task.detached(priority: .utility) { [weak self] in
            if delayMs > 0 {
                try? await Task.sleep(for: .milliseconds(delayMs))
            }
            guard !Task.isCancelled else { return }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
            process.arguments = ["-n", loaderPath, "load"]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
                process.waitUntilExit()
            } catch {
                return
            }
            guard !Task.isCancelled, process.terminationStatus == 0 else { return }
            await MainActor.run { [weak self] in
                guard let self, let controller = self.controller else { return }
                self.enqueue { [worker = self.worker] in await worker.reset() }
                HyprVFloatingOrder.shared.refresh(controller, retry: true)
            }
        }
    }

    func observe(id: UInt64, created: Bool) {
        guard registered, let controller else { return }
        let cid = SkyLight.shared.getMainConnectionID()
        let type = created ? spaceType?(cid, id) ?? -1 : -1
        let name = type == 3 ? spaceName?(cid, id)?.takeRetainedValue() as String? : nil
        let previous = inOverview
        overview.update(id: id, created: created, type: type, name: name)
        guard previous != inOverview else { return }
        controller.layoutRefreshController.workspaceSwipe.setMissionControlActive(inOverview)
        if inOverview {
            generation &+= 1
            controller.mouseEventHandler.abortActiveGestureIfNeeded()
            HyprVFloatingOrder.shared.cancel()
        } else {
            HyprVFloatingOrder.shared.refresh(controller, retry: true)
        }
    }

    // Serialize service transitions with outstanding work, including rapid pause/resume.
    // Window snapshots come from the main actor. Verify previous owners before restoring them.
    private func enqueue(_ operation: @escaping @MainActor () async -> Void) {
        let previous = tail
        serial &+= 1
        let ticket = serial
        tail = Task { @MainActor in
            await previous?.value
            await operation()
            if self.serial == ticket { self.tail = nil }
        }
    }

    // Do not make quitting depend indefinitely on a slow window operation.
    func drain() async {
        guard let tail else { return }
        let (events, continuation) = AsyncStream<Void>.makeStream()
        let finished = Task { await tail.value; continuation.finish() }
        let timeout = Task {
            try? await Task.sleep(for: .seconds(1))
            continuation.finish()
        }
        for await _ in events {}
        finished.cancel()
        timeout.cancel()
    }

    func reconcile(_ tiles: Set<UInt32>, info: [UInt32: WindowServerInfo],
                   stopping: Bool = false, completion: @escaping @MainActor () -> Void = {}) {
        let session = generation
        enqueue { [self] in
            guard stopping || (generation == session && !inOverview && controller?.isEnabled == true
                && controller?.layoutRefreshController.workspaceSwipe.hasPresentation == false)
            else { completion(); return }
            let sky = SkyLight.shared
            let missing = loweredIDs.subtracting(info.keys)
            var live = info
            if !missing.isEmpty {
                if let more = sky.queryWindowInfo(windowIds: missing) {
                    live.merge(more) { old, _ in old }
                } else if !stopping {
                    completion()
                    return
                }
            }
            loweredIDs = await worker.run(tiles, live: live, cid: sky.getMainConnectionID(), stopping: stopping)
            completion()
        }
    }

    func stop() {
        guard controller != nil || registered || dockObserver != nil else { return }
        autoLoadTask?.cancel()
        autoLoadTask = nil
        generation &+= 1
        controller?.layoutRefreshController.workspaceSwipe.setMissionControlActive(false)
        if let observer = dockObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            dockObserver = nil
        }
        if registered {
            let sky = SkyLight.shared
            for event: UInt32 in [1327, 1328] {
                _ = sky.notifications.unregisterConnectionNotifyProc(
                    sky.getMainConnectionID(),
                    omniHyprSpaceEvent,
                    event
                )
            }
        }
        registered = false
        controller = nil
        overview = GoldenGateOverview()
        reconcile([], info: [:], stopping: true)
    }
}

// The worker owns all mutable policy state. Only value snapshots cross the UI boundary.
private actor WindowLayerWorker {
    private let dockClient = OmniHyprDockClient()
    private var lastDockEpoch: UInt64 = 0
    private var policy = OmniHyprLayerPolicy()
    private let read: OmniHyprLayers.ReadLevel?
    private let write: OmniHyprLayers.WriteLevel?

    init(read: OmniHyprLayers.ReadLevel?, write: OmniHyprLayers.WriteLevel?) {
        self.read = read
        self.write = write
    }

    func reset() {
        dockClient.disconnect()
        policy.resetRejected()
    }

    func run(_ tiles: Set<UInt32>, live: [UInt32: WindowServerInfo], cid: Int32, stopping: Bool) -> Set<UInt32> {
        apply(tiles, live: live, cid: cid)
        if stopping { dockClient.restoreSessionAndDisconnect() }
        return Set(policy.lowered.map(\.id))
    }

    private func apply(_ tiles: Set<UInt32>, live: [UInt32: WindowServerInfo], cid: Int32) {
        guard let read else { return }
        let desired = OmniHyprLayerPolicy.targets(Array(live.values), tiles: tiles)
        if desired.isEmpty && policy.lowered.isEmpty {
            policy.resetRejected()
            return
        }

        if dockClient.connectIfNeeded() {
            if dockClient.connectionEpoch != lastDockEpoch {
                lastDockEpoch = dockClient.connectionEpoch
                policy.resetRejected()
            }
            let applied = policy.applyBatch(
                desired,
                live: live,
                read: { read(cid, $0) },
                writeBatch: { dockClient.setSublevels($0) }
            )
            if applied { return }
        }

        guard let write else { return }
        policy.apply(desired, live: live, read: { read(cid, $0) }, write: { write(cid, $0, $1) == 0 })
    }
}
