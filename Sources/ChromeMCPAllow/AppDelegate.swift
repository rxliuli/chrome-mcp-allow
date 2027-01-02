import AppKit
import ChromeMCPAllowCore
import CoreGraphics
import Foundation
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var statusMenu: NSMenu!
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
    private var paused = false
    private var lastTrusted = false
    private var permissionTimer: Timer?
    private var permissionTimerInterval: TimeInterval = 0
    private var autoAllowFlashTimer: Timer?
    private var isFlashingAutoAllow = false

    private var recentActivities: [WatcherActivity] = []
    private let maxRecentActivities = 10

    private let requestPanel = RequestPanelController()

    private static let ruleDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    private static let activityTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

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
            self?.reloadPolicyFromDisk(showErrorAlert: false, source: "auto")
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

    // MARK: - Menu bar

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        statusMenu = menu
        updateStatusItem()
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

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let statusLine = NSMenuItem(title: "Status: \(statusTitle())", action: nil, keyEquivalent: "")
        statusLine.isEnabled = false
        menu.addItem(statusLine)

        if status == .watching, chromeHealth == .watching, activeDebugTargets.count > 1 {
            for target in activeDebugTargets {
                let targetItem = NSMenuItem(
                    title: "  \(target.displayName) — 127.0.0.1:\(target.port)",
                    action: nil,
                    keyEquivalent: ""
                )
                targetItem.isEnabled = false
                menu.addItem(targetItem)
            }
        }

        if let errorText = policyLoadError {
            let warn = NSMenuItem(
                title: "Policy File Error — Click to Open",
                action: #selector(openPolicyFile),
                keyEquivalent: ""
            )
            warn.target = self
            warn.toolTip = errorText
            warn.image = symbolImage("exclamationmark.triangle")
            menu.addItem(warn)
        }

        if status == .needsAccessibilityPermission {
            let grant = NSMenuItem(
                title: "Grant Accessibility Permission…",
                action: #selector(grantAccessibility),
                keyEquivalent: ""
            )
            grant.target = self
            grant.image = symbolImage("lock.shield")
            menu.addItem(grant)
        }
        menu.addItem(.separator())

        // Allow Rules
        let rules = policyStore.rules
        let rulesHeader = NSMenuItem(title: "Allow Rules (\(rules.count))", action: nil, keyEquivalent: "")
        rulesHeader.isEnabled = false
        menu.addItem(rulesHeader)
        if rules.isEmpty {
            let empty = NSMenuItem(title: "No allow rules", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        } else {
            for rule in rules {
                let item = NSMenuItem(title: ruleTitle(rule), action: nil, keyEquivalent: "")
                item.submenu = ruleSubmenu(for: rule)
                menu.addItem(item)
            }
        }
        menu.addItem(.separator())

        // Recent Activity submenu
        let activityItem = NSMenuItem(
            title: "Recent Activity (\(recentActivities.count))", action: nil, keyEquivalent: "")
        activityItem.image = symbolImage("clock.arrow.circlepath")
        activityItem.submenu = recentActivitySubmenu()
        menu.addItem(activityItem)

        menu.addItem(.separator())

        // Policy & Log actions
        let openPolicy = NSMenuItem(
            title: "Open Policy File", action: #selector(openPolicyFile), keyEquivalent: ",")
        openPolicy.target = self
        openPolicy.image = symbolImage("doc.text")
        menu.addItem(openPolicy)

        let openLog = NSMenuItem(
            title: "Open Log File", action: #selector(openLogFile), keyEquivalent: "l")
        openLog.target = self
        openLog.image = symbolImage("text.alignleft")
        menu.addItem(openLog)

        let reload = NSMenuItem(
            title: "Reload Policy", action: #selector(reloadPolicy), keyEquivalent: "r")
        reload.target = self
        reload.image = symbolImage("arrow.clockwise")
        menu.addItem(reload)

        menu.addItem(.separator())

        // Launch at Login (only meaningful when running from an .app bundle)
        if isRunningFromAppBundle {
            let loginItem = NSMenuItem(
                title: "Launch at Login", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
            loginItem.target = self
            loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
            menu.addItem(loginItem)
        }

        let pauseItem = NSMenuItem(
            title: paused ? "Resume Watching" : "Pause Watching",
            action: #selector(togglePause),
            keyEquivalent: "p"
        )
        pauseItem.target = self
        pauseItem.image = symbolImage(paused ? "play.circle" : "pause.circle")
        menu.addItem(pauseItem)

        let quit = NSMenuItem(
            title: "Quit Chrome MCP Allow", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
    }

    private func symbolImage(_ name: String) -> NSImage? {
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
        image?.isTemplate = true
        return image
    }

    private var isRunningFromAppBundle: Bool {
        Bundle.main.bundlePath.hasSuffix(".app")
    }

    private func ruleTitle(_ rule: AllowRule) -> String {
        let name = rule.title
        switch rule.kind {
        case .chainSignature:
            return "\(name) [\(rule.value.prefix(12))…]"
        case .executablePath:
            let short = abbreviateAndTruncatePath(rule.value, maxLength: 42)
            return name == short ? name : "\(name) — \(short)"
        case .processTitle:
            return name == rule.value ? name : "\(name) — \(rule.value)"
        }
    }

    private func abbreviateAndTruncatePath(_ path: String, maxLength: Int) -> String {
        let shortened = RequestPanelController.abbreviateHomePath(path)
        guard shortened.count > maxLength, maxLength >= 10 else { return shortened }
        let keepHead = (maxLength - 1) / 2
        let keepTail = maxLength - 1 - keepHead
        return "\(shortened.prefix(keepHead))…\(shortened.suffix(keepTail))"
    }

    private func ruleSubmenu(for rule: AllowRule) -> NSMenu {
        let submenu = NSMenu()
        let kindItem = NSMenuItem(title: "Kind: \(rule.kind.rawValue)", action: nil, keyEquivalent: "")
        kindItem.isEnabled = false
        submenu.addItem(kindItem)

        let valueItem = NSMenuItem(title: "Value: \(rule.value)", action: nil, keyEquivalent: "")
        valueItem.isEnabled = false
        submenu.addItem(valueItem)

        if let createdAt = rule.createdAt {
            let formatted = Self.ruleDateFormatter.string(from: createdAt)
            let createdItem = NSMenuItem(title: "Added: \(formatted)", action: nil, keyEquivalent: "")
            createdItem.isEnabled = false
            submenu.addItem(createdItem)
        }
        submenu.addItem(.separator())

        let copyItem = NSMenuItem(title: "Copy Value", action: #selector(copyRuleValueAction(_:)), keyEquivalent: "")
        copyItem.target = self
        copyItem.representedObject = rule.value
        copyItem.image = symbolImage("doc.on.doc")
        submenu.addItem(copyItem)

        let removeItem = NSMenuItem(title: "Remove Rule", action: #selector(removeRuleAction(_:)), keyEquivalent: "")
        removeItem.target = self
        removeItem.representedObject = rule.key
        removeItem.image = symbolImage("trash")
        submenu.addItem(removeItem)
        return submenu
    }

    private func recentActivitySubmenu() -> NSMenu {
        let submenu = NSMenu()
        if recentActivities.isEmpty {
            let empty = NSMenuItem(title: "No activity yet", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            submenu.addItem(empty)
            return submenu
        }
        for activity in recentActivities {
            let time = Self.activityTimeFormatter.string(from: activity.timestamp)
            let verb: String
            let iconName: String
            switch activity.kind {
            case .autoAllowed:
                verb = "Auto-allowed"
                iconName = "checkmark.shield"
            case .autoCancelledOrphan:
                verb = "Dismissed stale prompt"
                iconName = "xmark.shield"
            case .allowedOnce:
                verb = "Allowed once"
                iconName = "checkmark.circle"
            case .alwaysAllowed:
                verb = "Always allowed"
                iconName = "checkmark.seal"
            case .denied:
                verb = "Denied"
                iconName = "xmark.circle"
            }
            let item = NSMenuItem(
                title: "\(time) · \(verb) \(activity.summary)", action: nil, keyEquivalent: "")
            item.isEnabled = false
            item.image = symbolImage(iconName)
            item.toolTip = activity.detail
            submenu.addItem(item)
        }
        submenu.addItem(.separator())
        let clear = NSMenuItem(title: "Clear History", action: #selector(clearRecentActivity), keyEquivalent: "")
        clear.target = self
        submenu.addItem(clear)
        return submenu
    }

    // MARK: - Menu Actions

    @objc private func grantAccessibility() {
        Permission.openAccessibilitySettings()
    }

    @objc private func copyRuleValueAction(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? String else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(value, forType: .string)
    }

    @objc private func removeRuleAction(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String,
            let rule = policyStore.rules.first(where: { $0.key == key })
        else { return }
        do {
            try policyStore.remove(rule)
            policyFileWatcher?.noteInternalChange()
            log.log("event=rule_removed rule=\(rule.key)")
        } catch {
            log.log("event=rule_remove_failed rule=\(rule.key) error=\(error.localizedDescription)")
            presentErrorAlert(title: "Could Not Remove Rule", message: error.localizedDescription)
        }
    }

    @objc private func openPolicyFile() {
        do {
            try policyStore.ensureFileExists()
            policyFileWatcher?.noteInternalChange()
            NSWorkspace.shared.open(policyStore.policyURL)
        } catch {
            log.log("event=open_policy_failed error=\(error.localizedDescription)")
            presentErrorAlert(title: "Could Not Open Policy File", message: error.localizedDescription)
        }
    }

    @objc private func openLogFile() {
        log.ensureFileExists()
        NSWorkspace.shared.open(log.fileURL)
    }

    @objc private func reloadPolicy() {
        reloadPolicyFromDisk(showErrorAlert: true, source: "manual")
    }

    private func reloadPolicyFromDisk(showErrorAlert: Bool, source: String) {
        do {
            try policyStore.load()
            policyLoadError = nil
            updateStatusItem()
            log.log("event=policy_reloaded source=\(source) rules=\(policyStore.rules.count)")
        } catch {
            policyLoadError = error.localizedDescription
            updateStatusItem()
            log.log("event=policy_reload_failed source=\(source) error=\(error.localizedDescription)")
            if showErrorAlert {
                presentErrorAlert(title: "Failed to Reload Policy", message: error.localizedDescription)
            }
        }
    }

    @objc private func toggleLaunchAtLogin() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled {
                try service.unregister()
                log.log("event=launch_at_login enabled=false")
            } else {
                try service.register()
                log.log("event=launch_at_login enabled=true")
            }
        } catch {
            log.log("event=launch_at_login_failed error=\(error.localizedDescription)")
            presentErrorAlert(
                title: "Launch at Login Failed",
                message: "Move Chrome MCP Allow.app to /Applications to enable Launch at Login.\n\n\(error.localizedDescription)"
            )
        }
    }

    @objc private func clearRecentActivity() {
        recentActivities.removeAll()
    }

    @objc private func togglePause() {
        paused.toggle()
        watcher.setPaused(paused)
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
