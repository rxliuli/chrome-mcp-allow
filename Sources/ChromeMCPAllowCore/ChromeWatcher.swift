import Foundation

/// High-level health of the Chrome target independently of the watcher's own lifecycle status.
public enum ChromeHealth: Equatable {
    case chromeNotRunning
    case debugPortInactive
    case watching
}

/// Summary of one handled prompt for display in the menu bar's Recent Activity section.
public struct WatcherActivity: Equatable {
    public enum Kind: String, Equatable {
        case autoAllowed = "auto_allowed"
        case autoCancelledOrphan = "auto_cancelled_orphan"
        case allowedOnce = "allowed_once"
        case alwaysAllowed = "always_allowed"
        case denied = "denied"
    }

    public let timestamp: Date
    public let kind: Kind
    public let summary: String
    public let detail: String?

    public init(timestamp: Date = Date(), kind: Kind, summary: String, detail: String? = nil) {
        self.timestamp = timestamp
        self.kind = kind
        self.summary = summary
        self.detail = detail
    }
}

/// Polls Chrome for the "Allow remote debugging?" prompt, attributes it to the connecting
/// client's ancestry chain, and either auto-approves (saved rule) or asks the user.
public final class ChromeWatcher {
    public enum Status: Equatable {
        case stopped
        case needsAccessibilityPermission
        case paused
        case watching
    }

    public let port: Int?
    public let pollInterval: TimeInterval
    /// Continuous active observation duration (seconds) a prompt must have zero connected
    /// debugging clients before being auto-cancelled as an orphaned prompt. Set `<= 0` to disable.
    public let orphanCancelDelay: TimeInterval
    public private(set) var status: Status = .stopped
    public private(set) var chromeHealth: ChromeHealth = .chromeNotRunning
    public private(set) var activeDebugTargets: [DebugTarget] = []
    /// Invoked on the main queue whenever the watcher status changes.
    public var onStatusChange: ((Status) -> Void)?
    /// Invoked on the main queue whenever Chrome's running/port-listening health changes.
    public var onChromeHealthChange: ((ChromeHealth) -> Void)?
    /// Invoked on the main queue whenever the active Chrome debugging endpoints change.
    public var onActiveTargetsChange: (([DebugTarget]) -> Void)?
    /// Invoked on the main queue whenever a prompt decision is applied.
    public var onActivity: ((WatcherActivity) -> Void)?

    private let controller: ChromePromptControlling
    private let connections: ConnectionListing
    private let tracker: ConnectionTracker
    private let chainProvider: ProcessChainProviding
    private let policy: PolicyStore
    private let log: AppLog
    private let coordinator: DecisionCoordinator
    private let askUser: (UnknownRequest, @escaping (DecisionResponse?) -> Void) -> Void
    private let dismissUserAlert: () -> Void
    private let deliverToMain: (@escaping () -> Void) -> Void
    private let returnToQueue: (@escaping () -> Void) -> Void
    private let nowProvider: () -> Date
    private let queue: DispatchQueue
    private var timer: DispatchSourceTimer?
    private var currentTimerInterval: TimeInterval = 0
    private var scheduleTimerEnabled = false

    private var trusted = false
    private var paused = false
    private var running = false
    private var chromeLikelyRunning = true
    private var systemSleeping = false
    private var displayAsleep = false
    private var screenLocked = false
    /// Baseline must be re-snapshotted before attributing anything (start, resume, permission
    /// regained, Chrome relaunched, or Chrome was not running).
    private var needsBaselineReset = true
    /// Diagnostics: last AXSheet titles logged so we don't repeat the same line every tick.
    private var lastLoggedSheetTitles: [String] = []
    private var loggedSheetScanTruncated = false
    private var lastLoggedScanReliable = true
    private var lastLoggedScanErrorCode: Int32?

    private enum Session {
        case idle
        /// Prompt visible, but no new client connection could be attributed to it yet.
        /// `orphanSince` records the active observation timestamp when this Chrome instance
        /// first had zero established clients (both client- and server-side).
        case ignored(PromptSnapshot, orphanSince: TimeInterval?)
        /// Alert presented to the user; waiting for a decision.
        case awaitingDecision(UnknownRequest)
        /// Decision applied for this exact prompt; waiting for it to disappear.
        /// `dismissed` is false when all AXPress/fallback attempts left the prompt visible
        /// (e.g. lid closed mid-press), allowing a clean retry after wake.
        case acted(PromptSnapshot, dismissed: Bool)
    }
    private var session: Session = .idle

    /// Monotonic awake clock (excludes system sleep and wall-clock adjustments).
    public static func monotonicAwakeDate() -> Date {
        Date(timeIntervalSinceReferenceDate: ProcessInfo.processInfo.systemUptime)
    }

    public init(
        controller: ChromePromptControlling,
        connections: ConnectionListing,
        tracker: ConnectionTracker = ConnectionTracker(),
        chainProvider: ProcessChainProviding = SystemProcessChainProvider(),
        policy: PolicyStore,
        log: AppLog,
        port: Int? = nil,
        pollInterval: TimeInterval = 0.3,
        verifyTimeout: TimeInterval = 1.0,
        orphanCancelDelay: TimeInterval = 3.0,
        askUser: @escaping (UnknownRequest, @escaping (DecisionResponse?) -> Void) -> Void,
        dismissUserAlert: @escaping () -> Void,
        deliverToMain: @escaping (@escaping () -> Void) -> Void = { DispatchQueue.main.async(execute: $0) },
        returnToQueue: ((@escaping () -> Void) -> Void)? = nil,
        nowProvider: @escaping () -> Date = ChromeWatcher.monotonicAwakeDate
    ) {
        let queue = DispatchQueue(label: "com.rxliuli.chrome-mcp-allow.watcher")
        self.queue = queue
        self.controller = controller
        self.connections = connections
        self.tracker = tracker
        self.chainProvider = chainProvider
        self.policy = policy
        self.log = log
        self.port = port
        self.pollInterval = pollInterval
        self.orphanCancelDelay = orphanCancelDelay
        self.askUser = askUser
        self.dismissUserAlert = dismissUserAlert
        self.deliverToMain = deliverToMain
        self.returnToQueue = returnToQueue ?? { work in queue.async(execute: work) }
        self.nowProvider = nowProvider
        self.coordinator = DecisionCoordinator(
            controller: controller, policy: policy, log: log, verifyTimeout: verifyTimeout)
    }

    deinit {
        timer?.cancel()
    }

    // MARK: - Public control (main thread)

    public func start() {
        queue.async { [weak self] in self?.startOnQueue(scheduleTimer: true) }
    }

    public func stop() {
        queue.async { [weak self] in self?.stopOnQueue() }
    }

    public func setAccessibilityTrusted(_ trusted: Bool) {
        queue.async { [weak self] in self?.setAccessibilityTrustedOnQueue(trusted) }
    }

    public func setPaused(_ paused: Bool) {
        queue.async { [weak self] in self?.setPausedOnQueue(paused) }
    }

    /// Notifies the watcher of Chrome app launch/termination from `NSWorkspace` so polling
    /// stops completely (zero timer wakeups) while Chrome is closed.
    public func setChromeRunning(_ isRunning: Bool) {
        queue.async { [weak self] in self?.setChromeRunningOnQueue(isRunning) }
    }

    /// Notifies the watcher of macOS system sleep/wake transitions.
    public func setSystemSleeping(_ sleeping: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            self.setSystemSleepingOnQueue(sleeping, now: self.nowProvider())
        }
    }

    /// Notifies the watcher of display sleep/wake transitions (e.g. lid close / display off).
    public func setDisplayAsleep(_ asleep: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            self.setDisplayAsleepOnQueue(asleep, now: self.nowProvider())
        }
    }

    /// Notifies the watcher of screen lock/unlock or console session transitions.
    public func setScreenLocked(_ locked: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            self.setScreenLockedOnQueue(locked, now: self.nowProvider())
        }
    }

    /// Requests an immediate out-of-band tick (e.g. triggered by `AXObserver` when Chrome
    /// creates a sheet or on wake/unlock), cutting prompt detection latency well below the poll
    /// interval.
    public func nudge() {
        queue.async { [weak self] in
            guard let self else { return }
            self.tick(now: self.nowProvider())
        }
    }

    // MARK: - Queue-confined control (internal for tests)

    func startOnQueue(scheduleTimer: Bool) {
        guard !running else { return }
        running = true
        scheduleTimerEnabled = scheduleTimer
        chromeLikelyRunning = controller.isChromeRunning()
        needsBaselineReset = true
        tracker.setSuspended(isEnvironmentSuspended, now: nowProvider())
        let portDesc = port.map(String.init) ?? "auto"
        log.log("event=watcher_started interval_ms=\(Int(pollInterval * 1000)) port=\(portDesc) policy=\(policy.policyURL.path)")
        if !chromeLikelyRunning {
            updateChromeHealth(.chromeNotRunning)
        }
        refreshStatus()
        syncTimerOnQueue()
    }

    func stopOnQueue() {
        guard running else { return }
        running = false
        scheduleTimerEnabled = false
        cancelTimerOnQueue()
        if case .awaitingDecision = session {
            let dismiss = dismissUserAlert
            deliverToMain { dismiss() }
            session = .idle
        }
        refreshStatus()
    }

    func setAccessibilityTrustedOnQueue(_ trusted: Bool) {
        guard self.trusted != trusted else { return }
        self.trusted = trusted
        needsBaselineReset = true
        if !trusted {
            dismissPendingAlert()
            session = .idle
        }
        refreshStatus()
        syncTimerOnQueue()
    }

    func setPausedOnQueue(_ paused: Bool) {
        guard self.paused != paused else { return }
        self.paused = paused
        log.log("event=\(paused ? "paused" : "resumed")")
        needsBaselineReset = true
        if paused {
            dismissPendingAlert()
            session = .idle
        }
        refreshStatus()
        syncTimerOnQueue()
    }

    func setChromeRunningOnQueue(_ isRunning: Bool) {
        guard chromeLikelyRunning != isRunning else { return }
        chromeLikelyRunning = isRunning
        needsBaselineReset = true
        if !isRunning {
            dismissPendingAlert()
            session = .idle
            updateActiveTargets([])
            updateChromeHealth(.chromeNotRunning)
        }
        syncTimerOnQueue()
    }

    /// True while system sleep, display sleep, or screen lock prevents reliably observing
    /// Chrome's Accessibility sheets.
    var isEnvironmentSuspended: Bool {
        systemSleeping || displayAsleep || screenLocked
    }

    func setSystemSleepingOnQueue(_ sleeping: Bool, now: Date) {
        guard systemSleeping != sleeping else { return }
        let wasSuspended = isEnvironmentSuspended
        systemSleeping = sleeping
        handleEnvironmentSuspensionChange(
            reason: sleeping ? "system_sleep" : "system_wake",
            wasSuspended: wasSuspended,
            now: now)
    }

    func setDisplayAsleepOnQueue(_ asleep: Bool, now: Date) {
        guard displayAsleep != asleep else { return }
        let wasSuspended = isEnvironmentSuspended
        displayAsleep = asleep
        handleEnvironmentSuspensionChange(
            reason: asleep ? "display_sleep" : "display_wake",
            wasSuspended: wasSuspended,
            now: now)
    }

    func setScreenLockedOnQueue(_ locked: Bool, now: Date) {
        guard screenLocked != locked else { return }
        let wasSuspended = isEnvironmentSuspended
        screenLocked = locked
        handleEnvironmentSuspensionChange(
            reason: locked ? "screen_locked" : "screen_unlocked",
            wasSuspended: wasSuspended,
            now: now)
    }

    private func handleEnvironmentSuspensionChange(reason: String, wasSuspended: Bool, now: Date) {
        let nowSuspended = isEnvironmentSuspended
        log.log(
            "event=environment_state reason=\(reason) suspended=\(nowSuspended) system_sleeping=\(systemSleeping) display_asleep=\(displayAsleep) screen_locked=\(screenLocked)"
        )
        if wasSuspended != nowSuspended {
            tracker.setSuspended(nowSuspended, now: now)
            if !nowSuspended, case .acted(_, dismissed: false) = session {
                // Previous press left the prompt on screen (e.g. lid closed mid-action);
                // allow re-evaluation now that the display/session is active again.
                session = .idle
            }
        }
        syncTimerOnQueue()
    }

    /// True when the background polling timer is currently armed (internal for tests).
    var isTimerActive: Bool { timer != nil }

    private func syncTimerOnQueue() {
        guard scheduleTimerEnabled, running, trusted, !paused, chromeLikelyRunning, !isEnvironmentSuspended else {
            cancelTimerOnQueue()
            return
        }
        let desiredInterval: TimeInterval
        if chromeHealth == .debugPortInactive {
            desiredInterval = max(pollInterval * 5, 1.5)
        } else {
            desiredInterval = pollInterval
        }
        if timer != nil, abs(currentTimerInterval - desiredInterval) < 0.001 {
            return
        }
        cancelTimerOnQueue()
        let source = DispatchSource.makeTimerSource(queue: queue)
        let leewayMs = desiredInterval >= 1.0 ? 250 : 80
        source.schedule(deadline: .now(), repeating: desiredInterval, leeway: .milliseconds(leewayMs))
        source.setEventHandler { [weak self] in
            guard let self else { return }
            self.tick(now: self.nowProvider())
        }
        timer = source
        currentTimerInterval = desiredInterval
        source.resume()
    }

    private func cancelTimerOnQueue() {
        timer?.cancel()
        timer = nil
        currentTimerInterval = 0
    }

    private func dismissPendingAlert() {
        if case .awaitingDecision = session {
            let dismiss = dismissUserAlert
            deliverToMain { dismiss() }
            session = .idle
        }
    }

    // MARK: - Polling

    func tick(now: Date) {
        guard running else { return }

        // No probes at all while paused or without Accessibility permission.
        guard trusted, !paused else {
            needsBaselineReset = true
            dismissPendingAlert()
            return
        }

        // Display off, screen locked, or system sleeping: Chrome's AX sheets are not reliably
        // exposed. Preserve baseline and pending state without advancing settle timers.
        guard !isEnvironmentSuspended else {
            return
        }

        // Chrome not running: no prompt and no clients; skip both AX and connection probes.
        guard controller.isChromeRunning() else {
            needsBaselineReset = true
            dismissPendingAlert()
            session = .idle
            updateActiveTargets([])
            updateChromeHealth(.chromeNotRunning)
            return
        }

        // Check the prompt before listing connections: any connection that caused a visible
        // prompt has already been established, so the snapshot taken afterwards includes it.
        let prompt = controller.currentPrompt()
        let scanReliable = controller.lastPromptScanReliable
        logScanReliabilityDiagnostics(scanReliable: scanReliable)
        logSheetDiagnostics(prompt: prompt)
        let snapshot = connections.establishedClients()
        updateActiveTargets(connections.activeDebugTargets())

        if let listening = connections.isDebugPortListening() {
            updateChromeHealth(listening ? .watching : .debugPortInactive)
        } else {
            updateChromeHealth(.watching)
        }
        syncTimerOnQueue()

        if needsBaselineReset {
            if prompt == nil, !scanReliable {
                // Wait for a reliable AX scan before snapshotting baseline so connections arriving
                // during an AX outage aren't absorbed into baseline before their prompt appears.
                return
            }
            tracker.reset(to: snapshot)
            needsBaselineReset = false
            log.log("event=baseline_reset connections=\(snapshot.count)")
            session = .idle
            return
        }

        let newConnections = tracker.observe(
            snapshot,
            promptVisible: prompt != nil,
            promptServerPID: prompt?.chromePID,
            canObservePrompts: scanReliable,
            now: now)

        // When AX could not reliably inspect Chrome windows and no prompt was seen, do not
        // misinterpret the failed scan as "prompt vanished".
        if prompt == nil, !scanReliable {
            return
        }

        switch session {
        case .idle:
            guard let prompt else { return }
            log.log(
                "event=prompt_detected chrome_pid=\(prompt.chromePID) bundle_id=\(prompt.chromeBundleIdentifier) title=\"\(prompt.title)\" generation=\(prompt.generation) match=\(prompt.matchKind.rawValue) locale=\(prompt.locale) allow_title=\"\(prompt.allowButtonTitle ?? "")\" cancel_title=\"\(prompt.cancelButtonTitle ?? "")\" has_allow=\(prompt.hasAllowButton) has_cancel=\(prompt.hasCancelButton)"
            )
            beginAttribution(prompt: prompt, newConnections: newConnections, snapshot: snapshot)
        case .ignored(let ignoredPrompt, let orphanSince):
            guard let prompt, prompt == ignoredPrompt else {
                // Prompt gone or replaced by a different one; evaluate fresh on the next tick.
                session = .idle
                return
            }
            if !newConnections.isEmpty {
                // F6: a client that connected after the prompt appeared is still attributed
                // to the prompt while it remains on screen.
                log.log(
                    "event=late_client_attributed pids=\(uniquePIDs(in: newConnections).map(String.init).joined(separator: ",")) generation=\(prompt.generation)"
                )
                beginAttribution(prompt: prompt, newConnections: newConnections, snapshot: snapshot)
                return
            }
            guard orphanCancelDelay > 0 else { return }
            if isOrphanedPrompt(prompt, snapshot: snapshot) {
                let activeNow = tracker.activeObservationTime
                if let started = orphanSince {
                    if (activeNow - started) >= orphanCancelDelay {
                        cancelOrphanPrompt(prompt, orphanDuration: activeNow - started)
                    }
                } else {
                    session = .ignored(prompt, orphanSince: activeNow)
                }
            } else if orphanSince != nil {
                // A client connection appeared (e.g. baseline or server-side); reset orphan timer.
                session = .ignored(prompt, orphanSince: nil)
            }
        case .awaitingDecision(let request):
            if prompt == nil {
                // The Chrome prompt went away (answered manually or connection closed) while
                // our alert was still open.
                log.log("event=prompt_vanished_before_decision generation=\(request.prompt.generation)")
                dismissPendingAlert()
            } else if let prompt, prompt != request.prompt {
                // A different prompt is now visible; the alert was for a prompt that is gone.
                log.log(
                    "event=prompt_changed_before_decision expected_generation=\(request.prompt.generation) current_generation=\(prompt.generation)"
                )
                dismissPendingAlert()
            }
        case .acted(let actedPrompt, _):
            if prompt == nil || prompt != actedPrompt {
                // Same prompt dismissed, or replaced by a new prompt that needs its own decision.
                session = .idle
            }
        }
    }

    private func beginAttribution(
        prompt: PromptSnapshot,
        newConnections: [ClientConnection],
        snapshot: [ClientConnection]
    ) {
        let newPIDs = uniquePIDs(in: newConnections)
        if newPIDs.isEmpty {
            log.log(
                "event=no_new_client connections=\(snapshot.count) baseline=\(tracker.baselineConnections.count) generation=\(prompt.generation)"
            )
            let orphanSince =
                (orphanCancelDelay > 0 && isOrphanedPrompt(prompt, snapshot: snapshot))
                ? tracker.activeObservationTime
                : nil
            session = .ignored(prompt, orphanSince: orphanSince)
            return
        }
        let ports = Set(newConnections.map(\.remotePort)).sorted().map(String.init).joined(separator: ",")
        log.log(
            "event=new_clients pids=\(newPIDs.map(String.init).joined(separator: ",")) connections=\(newConnections.count) ports=\(ports) generation=\(prompt.generation)"
        )
        // These connections belong to this prompt, so they are promoted to the baseline when
        // it closes (also covers prompt replacement and late attribution).
        tracker.markPromptRequesters(newConnections)
        let requesters = resolveRequesters(pids: newPIDs)
        if requesters.isEmpty {
            log.log(
                "event=no_new_client reason=clients_gone connections=\(snapshot.count) generation=\(prompt.generation)"
            )
            session = .ignored(prompt, orphanSince: nil)
            return
        }
        for requester in requesters {
            logRequester(requester)
        }
        let debugPort =
            newConnections.first?.remotePort
            ?? activeDebugTargets.first(where: { $0.chromePID == prompt.chromePID })?.port
            ?? port
        if requesters.allSatisfy({ $0.matchedRule != nil }) {
            let result = coordinator.autoAllow(requesters: requesters, prompt: prompt)
            let dismissed = result == .dismissed || result == .dismissedWithFallback
            if dismissed {
                emitActivity(kind: .autoAllowed, requesters: requesters, prompt: prompt, debugPort: debugPort)
            }
            session = .acted(prompt, dismissed: dismissed)
        } else {
            let request = UnknownRequest(prompt: prompt, requesters: requesters, debugPort: debugPort)
            session = .awaitingDecision(request)
            let unknownPIDs = requesters.filter { $0.matchedRule == nil }.map { String($0.pid) }
            log.log("event=alert_requested unknown_pids=\(unknownPIDs.joined(separator: ",")) generation=\(prompt.generation)")
            let ask = askUser
            let returnToQueue = returnToQueue
            deliverToMain { [weak self] in
                ask(request) { response in
                    returnToQueue { [weak self] in
                        self?.handleDecision(response, for: request)
                    }
                }
            }
        }
    }

    func handleDecision(_ response: DecisionResponse?, for request: UnknownRequest) {
        guard case .awaitingDecision(let pending) = session, pending == request else {
            log.log("event=decision_discarded reason=session_changed")
            return
        }
        guard let response else {
            log.log("event=decision_discarded reason=no_decision")
            session = .idle
            return
        }
        let result = coordinator.apply(
            decision: response.decision,
            requesters: request.requesters,
            prompt: request.prompt,
            selectedRules: response.selectedRules)
        let dismissed = result == .dismissed || result == .dismissedWithFallback
        if dismissed {
            let kind: WatcherActivity.Kind
            switch response.decision {
            case .allowOnce: kind = .allowedOnce
            case .alwaysAllow: kind = .alwaysAllowed
            case .deny: kind = .denied
            }
            emitActivity(
                kind: kind,
                requesters: request.requesters,
                prompt: request.prompt,
                debugPort: request.debugPort,
                appliedRules: response.decision == .alwaysAllow ? response.selectedRules : nil)
        }
        session = .acted(request.prompt, dismissed: dismissed)
    }

    // MARK: - Helpers

    /// True only when both the client-side socket scan and Chrome's own server-side socket table
    /// confirm zero active debugging clients for `prompt.chromePID`.
    private func isOrphanedPrompt(_ prompt: PromptSnapshot, snapshot: [ClientConnection]) -> Bool {
        let hasClientMatch = snapshot.contains { $0.matches(serverPID: prompt.chromePID) }
        guard !hasClientMatch else { return false }
        return connections.serverClientPresence(forChromePID: prompt.chromePID) == .none
    }

    private func cancelOrphanPrompt(_ prompt: PromptSnapshot, orphanDuration: TimeInterval) {
        let orphanMs = Int(orphanDuration * 1000)
        log.log(
            "event=orphan_prompt_detected chrome_pid=\(prompt.chromePID) generation=\(prompt.generation) orphan_ms=\(orphanMs)"
        )
        let result = coordinator.cancelOrphan(prompt: prompt)
        let dismissed = result == .dismissed || result == .dismissedWithFallback
        if dismissed {
            let debugPort = activeDebugTargets.first(where: { $0.chromePID == prompt.chromePID })?.port ?? port
            emitOrphanCancelledActivity(prompt: prompt, debugPort: debugPort)
        }
        session = .acted(prompt, dismissed: dismissed)
    }

    private func emitOrphanCancelledActivity(prompt: PromptSnapshot, debugPort: Int?) {
        guard let callback = onActivity else { return }
        let targetDesc = debugPort.map { "\(prompt.chromeDisplayName) (:\($0))" } ?? prompt.chromeDisplayName
        let activity = WatcherActivity(
            kind: .autoCancelledOrphan,
            summary: "(\(prompt.chromeDisplayName))",
            detail: "\(targetDesc) · Client disconnected before approval")
        deliverToMain { callback(activity) }
    }

    private func emitActivity(
        kind: WatcherActivity.Kind,
        requesters: [RequesterChain],
        prompt: PromptSnapshot,
        debugPort: Int?,
        appliedRules: [AllowRule]? = nil
    ) {
        guard let callback = onActivity else { return }
        let summary: String
        let sourceDetail: String?
        if let appliedRules, !appliedRules.isEmpty {
            summary = appliedRules.map(\.title).joined(separator: ", ")
            sourceDetail = appliedRules.first?.value
        } else {
            let labels = requesters.map { requester -> String in
                if let rule = requester.matchedRule { return rule.title }
                if let initiator = requester.identity.initiatorValue {
                    return initiator.hasPrefix("/") ? (initiator as NSString).lastPathComponent : initiator
                }
                return requester.identity.displayNames.first ?? "pid \(requester.pid)"
            }
            summary = labels.joined(separator: ", ")
            sourceDetail =
                requesters.first?.identity.initiatorValue
                ?? requesters.first?.identity.displayNames.joined(separator: " → ")
        }
        let targetDesc = debugPort.map { "\(prompt.chromeDisplayName) (:\($0))" } ?? prompt.chromeDisplayName
        let detail = sourceDetail.map { "\(targetDesc) · \($0)" } ?? targetDesc
        let activity = WatcherActivity(kind: kind, summary: summary, detail: detail)
        deliverToMain { callback(activity) }
    }

    private func logScanReliabilityDiagnostics(scanReliable: Bool) {
        let errorCode = controller.lastPromptScanErrorCode
        if !scanReliable {
            if lastLoggedScanReliable || lastLoggedScanErrorCode != errorCode {
                lastLoggedScanReliable = false
                lastLoggedScanErrorCode = errorCode
                let codeDesc = errorCode.map(String.init) ?? "unknown"
                log.log("event=ax_scan_failed err=\(codeDesc)")
            }
        } else if !lastLoggedScanReliable {
            lastLoggedScanReliable = true
            lastLoggedScanErrorCode = nil
            log.log("event=ax_scan_recovered")
        }
    }

    private func logSheetDiagnostics(prompt: PromptSnapshot?) {
        if controller.lastSheetScanTruncated, !loggedSheetScanTruncated {
            loggedSheetScanTruncated = true
            log.log(
                "event=sheet_scan_truncated max_nodes=\(PromptLocator.defaultMaxSheetNodes) observed_sheets=\(controller.lastObservedSheetTitles.count)"
            )
        }
        let titles = controller.lastObservedSheetTitles
        guard titles != lastLoggedSheetTitles else { return }
        lastLoggedSheetTitles = titles
        guard !titles.isEmpty else { return }
        let formatted = titles.map { "\"\($0)\"" }.joined(separator: ", ")
        if prompt == nil {
            log.log("event=unrecognized_sheet titles=\(formatted)")
        } else {
            log.log("event=observed_sheets titles=\(formatted)")
        }
    }

    private func uniquePIDs(in connections: [ClientConnection]) -> [pid_t] {
        var seen = Set<pid_t>()
        var result: [pid_t] = []
        for connection in connections where !seen.contains(connection.pid) {
            seen.insert(connection.pid)
            result.append(connection.pid)
        }
        return result
    }

    private func resolveRequesters(pids: [pid_t]) -> [RequesterChain] {
        var result: [RequesterChain] = []
        for pid in pids {
            let chain = chainProvider.chain(for: pid)
            guard !chain.isEmpty else {
                // Client exited between the connection snapshot and the ancestry walk.
                log.log("event=client_gone pid=\(pid) reason=empty_chain")
                continue
            }
            let identity = ProcessIdentity.analyze(chain: chain)
            let matched = policy.matchingRule(for: chain)
            result.append(RequesterChain(pid: pid, chain: chain, identity: identity, matchedRule: matched))
        }
        return result
    }

    private func logRequester(_ requester: RequesterChain) {
        log.log(
            "event=chain_summary pid=\(requester.pid) initiator=\(requester.identity.initiatorValue ?? "none") signature=\(requester.identity.chainSignature.prefix(16)) matched_rule=\(requester.matchedRule?.key ?? "none")"
        )
        for node in requester.chain {
            log.log(
                "chain pid=\(node.pid) ppid=\(node.ppid) exe=\(node.executablePath) title=\(node.processTitle)")
        }
    }

    private func computeStatus() -> Status {
        if !running { return .stopped }
        if !trusted { return .needsAccessibilityPermission }
        if paused { return .paused }
        return .watching
    }

    private func refreshStatus() {
        let newStatus = computeStatus()
        guard newStatus != status else { return }
        status = newStatus
        log.log("event=status status=\(newStatus)")
        let callback = onStatusChange
        deliverToMain { callback?(newStatus) }
    }

    private func updateChromeHealth(_ newHealth: ChromeHealth) {
        guard newHealth != chromeHealth else { return }
        chromeHealth = newHealth
        let callback = onChromeHealthChange
        deliverToMain { callback?(newHealth) }
    }

    private func updateActiveTargets(_ newTargets: [DebugTarget]) {
        guard newTargets != activeDebugTargets else { return }
        activeDebugTargets = newTargets
        let callback = onActiveTargetsChange
        deliverToMain { callback?(newTargets) }
    }
}
