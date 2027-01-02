import AppKit
import ChromeMCPAllowCore
import CoreGraphics
import Foundation
import ServiceManagement
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private let popoverModel = MenuBarPopoverModel()
    private var globalClickMonitor: Any?
    private var localKeyMonitor: Any?
    private let policyStore = PolicyStore()
    private let log = AppLog()
    private var instanceLock: SingleInstanceLock?
    private var policyFileWatcher: PolicyFileWatcher?
    private var sheetObserver: ChromeSheetObserver?
    private var watcher: ChromeWatcher!
    private var workspaceObservers: [NSObjectProtocol] = []
    private var distributedObservers: [NSObjectProtocol] = []

    private var status: ChromeWatcher.Status = .stopped
    private var chromeHealth: ChromeHealth = .chromeNotRunning
    private var activeDebugTargets: [DebugTarget] = []
    private var policyLoadError: String?
    private var lastTrusted = false
    private var permissionTimer: Timer?
    private var permissionTimerInterval: TimeInterval = 0
    private var autoAllowFlashTimer: Timer?
    private var isFlashingAutoAllow = false

    private var recentActivities: [WatcherActivity] = []
    private let maxRecentActivities = 10

    private let requestPanel = RequestPanelController()

    // MARK: - Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        let lock = SingleInstanceLock(policyURL: policyStore.policyURL)
        if !lock.acquire() {
            log.log("event=duplicate_instance_exit pid=\(getpid()) policy=\(policyStore.policyURL.path)")
            NSApp.terminate(nil)
            return
        }
        instanceLock = lock

        setupStatusItem()

        do {
            try policyStore.load()
            policyLoadError = nil
        } catch {
            policyLoadError = error.localizedDescription
            log.log("event=policy_load_failed path=\(policyStore.policyURL.path) error=\(error.localizedDescription)")
        }
        syncPopoverModel()
        log.log(
            "event=app_started pid=\(getpid()) policy=\(policyStore.policyURL.path) log=\(log.fileURL.path)")

        let controller = ChromeAccessibilityController()
        let connections = LibprocConnectionLister()
        watcher = ChromeWatcher(
            controller: controller,
            connections: connections,
            policy: policyStore,
            log: log,
            askUser: { [weak self] request, completion in
                self?.presentRequestPanel(for: request, completion: completion)
            },
            dismissUserAlert: { [weak self] in
                self?.dismissActivePanel()
            }
        )
        watcher.onStatusChange = { [weak self] newStatus in
            self?.status = newStatus
            self?.updateStatusItem()
        }
        watcher.onChromeHealthChange = { [weak self] newHealth in
            self?.chromeHealth = newHealth
            self?.updateStatusItem()
        }
        watcher.onActiveTargetsChange = { [weak self] newTargets in
            self?.activeDebugTargets = newTargets
            self?.updateStatusItem()
        }
        watcher.onActivity = { [weak self] activity in
            self?.recordActivity(activity)
        }

        sheetObserver = ChromeSheetObserver { [weak self] in
            self?.watcher?.nudge()
        }

        setupWorkspaceObservers()
        setupPolicyFileWatcher()

        lastTrusted = Permission.hasAccessibility
        watcher.setAccessibilityTrusted(lastTrusted)
        syncInitialEnvironmentState()
        syncChromeRunningState()
        watcher.start()
        if !lastTrusted {
            Permission.requestAccessibility()
        }

        schedulePermissionTimer(trusted: lastTrusted)
    }

    func applicationWillTerminate(_ notification: Notification) {
        stopPopoverEventMonitors()
        permissionTimer?.invalidate()
        permissionTimer = nil
        autoAllowFlashTimer?.invalidate()
        autoAllowFlashTimer = nil
        sheetObserver?.detach()
        sheetObserver = nil
        policyFileWatcher?.stop()
        policyFileWatcher = nil
        for token in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(token)
        }
        workspaceObservers.removeAll()
        for token in distributedObservers {
            DistributedNotificationCenter.default().removeObserver(token)
        }
        distributedObservers.removeAll()
        watcher?.stop()
        instanceLock?.release()
    }

    // MARK: - Workspace, Policy & Permission monitoring

    private func setupWorkspaceObservers() {
        let nc = NSWorkspace.shared.notificationCenter
        let launchToken = nc.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                ChromeChannel.isSupported(bundleIdentifier: app.bundleIdentifier)
            else { return }
            self?.syncChromeRunningState()
            self?.watcher?.nudge()
        }
        let termToken = nc.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                ChromeChannel.isSupported(bundleIdentifier: app.bundleIdentifier)
            else { return }
            self?.syncChromeRunningState()
            self?.watcher?.nudge()
        }
        let willSleepToken = nc.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.watcher?.setSystemSleeping(true)
        }
        let didWakeToken = nc.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleSystemWake()
        }
        let screensSleepToken = nc.addObserver(
            forName: NSWorkspace.screensDidSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.watcher?.setDisplayAsleep(true)
        }
        let screensWakeToken = nc.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleDisplayWake()
        }
        let sessionResignToken = nc.addObserver(
            forName: NSWorkspace.sessionDidResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.watcher?.setScreenLocked(true)
        }
        let sessionBecomeToken = nc.addObserver(
            forName: NSWorkspace.sessionDidBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleScreenUnlock()
        }
        workspaceObservers = [
            launchToken,
            termToken,
            willSleepToken,
            didWakeToken,
            screensSleepToken,
            screensWakeToken,
            sessionResignToken,
            sessionBecomeToken,
        ]

        let dnc = DistributedNotificationCenter.default()
        let lockToken = dnc.addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.watcher?.setScreenLocked(true)
        }
        let unlockToken = dnc.addObserver(
            forName: Notification.Name("com.apple.screenIsUnlocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleScreenUnlock()
        }
        distributedObservers = [lockToken, unlockToken]
    }

    private func syncInitialEnvironmentState() {
        watcher?.setDisplayAsleep(Self.currentDisplaySleepState() ?? false)
        watcher?.setScreenLocked(Self.isScreenCurrentlyLocked())
    }

    private func handleSystemWake() {
        watcher?.setSystemSleeping(false)
        if let displayAsleep = Self.currentDisplaySleepState() {
            watcher?.setDisplayAsleep(displayAsleep)
        }
        watcher?.setScreenLocked(Self.isScreenCurrentlyLocked())
        syncChromeRunningState()
        watcher?.nudge()
    }

    private func handleDisplayWake() {
        watcher?.setDisplayAsleep(false)
        watcher?.setScreenLocked(Self.isScreenCurrentlyLocked())
        syncChromeRunningState()
        watcher?.nudge()
    }

    private func handleScreenUnlock() {
        watcher?.setScreenLocked(false)
        watcher?.setSystemSleeping(false)
        watcher?.setDisplayAsleep(Self.currentDisplaySleepState() ?? false)
        syncChromeRunningState()
        watcher?.nudge()
    }

    private static func currentDisplaySleepState() -> Bool? {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else {
            return nil
        }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &displays, &count) == .success, count > 0 else {
            return nil
        }
        return displays.prefix(Int(count)).allSatisfy { CGDisplayIsAsleep($0) != 0 }
    }

    private static func isScreenCurrentlyLocked() -> Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else {
            return false
        }
        if let onConsole = session[kCGSessionOnConsoleKey as String] as? NSNumber, !onConsole.boolValue {
            return true
        }
        if let locked = session["CGSSessionScreenIsLocked"] as? Bool {
            return locked
        }
        if let lockedNum = session["CGSSessionScreenIsLocked"] as? NSNumber {
            return lockedNum.boolValue
        }
        return false
    }

    private func syncChromeRunningState() {
        let runningChrome = ChromeAccessibilityController.runningChromeApplications()
        let isRunning = !runningChrome.isEmpty
        watcher?.setChromeRunning(isRunning)
        if lastTrusted {
            sheetObserver?.sync(pids: runningChrome.map(\.processIdentifier))
        } else {
            sheetObserver?.detach()
        }
    }

    private func setupPolicyFileWatcher() {
        let fileWatcher = PolicyFileWatcher(policyURL: policyStore.policyURL) { [weak self] in
            self?.reloadPolicyFromDisk(source: "auto")
        }
        fileWatcher.start()
        policyFileWatcher = fileWatcher
    }

    private func schedulePermissionTimer(trusted: Bool) {
        // Poll every 1s while waiting for the user to grant permission, then relax to 4s with
        // generous tolerance once trusted so the main run loop stays quiet.
        let interval: TimeInterval = trusted ? 4.0 : 1.0
        guard abs(permissionTimerInterval - interval) > 0.01 else { return }
        permissionTimer?.invalidate()
        permissionTimerInterval = interval
        let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            self?.checkPermission()
        }
        timer.tolerance = trusted ? 1.0 : 0.2
        permissionTimer = timer
    }

    private func checkPermission() {
        let trusted = Permission.hasAccessibility
        guard trusted != lastTrusted else { return }
        lastTrusted = trusted
        log.log("event=permission_changed trusted=\(trusted)")
        watcher.setAccessibilityTrusted(trusted)
        syncChromeRunningState()
        schedulePermissionTimer(trusted: trusted)
    }

    // MARK: - Recent activity & feedback

    private func recordActivity(_ activity: WatcherActivity) {
        recentActivities.insert(activity, at: 0)
        if recentActivities.count > maxRecentActivities {
            recentActivities.removeLast(recentActivities.count - maxRecentActivities)
        }
        if activity.kind == .alwaysAllowed {
            policyFileWatcher?.noteInternalChange()
        }
        if activity.kind == .autoAllowed {
            flashAutoAllowIcon()
        }
        syncPopoverModel()
    }

    private func flashAutoAllowIcon() {
        autoAllowFlashTimer?.invalidate()
        isFlashingAutoAllow = true
        updateStatusItem()
        autoAllowFlashTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: false) { [weak self] _ in
            self?.isFlashingAutoAllow = false
            self?.updateStatusItem()
        }
    }

    private static let statusSymbolConfiguration = NSImage.SymbolConfiguration(
        pointSize: 16,
        weight: .medium
    )

    // MARK: - Menu bar & Popover

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(togglePopover(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        popoverModel.isRunningFromAppBundle = isRunningFromAppBundle
        popoverModel.onRemoveRule = { [weak self] rule in
            self?.removeRule(rule)
        }
        popoverModel.onUndoRemoveRule = { [weak self] rule in
            self?.undoRemoveRule(rule)
        }
        popoverModel.onClearActivity = { [weak self] in
            self?.clearRecentActivity()
        }
        popoverModel.onToggleLaunchAtLogin = { [weak self] in
            self?.toggleLaunchAtLogin()
        }
        popoverModel.onOpenPolicyFile = { [weak self] in
            self?.closePopover()
            self?.openPolicyFile()
        }
        popoverModel.onOpenLogFile = { [weak self] in
            self?.closePopover()
            self?.openLogFile()
        }
        popoverModel.onGrantAccessibility = { [weak self] in
            self?.closePopover()
            self?.grantAccessibility()
        }
        popoverModel.onQuit = {
            NSApp.terminate(nil)
        }

        let hostingController = NSHostingController(rootView: MenuBarPopoverView(model: popoverModel))
        hostingController.sizingOptions = [.preferredContentSize]

        let popover = NSPopover()
        popover.contentViewController = hostingController
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
        self.popover = popover

        updateStatusItem()
    }

    private func syncPopoverModel() {
        popoverModel.status = status
        popoverModel.chromeHealth = chromeHealth
        popoverModel.activeDebugTargets = activeDebugTargets
        popoverModel.policyLoadError = policyLoadError
        popoverModel.rules = policyStore.rules
        popoverModel.recentActivities = recentActivities
        popoverModel.isRunningFromAppBundle = isRunningFromAppBundle
        if isRunningFromAppBundle {
            popoverModel.launchAtLoginEnabled = SMAppService.mainApp.status == .enabled
        }
    }

    @objc private func togglePopover(_ sender: AnyObject?) {
        if popover.isShown {
            closePopover()
        } else {
            openPopover()
        }
    }

    private func openPopover() {
        guard let button = statusItem.button else { return }
        syncPopoverModel()
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
        button.highlight(true)
        startPopoverEventMonitors()
    }

    private func closePopover() {
        guard popover.isShown else { return }
        popover.performClose(nil)
    }

    func popoverDidClose(_ notification: Notification) {
        stopPopoverEventMonitors()
        statusItem?.button?.highlight(false)
        popoverModel.clearUndoBanner()
    }

    private func startPopoverEventMonitors() {
        stopPopoverEventMonitors()
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] _ in
            self?.closePopover()
        }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.popover.isShown else { return event }
            if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                event.charactersIgnoringModifiers?.lowercased() == "q"
            {
                NSApp.terminate(nil)
                return nil
            }
            if event.keyCode == 53 {  // Escape
                self.closePopover()
                return nil
            }
            return event
        }
    }

    private func stopPopoverEventMonitors() {
        if let monitor = globalClickMonitor {
            NSEvent.removeMonitor(monitor)
            globalClickMonitor = nil
        }
        if let monitor = localKeyMonitor {
            NSEvent.removeMonitor(monitor)
            localKeyMonitor = nil
        }
    }

    private func updateStatusItem() {
        let symbolName: String
        if policyLoadError != nil {
            symbolName = "exclamationmark.triangle"
        } else {
            switch status {
            case .needsAccessibilityPermission:
                symbolName = "exclamationmark.triangle"
            case .paused:
                symbolName = "pause.circle"
            case .stopped:
                symbolName = "shield.slash"
            case .watching:
                switch chromeHealth {
                case .chromeNotRunning:
                    symbolName = "shield"
                case .debugPortInactive:
                    symbolName = "exclamationmark.shield"
                case .watching:
                    symbolName = isFlashingAutoAllow ? "checkmark.shield.fill" : "checkmark.shield"
                }
            }
        }
        let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "Chrome MCP Allow")?
            .withSymbolConfiguration(Self.statusSymbolConfiguration)
        image?.isTemplate = true
        statusItem?.button?.image = image
        statusItem?.button?.toolTip = "Chrome MCP Allow — \(statusTooltip())"
        syncPopoverModel()
    }

    private func statusTitle() -> String {
        switch status {
        case .needsAccessibilityPermission:
            return "Accessibility permission required"
        case .paused:
            return "Paused"
        case .stopped:
            return "Not watching"
        case .watching:
            switch chromeHealth {
            case .chromeNotRunning:
                return "Waiting for Google Chrome"
            case .debugPortInactive:
                return "Chrome remote debugging inactive"
            case .watching:
                if activeDebugTargets.count == 1, let target = activeDebugTargets.first {
                    return "Watching \(target.displayName) (127.0.0.1:\(target.port))"
                }
                if activeDebugTargets.count > 1 {
                    return "Watching \(activeDebugTargets.count) Chrome instances"
                }
                return "Watching Chrome"
            }
        }
    }

    private func statusTooltip() -> String {
        if status == .watching, chromeHealth == .watching, activeDebugTargets.count > 1 {
            let summary = activeDebugTargets
                .map { "\($0.displayName) (:\($0.port))" }
                .joined(separator: ", ")
            return "Watching \(summary)"
        }
        return statusTitle()
    }

    private var isRunningFromAppBundle: Bool {
        Bundle.main.bundlePath.hasSuffix(".app")
    }

    // MARK: - Actions

    private func grantAccessibility() {
        Permission.openAccessibilitySettings()
    }

    private func removeRule(_ rule: AllowRule) {
        do {
            try policyStore.remove(rule)
            policyFileWatcher?.noteInternalChange()
            log.log("event=rule_removed rule=\(rule.key)")
            popoverModel.recordRemovedRule(rule)
            syncPopoverModel()
        } catch {
            log.log("event=rule_remove_failed rule=\(rule.key) error=\(error.localizedDescription)")
            presentErrorAlert(title: "Could Not Remove Rule", message: error.localizedDescription)
        }
    }

    private func undoRemoveRule(_ rule: AllowRule) {
        do {
            try policyStore.add(rule)
            policyFileWatcher?.noteInternalChange()
            log.log("event=rule_restored rule=\(rule.key)")
            popoverModel.clearUndoBanner()
            syncPopoverModel()
        } catch {
            log.log("event=rule_restore_failed rule=\(rule.key) error=\(error.localizedDescription)")
            presentErrorAlert(title: "Could Not Restore Rule", message: error.localizedDescription)
        }
    }

    private func openPolicyFile() {
        do {
            try policyStore.ensureFileExists()
            policyFileWatcher?.noteInternalChange()
            NSWorkspace.shared.open(policyStore.policyURL)
        } catch {
            log.log("event=open_policy_failed error=\(error.localizedDescription)")
            presentErrorAlert(title: "Could Not Open Policy File", message: error.localizedDescription)
        }
    }

    private func openLogFile() {
        log.ensureFileExists()
        NSWorkspace.shared.open(log.fileURL)
    }

    private func reloadPolicyFromDisk(source: String) {
        do {
            try policyStore.load()
            policyLoadError = nil
            updateStatusItem()
            log.log("event=policy_reloaded source=\(source) rules=\(policyStore.rules.count)")
        } catch {
            policyLoadError = error.localizedDescription
            updateStatusItem()
            log.log("event=policy_reload_failed source=\(source) error=\(error.localizedDescription)")
        }
    }

    private func toggleLaunchAtLogin() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled {
                try service.unregister()
                log.log("event=launch_at_login enabled=false")
            } else {
                try service.register()
                log.log("event=launch_at_login enabled=true")
            }
            syncPopoverModel()
        } catch {
            log.log("event=launch_at_login_failed error=\(error.localizedDescription)")
            presentErrorAlert(
                title: "Launch at Login Failed",
                message: "Move Chrome MCP Allow.app to /Applications to enable Launch at Login.\n\n\(error.localizedDescription)"
            )
        }
    }

    private func clearRecentActivity() {
        recentActivities.removeAll()
        syncPopoverModel()
    }

    private func presentErrorAlert(title: String, message: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    // MARK: - Unknown request confirmation panel

    private func presentRequestPanel(
        for request: UnknownRequest,
        completion: @escaping (DecisionResponse?) -> Void
    ) {
        // The watcher already de-duplicates per prompt; this guards against overlapping panels.
        // A dropped request must still resolve its completion, otherwise the watcher session
        // would stay wedged in `.awaitingDecision`.
        guard !requestPanel.isPresenting else {
            log.log(
                "event=alert_busy pids=\(request.requesters.map { String($0.pid) }.joined(separator: ",")) generation=\(request.prompt.generation)"
            )
            completion(nil)
            return
        }
        log.log("event=alert_shown pids=\(request.requesters.map { String($0.pid) }.joined(separator: ","))")
        requestPanel.present(for: request) { [weak self] response in
            let decisionName = response?.decision.rawValue ?? "dismissed"
            if let rules = response?.selectedRules, !rules.isEmpty {
                let keys = rules.map(\.key).joined(separator: ",")
                self?.log.log("event=alert_answer decision=\(decisionName) selected_rules=\(keys)")
            } else {
                self?.log.log("event=alert_answer decision=\(decisionName)")
            }
            completion(response)
        }
    }

    private func dismissActivePanel() {
        requestPanel.dismissFromWatcher()
    }
}
