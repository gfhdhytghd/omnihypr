// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 OmniNull — https://github.com/OmniNull/OmniWM

import AppKit
import HyprVInput
import Observation
import OmniWMIPC

struct MonitorSetupPresentationPolicy {
    static func shouldAutomaticallyPresent(
        status: MonitorSetupStatus,
        monitors: [Monitor],
        launchOverlayFinished: Bool
    ) -> Bool {
        status == .notPresented
            && monitors.count >= 2
            && monitors.allSatisfy { $0.frame.width > 1 && $0.frame.height > 1 }
            && launchOverlayFinished
    }
}

@MainActor @Observable
public final class AppBootstrapState {
    var settings: SettingsStore?
    var controller: WMController?
    var updateCoordinator: (any AppUpdateCoordinating)?

    public init() {}

    public var isReady: Bool {
        settings != nil && controller != nil
    }

    public func showSettings() {
        guard let settings, let controller else { return }
        controller.settingsWindowController.show(
            settings: settings,
            controller: controller,
            updateCoordinator: updateCoordinator
        )
    }
}

@MainActor
public final class AppDelegate: NSObject, NSApplicationDelegate {
    public nonisolated(unsafe) weak static var sharedBootstrap: AppBootstrapState?

    override public init() {
        super.init()
    }

    var welcomeWindowController = WelcomeWindowController.shared
    private var hyprVMenuStrip: HyprVMenuStrip?
    private var statusBarController: StatusBarController?
    private var ipcServer: IPCServerLifecycle?
    private var cliManager: AppCLIManager?
    private var updateCoordinator: (any AppUpdateCoordinating)?
    private var runtimeStateStore: RuntimeStateStore?
    private var launchOverlayController: LaunchOverlayController?
    private var settingsConfigNoticeController: SettingsConfigNoticeController?
    private(set) var monitorSetupScreenObserver: NSObjectProtocol?
    private(set) var monitorSetupEvaluationTask: Task<Void, Never>?
    private var launchOverlayFinished = false
    private var launchPermissionsWindowController: LaunchPermissionsWindowController?
    private var didFinishBootstrap = false
    private var terminationPending = false

    public func applicationShouldHandleReopen(_: NSApplication, hasVisibleWindows _: Bool) -> Bool {
        Self.sharedBootstrap?.showSettings()
        return false
    }

    public func applicationDidFinishLaunching(_: Notification) {
        NSApplication.shared.setActivationPolicy(.accessory)
        // Check the signed app itself without launching a second window manager.
        if CommandLine.arguments.contains("--hyprv-preflight") {
            let prompt = CommandLine.arguments.contains("--request-accessibility")
            let trusted = AXIsProcessTrustedWithOptions([axTrustedCheckOptionPrompt: prompt] as CFDictionary)
            let capture = CGPreflightScreenCaptureAccess() ||
                (CommandLine.arguments.contains("--request-screen-capture") && CGRequestScreenCaptureAccess())
            print("accessibility=\(trusted) screenCapture=\(capture)")
            exit(trusted ? 0 : 1)
        }
        _ = OmniWMBuildInfo.executableSHA256
        bootstrapApplication()
    }

    public func applicationWillTerminate(_: Notification) {
        settingsConfigNoticeController = nil
        if HyprVEnabled() {
            HyprVFloatingOrder.shared.stop()
            OmniHyprLayers.shared.stop()
        }
        hyprVMenuStrip?.stop()
        statusBarController?.cleanup()
        if let controller = AppDelegate.sharedBootstrap?.controller {
            controller.stopConfigScript()
            if !terminationPending { controller.serviceLifecycleManager.stop() }
            controller.workspaceManager.flushPersistedWindowRestoreCatalogNow()
        }
        AppDelegate.sharedBootstrap?.settings?.flushNow()
        stopMonitorSetupPresentationObservation()
        stopIPCServer()
        runtimeStateStore?.flushNow()
    }

    func bootstrapApplication() {
        let checker = LaunchConflictChecker()
        LaunchConflictGate.run(
            scan: checker.scan,
            present: { reason in
                self.presentLaunchConflictAlert(reason: reason, rescan: checker.scan)
            },
            onClear: beginPermissionGate,
            onQuit: { NSApplication.shared.terminate(nil) }
        )
    }

    private func beginPermissionGate() {
        guard !didFinishBootstrap, launchPermissionsWindowController == nil else { return }

        let runtimeState = RuntimeStateStore(directory: OmniWMStoragePaths.live.stateDirectory)
        runtimeStateStore = runtimeState
        InactiveWindowDimmer.recover(runtimeState)
        let windowController = LaunchPermissionsWindowController(runtimeState: runtimeState)
        guard windowController.needsPrompt else {
            finishBootstrap(runtimeState: runtimeState)
            return
        }

        launchPermissionsWindowController = windowController
        NSApplication.shared.setActivationPolicy(.regular)
        windowController.show(
            onStart: { [weak self] in
                self?.endPermissionGate()
                self?.finishBootstrap(runtimeState: runtimeState)
            },
            onQuit: { [weak self] in
                self?.endPermissionGate()
                NSApplication.shared.terminate(nil)
            }
        )
    }

    private func endPermissionGate() {
        launchPermissionsWindowController = nil
        NSApplication.shared.setActivationPolicy(.accessory)
    }

    func finishBootstrap(runtimeState: RuntimeStateStore) {
        guard !didFinishBootstrap else { return }
        didFinishBootstrap = true

        let storagePaths = OmniWMStoragePaths.live

        let settings = TOMLImportLaunch.loadSettings(
            configDirectory: storagePaths.configDirectory,
            runtimeState: runtimeState
        )
        let menuBarHold = MenuBarAutohideHold(runtimeState: runtimeState)
        let hiddenBarController = HiddenBarController.live(
            settings: settings,
            menuBarHold: menuBarHold,
            stateDirectory: storagePaths.stateDirectory
        )
        let controller = WMController(
            settings: settings,
            hiddenBarController: hiddenBarController,
            clipboardHistoryDirectory: storagePaths.stateDirectory
        )
        controller.workspaceBarManager.menuBarHold = menuBarHold
        controller.workspaceBarManager.installNativeObservers()
        controller.applyPersistedSettings(settings)
        controller.surfaceReconciler.replayInactiveDimmingRecords()
        controller.shellAppCatalog.startObserving()
        startSystemPreferenceObservation(controller)
        let cliManager = AppCLIManager()
        let updateCoordinator = UpdateCoordinator(settings: settings, runtimeState: runtimeState)
        self.cliManager = cliManager
        self.updateCoordinator = updateCoordinator

        AppDelegate.sharedBootstrap?.settings = settings
        AppDelegate.sharedBootstrap?.controller = controller
        AppDelegate.sharedBootstrap?.updateCoordinator = updateCoordinator

        HyprVSetPanelHandler { pid in
            MainActor.assumeIsolated {
                guard let wm = AppDelegate.sharedBootstrap?.controller,
                      wm.automationRefusal == nil, !wm.isSystemModalFocusActive,
                      let monitor = wm.monitorForInteraction(),
                      let destination = wm.workspaceManager.activeWorkspaceOrFirst(on: monitor.id)
                else { return false }
                let panels = wm.workspaceManager.entries(forPid: pid).filter {
                    $0.mode == .floating && $0.target.hostedMetadata?.role.parent == nil
                }
                guard panels.count == 1, let panel = panels.first,
                      panel.workspaceId != destination.id else { return false }
                let source = panel.workspaceId
                wm.reassignManagedWindow(panel.token, to: destination.id)
                wm.layoutRefreshController.requestImmediateRelayout(
                    reason: .workspaceTransition, affectedWorkspaceIds: [source, destination.id]
                )
                return true
            }
        }
        HyprVStart { window, phase, x, y, resize in
            MainActor.assumeIsolated {
                guard let wm = AppDelegate.sharedBootstrap?.controller else { return -1 }
                if phase == 10 {
                    if wm.mouseEventHandler.tapInputs.gesturePhase != .idle {
                        wm.mouseEventHandler.abortActiveGestureIfNeeded()
                    }
                    wm.layoutRefreshController.workspaceSwipe.cancelAll(reason: "mission-control")
                    return 1
                }
                if phase >= 6 {
                    HyprVSwipeMove.shared.handle(wm, phase: phase, x: x, y: y)
                    return 1
                }
                let input = wm.mouseEventHandler
                let point = CGPoint(x: x, y: (NSScreen.screens.first?.frame.maxY ?? 0) - y)
                if (2 ... 4).contains(phase) {
                    guard input.state.gestureOwnsWindowInteraction else { return -1 }
                    if phase == 4 || wm.automationRefusal != nil {
                        input.cancelActiveMouseInteraction()
                    } else if input.state.isMoving {
                        input.updateActiveMove(at: point)
                        if phase == 3 { input.completeActiveMove(at: point) }
                    } else if input.state.isResizing {
                        input.updateManagedResize(at: point)
                        if phase == 3 { input.completeActiveResize() }
                    }
                    return 1
                }
                guard wm.automationRefusal == nil, !wm.isSystemModalFocusActive else { return -1 }
                let targetID = Int(window)
                guard let entry = wm.workspaceManager.entry(forWindowId: targetID),
                      wm.isManagedWindowDisplayable(entry), entry.target.hostedMetadata?.role.parent == nil else { return -1 }
                guard entry.mode == .tiling else {
                    if let element = entry.axRef?.element {
                        HyprVSetDragElement(Unmanaged.passUnretained(element).toOpaque())
                    }
                    return 0
                }
                if phase == 0 {
                    if !resize, wm.workspaceManager.activeLayoutKind(for: entry.workspaceId) == .niri,
                       let engine = wm.niriEngine, let node = engine.findNode(for: entry.token, in: entry.workspaceId),
                       input.stackedHeightEdge(window: node, engine: engine, wsId: entry.workspaceId, at: point) != nil {
                        return 2
                    }
                    return 1
                }
                guard !input.state.isMoving, !input.state.isResizing else { return -1 }
                let ws = entry.workspaceId
                let began: Bool
                if wm.workspaceManager.activeLayoutKind(for: ws) == .dwindle {
                    guard let engine = wm.dwindleEngine else { return -1 }
                    began = resize
                        ? input.beginDwindleResize(token: entry.token, engine: engine, wsId: ws, at: point,
                                                  edgePolicy: .nearestMovable, source: .trackpadGesture)
                        : input.beginDwindleGestureMove(token: entry.token, engine: engine, wsId: ws, at: point)
                } else {
                    guard let engine = wm.niriEngine, let node = engine.findNode(for: entry.token, in: ws)
                    else { return -1 }
                    if phase == 5 {
                        guard let edge = input.stackedHeightEdge(window: node, engine: engine, wsId: ws, at: point) else { return -1 }
                        return input.beginNiriResize(window: node, engine: engine, wsId: ws, at: point,
                            source: .trackpadGesture, sharedEdge: edge) ? 1 : -1
                    }
                    began = resize
                        ? input.beginNiriResize(window: node, engine: engine, wsId: ws, at: point, source: .trackpadGesture)
                        : input.beginNiriGestureMove(window: node, engine: engine, wsId: ws, at: point, usesPointerDropZones: true)
                }
                return began ? 1 : -1
            }
        }

        FatalCapture.install(controllerProvider: { AppDelegate.sharedBootstrap?.controller })
        controller.pendingCrashReport = FatalCapture.consumePending()

        statusBarController = StatusBarController(
            settings: settings,
            controller: controller,
            hiddenBarController: hiddenBarController,
            cliManager: cliManager,
            updateCoordinator: updateCoordinator
        )
        controller.statusBarController = statusBarController
        settingsConfigNoticeController = SettingsConfigNoticeController(
            settings: settings,
            ownedWindowRegistry: controller.ownedWindowRegistry
        )
        observeSettings(settings, controller: controller)
        statusBarController?.setup()
        if HyprVEnabled() { hyprVMenuStrip = HyprVMenuStrip(controller: controller) }
        if HyprVEnabled() {
            if controller.hasStartedServices {
                OmniHyprLayers.shared.start(controller)
                HyprVFloatingOrder.shared.start(controller)
            }
            HyprVUpgrade.resume(controller)
        }
        startIPC(settings: settings, controller: controller)
        updateCoordinator.startAutomaticChecks(alongside: controller.checkCommunityUpdates(runtimeState:))

        beginLaunchPresentation(runtimeState: runtimeState, controller: controller)
    }

    private func startIPC(settings: SettingsStore, controller: WMController) {
        do {
            try setIPCEnabled(settings.ipcEnabled, controller: controller)
        } catch {
            presentInfoAlert(
                title: "IPC Failed to Start",
                message: error.localizedDescription
            )
            settings.recordFailedIPCStart()
        }
    }

    private func observeSettings(_ settings: SettingsStore, controller: WMController) {
        controller.commandHandler.openWelcome = { [weak self, weak controller] in
            if let controller { self?.presentWelcome(settings: settings, controller: controller, reason: .reopened) }
        }
        let configDirectory = settings.settingsFileURL.deletingLastPathComponent()
        ConfigAuthoringFiles.install(in: configDirectory)
        controller.startConfigScript(at: configDirectory.appendingPathComponent(ConfigScriptController.fileName))
        settings.onIPCEnabledChanged = { [weak self, weak controller] isEnabled in
            guard let self, let controller else { return }
            do {
                try self.setIPCEnabled(isEnabled, controller: controller)
            } catch {
                self.presentInfoAlert(
                    title: "IPC Failed to Start",
                    message: error.localizedDescription
                )
                if isEnabled {
                    settings.recordFailedIPCStart()
                }
            }
        }
        settings.onExternalSettingsReloaded = { [weak controller] in
            guard let controller else { return }
            controller.applyPersistedSettings(settings)
            controller.shellAppCatalog.requestRefresh()
        }
        controller.observeConfirmedSettingsEdits()
        observeConfigNotices(settings, controller: controller)
    }

    func startIPCServer(controller: WMController) throws {
        if ipcServer != nil {
            stopIPCServer()
        }
        let server = IPCServer(controller: controller)
        try server.start()
        ipcServer = server
    }

    func setIPCEnabled(_ enabled: Bool, controller: WMController) throws {
        if enabled {
            try startIPCServer(controller: controller)
        } else {
            stopIPCServer()
        }
    }

    private func stopIPCServer() {
        ipcServer?.stop()
        ipcServer = nil
    }

    func startMonitorSetupPresentationObservation() {
        guard monitorSetupScreenObserver == nil else { return }
        monitorSetupScreenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.scheduleMonitorSetupEvaluation()
            }
        }
    }

    func scheduleMonitorSetupEvaluation() {
        guard launchOverlayFinished, monitorSetupScreenObserver != nil,
              !welcomeWindowController.isVisible else { return }
        monitorSetupEvaluationTask?.cancel()
        monitorSetupEvaluationTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            self?.evaluateMonitorSetupPresentation()
        }
    }

    func evaluateMonitorSetupPresentation(monitors: [Monitor] = Monitor.current()) {
        guard let bootstrap = AppDelegate.sharedBootstrap,
              let settings = bootstrap.settings,
              let controller = bootstrap.controller
        else { return }
        let shouldPresent = MonitorSetupPresentationPolicy.shouldAutomaticallyPresent(
            status: settings.monitorSetupStatus,
            monitors: monitors,
            launchOverlayFinished: launchOverlayFinished
        )
        guard shouldPresent, !welcomeWindowController.isVisible else {
            if settings.monitorSetupStatus != .notPresented {
                stopMonitorSetupPresentationObservation()
            }
            return
        }

        settings.monitorSetupStatus = .dismissed
        stopMonitorSetupPresentationObservation()
        SettingsWindowController.shared.show(
            settings: settings,
            controller: controller,
            updateCoordinator: bootstrap.updateCoordinator,
            presentMonitorSetup: true
        )
    }

    func stopMonitorSetupPresentationObservation() {
        monitorSetupEvaluationTask?.cancel()
        monitorSetupEvaluationTask = nil
        if let monitorSetupScreenObserver {
            NotificationCenter.default.removeObserver(monitorSetupScreenObserver)
            self.monitorSetupScreenObserver = nil
        }
    }

    private func presentLaunchConflictAlert(
        reason: LaunchConflictBlockReason,
        rescan: @escaping @MainActor () -> LaunchConflictCheckResult
    ) -> LaunchConflictGateAction {
        let previousApplication = NSWorkspace.shared.frontmostApplication.flatMap { application in
            application.processIdentifier == getpid() ? nil : application
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        switch reason {
        case let .conflicts(conflicts):
            alert.messageText = "Conflicting Window Managers Detected"
            let conflictList = conflicts.map { "• \($0.displayName)" }.joined(separator: "\n")
            alert.informativeText = "OmniWM has not started. Quit these window managers or stop their background services. OmniWM continues automatically once they are gone, or click Check Again:\n\n\(conflictList)"
        case let .unidentifiedProcess(pid):
            alert.messageText = "Couldn’t Identify a Running Process"
            alert.informativeText = "OmniWM has not started because it could not identify process \(pid) (see `ps -p \(pid)`). It retries every second; click Check Again to retry now, or quit OmniWM."
        case .scanUnavailable:
            alert.messageText = "Couldn’t Check Running Processes"
            alert.informativeText = "OmniWM has not started because it could not safely inspect every running process. It retries every second; click Check Again to retry now, or quit OmniWM."
        }
        alert.addButton(withTitle: "Check Again")
        alert.addButton(withTitle: "Quit OmniWM")
        alert.buttons.last?.keyEquivalent = "\u{1b}"
        NSApplication.shared.activate(ignoringOtherApps: true)
        let autoRecheck = LaunchConflictAutoRecheck(scan: rescan) {
            NSApplication.shared.abortModal()
        }
        autoRecheck.start()
        let response = alert.runModal()
        autoRecheck.stop()
        let action: LaunchConflictGateAction = response == .alertSecondButtonReturn ? .quit : .checkAgain
        if action == .checkAgain {
            NSApplication.shared.deactivate()
            if let previousApplication, !previousApplication.isTerminated {
                previousApplication.activate(options: [])
            }
        }
        return action
    }

    private func confirmQuitWithoutSavingClipboardHistory(_ error: Error) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Clipboard History Could Not Be Saved"
        alert.informativeText = "\(error.localizedDescription)\n\nQuit anyway? Unsaved clipboard history will be lost."
        alert.addButton(withTitle: "Keep OmniWM Open")
        alert.addButton(withTitle: "Quit Without Saving")
        NSApplication.shared.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertSecondButtonReturn
    }
}

extension AppDelegate {
    private func presentInfoAlert(title: String, message: String) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        NSApplication.shared.activate(ignoringOtherApps: true)
        _ = alert.runModal()
    }

    private func beginLaunchPresentation(runtimeState: RuntimeStateStore, controller: WMController) {
        startMonitorSetupPresentationObservation()
        let overlay = LaunchOverlayController()
        launchOverlayController = overlay
        overlay.play(
            runtimeState: runtimeState,
            animationsEnabled: controller.motionPolicy.animationsEnabled
        ) { [weak self] in
            guard let self else { return }
            launchOverlayController = nil
            launchOverlayDidFinish(runtimeState: runtimeState, controller: controller)
        }
    }

    private func observeConfigNotices(_ settings: SettingsStore, controller: WMController) {
        settings.onConfigNoticeChanged = { [weak self, weak controller] in
            controller?.refreshDiagnosticsIssues()
            self?.refreshConfigNotice()
        }
        settings.onConfigScriptNoticeChanged = { [weak self] in self?.refreshConfigNotice() }
    }

    private func refreshConfigNotice() {
        guard launchOverlayFinished else { return }
        settingsConfigNoticeController?.refresh()
    }

    func launchOverlayDidFinish(runtimeState: RuntimeStateStore, controller: WMController) {
        launchOverlayFinished = true
        settingsConfigNoticeController?.refresh()
        presentWelcomeIfNeeded(runtimeState: runtimeState, controller: controller)
    }

    private func presentWelcomeIfNeeded(runtimeState: RuntimeStateStore, controller: WMController) {
        guard !runtimeState.welcomePresented else {
            scheduleMonitorSetupEvaluation()
            return
        }
        presentWelcome(settings: controller.settings, controller: controller, reason: .firstRun)
        runtimeState.welcomePresented = true
    }

    func presentWelcome(settings: SettingsStore, controller: WMController, reason: WelcomeReason) {
        monitorSetupEvaluationTask?.cancel()
        monitorSetupEvaluationTask = nil
        welcomeWindowController.show(settings: settings, controller: controller, reason: reason) { [weak self] in
            self?.scheduleMonitorSetupEvaluation()
        }
    }

    private func startSystemPreferenceObservation(_ controller: WMController) {
        controller.motionPolicy.systemReducesMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        _ = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { [weak controller] _ in
            Task { @MainActor [weak controller] in
                controller?.motionPolicy.systemReducesMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            }
        }
        for name in [
            Notification.Name("NSWorkspaceIconAppearanceConfigurationDidChangeNotification"),
            Notification.Name("NSWorkspaceMenuBarAppearanceDidChangeNotification")
        ] {
            _ = NSWorkspace.shared.notificationCenter.addObserver(
                forName: name, object: nil, queue: .main
            ) { [weak controller] _ in
                Task { @MainActor [weak controller] in
                    guard let controller else { return }
                    LauncherIconStore.shared.clear()
                    controller.workspaceBarManager.refreshShellIcons()
                }
            }
        }
    }

    public func applicationShouldTerminate(_ application: NSApplication) -> NSApplication.TerminateReply {
        guard let controller = AppDelegate.sharedBootstrap?.controller else { return .terminateNow }
        return deferTermination(
            stop: { completion in
                Task { @MainActor in
                    guard await self.prepareShellForQuit(
                        controller: controller,
                        confirmDiscard: self.confirmQuitWithoutSavingClipboardHistory
                    ) else {
                        self.terminationPending = false
                        application.reply(toApplicationShouldTerminate: false)
                        return
                    }
                    CommunityWindowController.shared.cancelRecipeConfirmation()
                    if HyprVEnabled() { HyprVUpgrade.prepare(controller) }
                    await controller.stopConfigScriptForQuit()
                    controller.serviceLifecycleManager.stopRestoringWindows(forQuit: true) {
                        Task { @MainActor in
                            if HyprVEnabled() { await OmniHyprLayers.shared.drain() }
                            completion()
                        }
                    }
                }
            },
            reply: {
                controller.workspaceManager.flushPersistedWindowRestoreCatalogNow()
                application.reply(toApplicationShouldTerminate: true)
            }
        )
    }

    func deferTermination(
        stop: @escaping (@escaping @MainActor @Sendable () -> Void) -> Void,
        reply: @escaping @MainActor @Sendable () -> Void
    ) -> NSApplication.TerminateReply {
        guard !terminationPending else { return .terminateLater }
        terminationPending = true
        Task { @MainActor in stop(reply) }
        return .terminateLater
    }
}
