import AppKit
import ChromeMCPAllowCore
import Foundation

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var statusMenu: NSMenu!
    private let policyStore = PolicyStore()
    private let log = AppLog()
    private var watcher: ChromeWatcher!
    private var status: ChromeWatcher.Status = .stopped
    private var paused = false
    private var lastTrusted = false
    private var permissionTimer: Timer?

    private var activeAlert: NSAlert?
    private var alertResolution: ((Decision?) -> Void)?
    private var alertDismissedByWatcher = false

    // MARK: - Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        setupStatusItem()

        do {
            try policyStore.load()
        } catch {
            log.log("event=policy_load_failed path=\(policyStore.policyURL.path) error=\(error.localizedDescription)")
        }
        log.log(
            "event=app_started pid=\(getpid()) policy=\(policyStore.policyURL.path) log=\(log.fileURL.path)")

        let controller = ChromeAccessibilityController()
        let connections = LsofConnectionLister(port: 9222)
        watcher = ChromeWatcher(
            controller: controller,
            connections: connections,
            policy: policyStore,
            log: log,
            askUser: { [weak self] request, completion in
                self?.presentAlert(for: request, completion: completion)
            },
            dismissUserAlert: { [weak self] in
                self?.dismissActiveAlert()
            }
        )
        watcher.onStatusChange = { [weak self] newStatus in
            self?.status = newStatus
            self?.updateStatusItem()
        }

        lastTrusted = Permission.hasAccessibility
        watcher.setAccessibilityTrusted(lastTrusted)
        watcher.start()
        if !lastTrusted {
            Permission.requestAccessibility()
        }

        permissionTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.checkPermission()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        permissionTimer?.invalidate()
        permissionTimer = nil
        watcher?.stop()
    }

    // MARK: - Permission monitoring

    private func checkPermission() {
        let trusted = Permission.hasAccessibility
        guard trusted != lastTrusted else { return }
        lastTrusted = trusted
        log.log("event=permission_changed trusted=\(trusted)")
        watcher.setAccessibilityTrusted(trusted)
    }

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
        switch status {
        case .watching: symbolName = "checkmark.shield"
        case .paused: symbolName = "pause.circle"
        case .needsAccessibilityPermission: symbolName = "exclamationmark.triangle"
        case .stopped: symbolName = "shield.slash"
        }
        let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "ChromeMCPAllow")
        image?.isTemplate = true
        statusItem?.button?.image = image
        statusItem?.button?.toolTip = "ChromeMCPAllow — \(statusTitle())"
    }

    private func statusTitle() -> String {
        switch status {
        case .watching: return "Watching Chrome for prompts"
        case .paused: return "Paused"
        case .needsAccessibilityPermission: return "Accessibility permission required"
        case .stopped: return "Not watching"
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let statusLine = NSMenuItem(title: "Status: \(statusTitle())", action: nil, keyEquivalent: "")
        statusLine.isEnabled = false
        menu.addItem(statusLine)

        if status == .needsAccessibilityPermission {
            let grant = NSMenuItem(
                title: "Grant Accessibility Permission…", action: #selector(grantAccessibility), keyEquivalent: "")
            grant.target = self
            menu.addItem(grant)
        }
        menu.addItem(.separator())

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

        let openPolicy = NSMenuItem(
            title: "Open Policy File", action: #selector(openPolicyFile), keyEquivalent: "")
        openPolicy.target = self
        menu.addItem(openPolicy)

        let reload = NSMenuItem(title: "Reload Policy", action: #selector(reloadPolicy), keyEquivalent: "")
        reload.target = self
        menu.addItem(reload)

        menu.addItem(.separator())

        let pauseItem = NSMenuItem(
            title: paused ? "Resume Watching" : "Pause Watching", action: #selector(togglePause), keyEquivalent: "")
        pauseItem.target = self
        menu.addItem(pauseItem)

        let quit = NSMenuItem(
            title: "Quit ChromeMCPAllow", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
    }

    private func ruleTitle(_ rule: AllowRule) -> String {
        let name = rule.title
        switch rule.kind {
        case .chainSignature:
            return "\(name) [\(rule.value.prefix(12))…]"
        case .executablePath, .processTitle:
            return name == rule.value ? name : "\(name) — \(rule.value)"
        }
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
            let createdItem = NSMenuItem(
                title: "Added: \(ISO8601DateFormatter().string(from: createdAt))", action: nil, keyEquivalent: "")
            createdItem.isEnabled = false
            submenu.addItem(createdItem)
        }
        submenu.addItem(.separator())
        let removeItem = NSMenuItem(title: "Remove Rule", action: #selector(removeRuleAction(_:)), keyEquivalent: "")
        removeItem.target = self
        removeItem.representedObject = rule.key
        submenu.addItem(removeItem)
        return submenu
    }

    @objc private func grantAccessibility() {
        Permission.requestAccessibility()
    }

    @objc private func removeRuleAction(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String,
            let rule = policyStore.rules.first(where: { $0.key == key })
        else { return }
        do {
            try policyStore.remove(rule)
            log.log("event=rule_removed rule=\(rule.key)")
        } catch {
            log.log("event=rule_remove_failed rule=\(rule.key) error=\(error.localizedDescription)")
        }
    }

    @objc private func openPolicyFile() {
        do {
            try policyStore.ensureFileExists()
            NSWorkspace.shared.open(policyStore.policyURL)
        } catch {
            log.log("event=open_policy_failed error=\(error.localizedDescription)")
        }
    }

    @objc private func reloadPolicy() {
        do {
            try policyStore.load()
            log.log("event=policy_reloaded rules=\(policyStore.rules.count)")
        } catch {
            log.log("event=policy_reload_failed error=\(error.localizedDescription)")
        }
    }

    @objc private func togglePause() {
        paused.toggle()
        watcher.setPaused(paused)
    }

    // MARK: - Unknown request alert

    private func presentAlert(for request: UnknownRequest, completion: @escaping (Decision?) -> Void) {
        // The watcher already de-duplicates per prompt; this guards against overlapping alerts.
        // A dropped request must still resolve its completion, otherwise the watcher session
        // would stay wedged in `.awaitingDecision`.
        guard activeAlert == nil else {
            log.log(
                "event=alert_busy pids=\(request.requesters.map { String($0.pid) }.joined(separator: ",")) generation=\(request.prompt.generation)")
            completion(nil)
            return
        }
        let alert = NSAlert()
        alert.messageText = "Allow Google Chrome remote debugging?"
        alert.informativeText = alertBody(for: request)
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Allow Once")
        alert.addButton(withTitle: "Always Allow")
        alert.addButton(withTitle: "Deny")

        activeAlert = alert
        alertResolution = completion
        alertDismissedByWatcher = false
        log.log("event=alert_shown pids=\(request.requesters.map { String($0.pid) }.joined(separator: ","))")

        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()

        let resolution = alertResolution
        let dismissedByWatcher = alertDismissedByWatcher
        activeAlert = nil
        alertResolution = nil
        alertDismissedByWatcher = false
        alert.window.orderOut(nil)

        let decision: Decision?
        if dismissedByWatcher {
            decision = nil
        } else {
            switch response {
            case .alertFirstButtonReturn: decision = .allowOnce
            case .alertSecondButtonReturn: decision = .alwaysAllow
            default: decision = .deny
            }
        }
        log.log("event=alert_answer decision=\(decision?.rawValue ?? "dismissed")")
        resolution?(decision)
    }

    private func dismissActiveAlert() {
        guard activeAlert != nil else { return }
        alertDismissedByWatcher = true
        NSApp.stopModal(withCode: .cancel)
    }

    private func alertBody(for request: UnknownRequest) -> String {
        var lines: [String] = []
        lines.append("A process connected to Chrome's remote debugging server (127.0.0.1:9222).")
        lines.append("Chrome is waiting for permission. Allow only if you recognize the initiating app.")
        for requester in request.requesters {
            lines.append("")
            if let rule = requester.matchedRule {
                lines.append("Requester PID \(requester.pid) — matches saved rule \(rule.key)")
            } else {
                lines.append("Requester PID \(requester.pid) — no matching allow rule")
            }
            if let initiator = requester.identity.initiatorValue {
                lines.append("Initiator: \(initiator)")
            } else {
                lines.append("Initiator: none identified (runtime-only chain)")
            }
            lines.append("Ancestor chain:")
            for node in requester.chain {
                let name = ProcessIdentity.displayName(of: node)
                let titleSuffix: String
                if node.processTitle.isEmpty || node.processTitle.hasPrefix("/") || node.processTitle == name {
                    titleSuffix = ""
                } else {
                    titleSuffix = " (\(node.processTitle))"
                }
                let executable = node.executablePath.isEmpty ? "(unknown executable)" : node.executablePath
                lines.append("  • \(name)\(titleSuffix) — \(executable) [pid \(node.pid)]")
            }
        }
        return lines.joined(separator: "\n")
    }
}
