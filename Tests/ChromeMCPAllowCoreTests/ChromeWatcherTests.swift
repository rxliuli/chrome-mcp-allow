import XCTest
@testable import ChromeMCPAllowCore

final class TestAlertBox {
    var asked: [UnknownRequest] = []
    var dismissCount = 0
    var answer: DecisionResponse?
    var autoAnswer = true
    var pending: [(UnknownRequest, (DecisionResponse?) -> Void)] = []

    func ask(_ request: UnknownRequest, completion: @escaping (DecisionResponse?) -> Void) {
        asked.append(request)
        if autoAnswer {
            completion(answer)
        } else {
            pending.append((request, completion))
        }
    }

    func dismiss() {
        dismissCount += 1
    }

    func respondFirst(_ response: DecisionResponse?) {
        let (_, completion) = pending.removeFirst()
        completion(response)
    }
}

final class ChromeWatcherTests: XCTestCase {
    private var tempDir: URL!
    private var policyURL: URL!
    private var log: AppLog!
    private var policy: PolicyStore!
    private var controller: FakePromptController!
    private var lister: FakeConnectionLister!
    private var chains: FakeChainProvider!
    private var alert: TestAlertBox!
    private var watcher: ChromeWatcher!

    private let existing = ClientConnection(pid: 41572, processName: "node", localPort: 58959)
    private let new = ClientConnection(pid: 43489, processName: "node", localPort: 58986)
    private let secondNew = ClientConnection(pid: 52001, processName: "node", localPort: 59111)
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    override func setUp() {
        super.setUp()
        tempDir = makeTempDirectory("watcher")
        policyURL = tempDir.appendingPathComponent("policy.json")
        log = makeLog(in: tempDir)
        policy = PolicyStore(policyURL: policyURL)
        try? policy.load()
        controller = FakePromptController()
        lister = FakeConnectionLister(clients: [existing])
        chains = FakeChainProvider()
        alert = TestAlertBox()
    }

    override func tearDown() {
        watcher?.stopOnQueue()
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    private func startWatcher() {
        watcher = ChromeWatcher(
            controller: controller,
            connections: lister,
            chainProvider: chains,
            policy: policy,
            log: log,
            pollInterval: 3600,
            verifyTimeout: 0.15,
            askUser: alert.ask,
            dismissUserAlert: alert.dismiss,
            deliverToMain: { $0() },
            returnToQueue: { $0() }
        )
        watcher.startOnQueue(scheduleTimer: false)
        watcher.setAccessibilityTrustedOnQueue(true)
    }

    /// First tick without a prompt: existing connections become the baseline.
    private func establishBaseline() {
        controller.clearPrompt()
        lister.clients = [existing]
        watcher.tick(now: t0)
    }

    private func triggerPrompt(with connection: ClientConnection, at time: Date) {
        lister.clients = [existing, connection]
        if controller.prompt == nil {
            controller.showPrompt()
        }
        watcher.tick(now: time)
    }

    private func dismissPrompt(at time: Date) {
        controller.clearPrompt()
        lister.clients = [existing]
        watcher.tick(now: time)
    }

    // MARK: - Core flows

    func testKnownChainAutoAllowsWithoutAlert() throws {
        try policy.add(AllowRule(kind: .processTitle, value: "pi", displayName: "pi"))
        chains.chains[new.pid] = piChain()
        startWatcher()
        establishBaseline()

        triggerPrompt(with: new, at: t0.addingTimeInterval(0.3))

        XCTAssertTrue(alert.asked.isEmpty)
        XCTAssertEqual(controller.pressedActions, [.allow])
        XCTAssertEqual(policy.rules.count, 1)

        let text = logContents(log)
        XCTAssertTrue(text.contains("event=prompt_detected"))
        XCTAssertTrue(text.contains("event=new_clients pids=43489"))
        XCTAssertTrue(text.contains("event=chain_summary pid=43489 initiator=pi"))
        XCTAssertTrue(text.contains("event=auto_allow pids=43489 rules=processTitle:pi generation=1"))
        XCTAssertTrue(text.contains("event=prompt_dismissed action=allow"))
    }

    func testUnknownChainShowsAlertAndAllowOnceApprovesThenForgets() {
        alert.answer = .allowOnce
        chains.chains[new.pid] = detachedChain(mcpPID: new.pid, triggerPID: 43488)
        startWatcher()
        establishBaseline()

        triggerPrompt(with: new, at: t0.addingTimeInterval(0.3))

        XCTAssertEqual(alert.asked.count, 1)
        XCTAssertEqual(alert.asked.first?.requesters.map(\.pid), [new.pid])
        XCTAssertEqual(alert.asked.first?.requesters.first?.chain.last?.pid, 1)
        XCTAssertEqual(controller.pressedActions, [.allow])
        XCTAssertTrue(policy.rules.isEmpty)
        XCTAssertNil(policy.matchingRule(for: detachedChain()))
        XCTAssertFalse(FileManager.default.fileExists(atPath: policyURL.path))

        let text = logContents(log)
        XCTAssertTrue(text.contains("event=alert_requested unknown_pids=43489 generation=1"))
        XCTAssertTrue(text.contains("event=decision_allow_once"))
        XCTAssertTrue(text.contains("event=prompt_dismissed action=allow"))

        // Prompt gone → session resets; a later identical chain asks again (allow-once is not remembered).
        dismissPrompt(at: t0.addingTimeInterval(1.0))
        alert.answer = .deny
        triggerPrompt(with: new, at: t0.addingTimeInterval(1.3))
        XCTAssertEqual(alert.asked.count, 2)
    }

    func testAlwaysAllowPersistsAndNextIdenticalChainAutoAllows() throws {
        alert.answer = .alwaysAllow()
        chains.chains[new.pid] = detachedChain(mcpPID: new.pid, triggerPID: 43488)
        startWatcher()
        establishBaseline()

        triggerPrompt(with: new, at: t0.addingTimeInterval(0.3))

        XCTAssertEqual(alert.asked.count, 1)
        XCTAssertEqual(controller.pressedActions, [.allow])
        XCTAssertEqual(policy.rules.count, 1)
        XCTAssertEqual(policy.rules.first?.kind, .chainSignature)

        let reloaded = PolicyStore(policyURL: policyURL)
        try reloaded.load()
        XCTAssertEqual(reloaded.rules.count, 1)

        // Prompt dismissed, connection closes.
        dismissPrompt(at: t0.addingTimeInterval(1.0))

        // Second connection from the same runtime chain: auto-approved, no alert.
        chains.chains[secondNew.pid] = detachedChain(mcpPID: secondNew.pid, triggerPID: 52000)
        triggerPrompt(with: secondNew, at: t0.addingTimeInterval(1.3))

        XCTAssertEqual(alert.asked.count, 1, "second connection must not raise an alert")
        XCTAssertEqual(controller.pressedActions, [.allow, .allow])
        XCTAssertEqual(policy.rules.count, 1)
        let text = logContents(log)
        XCTAssertTrue(text.contains("event=auto_allow pids=52001 rules=chainSignature:"))
    }

    func testDenyPressesCancelAndKeepsPolicyEmpty() {
        alert.answer = .deny
        chains.chains[new.pid] = detachedChain(mcpPID: new.pid, triggerPID: 43488)
        startWatcher()
        establishBaseline()

        triggerPrompt(with: new, at: t0.addingTimeInterval(0.3))

        XCTAssertEqual(alert.asked.count, 1)
        XCTAssertEqual(controller.pressedActions, [.cancel])
        XCTAssertTrue(policy.rules.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: policyURL.path))
        let text = logContents(log)
        XCTAssertTrue(text.contains("event=decision_deny"))
        XCTAssertTrue(text.contains("event=press action=cancel attempt=1 result=pressed"))
        XCTAssertTrue(text.contains("event=prompt_dismissed action=cancel"))
    }

    func testNoNewClientDoesNotActOrAskAndLogsOnce() {
        startWatcher()
        establishBaseline()

        controller.showPrompt()
        lister.clients = [existing]
        watcher.tick(now: t0.addingTimeInterval(0.3))
        watcher.tick(now: t0.addingTimeInterval(0.6))

        XCTAssertTrue(controller.pressedActions.isEmpty)
        XCTAssertTrue(alert.asked.isEmpty)
        let text = logContents(log)
        let occurrences = text.components(separatedBy: "event=no_new_client").count - 1
        XCTAssertEqual(occurrences, 1)
        XCTAssertTrue(text.contains("event=prompt_detected"))
    }

    /// Connection seen one tick before the prompt becomes visible must still be treated as the
    /// requester (the tracker keeps it "pending", not baseline).
    func testConnectionSeenBeforePromptIsAttributedToRequester() throws {
        try policy.add(AllowRule(kind: .processTitle, value: "pi", displayName: "pi"))
        chains.chains[new.pid] = piChain()
        startWatcher()
        establishBaseline()

        // Prompt not visible yet, but the connection is already established.
        lister.clients = [existing, new]
        watcher.tick(now: t0.addingTimeInterval(0.3))
        XCTAssertTrue(controller.pressedActions.isEmpty)

        // Next tick: Chrome's prompt is visible.
        controller.showPrompt()
        watcher.tick(now: t0.addingTimeInterval(0.6))

        XCTAssertTrue(alert.asked.isEmpty)
        XCTAssertEqual(controller.pressedActions, [.allow])
        XCTAssertTrue(logContents(log).contains("event=auto_allow pids=43489"))
    }

    func testDuplicateAlertNotShownWhileDecisionPending() {
        alert.autoAnswer = false
        chains.chains[new.pid] = detachedChain(mcpPID: new.pid, triggerPID: 43488)
        startWatcher()
        establishBaseline()

        triggerPrompt(with: new, at: t0.addingTimeInterval(0.3))
        XCTAssertEqual(alert.asked.count, 1)
        XCTAssertTrue(controller.pressedActions.isEmpty)

        // Further ticks with the same prompt must not raise another alert.
        watcher.tick(now: t0.addingTimeInterval(0.6))
        watcher.tick(now: t0.addingTimeInterval(0.9))
        XCTAssertEqual(alert.asked.count, 1)

        // User chooses Deny.
        alert.respondFirst(.deny)
        XCTAssertEqual(alert.asked.count, 1)
        XCTAssertEqual(controller.pressedActions, [.cancel])
        XCTAssertTrue(logContents(log).contains("event=decision_deny"))
    }

    func testPromptVanishingWhileAlertPendingDismissesAlertAndIgnoresLateDecision() {
        alert.autoAnswer = false
        chains.chains[new.pid] = detachedChain(mcpPID: new.pid, triggerPID: 43488)
        startWatcher()
        establishBaseline()

        triggerPrompt(with: new, at: t0.addingTimeInterval(0.3))
        XCTAssertEqual(alert.asked.count, 1)

        // Prompt disappears (e.g. user answered Chrome directly).
        dismissPrompt(at: t0.addingTimeInterval(0.6))
        XCTAssertEqual(alert.dismissCount, 1)
        XCTAssertTrue(logContents(log).contains("event=prompt_vanished_before_decision"))

        // A late answer from the dismissed alert must not press anything.
        alert.respondFirst(.allowOnce)
        XCTAssertTrue(controller.pressedActions.isEmpty)
        XCTAssertTrue(logContents(log).contains("event=decision_discarded"))
    }

    /// F12: the app's alert-busy path calls completion(nil); the session must not stay wedged.
    func testNilDecisionDiscardsAndAllowsReAlert() {
        alert.autoAnswer = false
        chains.chains[new.pid] = detachedChain(mcpPID: new.pid, triggerPID: 43488)
        startWatcher()
        establishBaseline()

        triggerPrompt(with: new, at: t0.addingTimeInterval(0.3))
        XCTAssertEqual(alert.asked.count, 1)

        // Simulates presentAlert's busy path: completion(nil) without a user decision.
        alert.respondFirst(nil)
        XCTAssertTrue(controller.pressedActions.isEmpty)
        let text = logContents(log)
        XCTAssertTrue(text.contains("event=decision_discarded reason=no_decision"))

        // Session is idle again, so the still-visible prompt is presented again next tick.
        watcher.tick(now: t0.addingTimeInterval(0.6))
        XCTAssertEqual(alert.asked.count, 2)
        XCTAssertTrue(controller.pressedActions.isEmpty)
    }

    // MARK: - F1: prompt identity across session transitions

    func testPromptChangedWhileAlertPendingDismissesAlertAndReEvaluates() {
        alert.autoAnswer = false
        chains.chains[new.pid] = detachedChain(mcpPID: new.pid, triggerPID: 43488)
        startWatcher()
        establishBaseline()

        triggerPrompt(with: new, at: t0.addingTimeInterval(0.3))
        XCTAssertEqual(alert.asked.count, 1)
        XCTAssertEqual(alert.asked.first?.prompt.generation, 1)

        // Prompt A is replaced by prompt B while the alert is still open.
        controller.showPrompt()
        watcher.tick(now: t0.addingTimeInterval(0.6))
        XCTAssertEqual(alert.dismissCount, 1)
        XCTAssertTrue(logContents(log).contains("event=prompt_changed_before_decision expected_generation=1 current_generation=2"))

        // Late answer for alert A is discarded and never presses prompt B.
        alert.respondFirst(.allowOnce)
        XCTAssertTrue(controller.pressedActions.isEmpty)

        // Next tick re-evaluates prompt B and asks again for its own generation.
        watcher.tick(now: t0.addingTimeInterval(0.9))
        XCTAssertEqual(alert.asked.count, 2)
        XCTAssertEqual(alert.asked.last?.prompt.generation, 2)
    }

    func testNewPromptAfterActionIsEvaluatedSeparately() throws {
        try policy.add(AllowRule(kind: .processTitle, value: "pi", displayName: "pi"))
        chains.chains[new.pid] = piChain()
        chains.chains[secondNew.pid] = piChain()
        startWatcher()
        establishBaseline()

        triggerPrompt(with: new, at: t0.addingTimeInterval(0.3))
        XCTAssertEqual(controller.pressedActions, [.allow])
        XCTAssertEqual(logContents(log).components(separatedBy: "event=auto_allow").count - 1, 1)

        // Prompt B (new generation) appears immediately with another requester.
        lister.clients = [existing, secondNew]
        controller.showPrompt()
        watcher.tick(now: t0.addingTimeInterval(0.6))
        watcher.tick(now: t0.addingTimeInterval(0.9))

        XCTAssertEqual(controller.pressedActions, [.allow, .allow])
        XCTAssertEqual(alert.asked.count, 0)
        let text = logContents(log)
        XCTAssertEqual(text.components(separatedBy: "event=auto_allow").count - 1, 2)
        XCTAssertTrue(text.contains("event=prompt_detected") && text.contains("generation=2"))
    }

    // MARK: - F2: no probes while paused/untrusted/Chrome absent; baseline reset on resume

    func testPausedAndUntrustedDoNotProbeAxOrConnections() {
        startWatcher()
        establishBaseline()

        watcher.setPausedOnQueue(true)
        let promptReads = controller.currentPromptCalls
        let lsofCalls = lister.listCalls
        let chromeChecks = controller.chromeRunningCalls
        watcher.tick(now: t0.addingTimeInterval(0.3))
        XCTAssertEqual(controller.currentPromptCalls, promptReads, "paused tick must not read AX")
        XCTAssertEqual(lister.listCalls, lsofCalls, "paused tick must not run lsof")
        XCTAssertEqual(controller.chromeRunningCalls, chromeChecks, "paused tick must not even query Chrome")

        watcher.setPausedOnQueue(false)
        watcher.setAccessibilityTrustedOnQueue(false)
        let promptReads2 = controller.currentPromptCalls
        let lsofCalls2 = lister.listCalls
        watcher.tick(now: t0.addingTimeInterval(0.6))
        XCTAssertEqual(controller.currentPromptCalls, promptReads2, "untrusted tick must not read AX")
        XCTAssertEqual(lister.listCalls, lsofCalls2, "untrusted tick must not run lsof")

        // Resume: first tick resets the baseline once, then normal polling resumes.
        watcher.setAccessibilityTrustedOnQueue(true)
        let promptReads3 = controller.currentPromptCalls
        let lsofCalls3 = lister.listCalls
        watcher.tick(now: t0.addingTimeInterval(0.9))
        XCTAssertEqual(controller.currentPromptCalls, promptReads3 + 1)
        XCTAssertEqual(lister.listCalls, lsofCalls3 + 1)
        XCTAssertTrue(logContents(log).contains("event=baseline_reset"))
        watcher.tick(now: t0.addingTimeInterval(1.2))
        XCTAssertEqual(controller.currentPromptCalls, promptReads3 + 2)
        XCTAssertEqual(lister.listCalls, lsofCalls3 + 2)
    }

    func testChromeNotRunningSkipsAxAndConnectionProbes() throws {
        try policy.add(AllowRule(kind: .processTitle, value: "pi", displayName: "pi"))
        startWatcher()
        establishBaseline()

        controller.chromeRunning = false
        let promptReads = controller.currentPromptCalls
        let lsofCalls = lister.listCalls
        let chromeChecks = controller.chromeRunningCalls
        watcher.tick(now: t0.addingTimeInterval(0.3))
        XCTAssertEqual(controller.chromeRunningCalls, chromeChecks + 1)
        XCTAssertEqual(controller.currentPromptCalls, promptReads, "no Chrome → no AX prompt scan")
        XCTAssertEqual(lister.listCalls, lsofCalls, "no Chrome → no lsof")

        // Chrome starts again with a prompt already visible: first tick re-baselines without
        // acting on connections that predate our watch.
        controller.chromeRunning = true
        chains.chains[new.pid] = piChain()
        lister.clients = [existing, new]
        controller.showPrompt()
        watcher.tick(now: t0.addingTimeInterval(0.6))
        XCTAssertTrue(controller.pressedActions.isEmpty)
        XCTAssertTrue(alert.asked.isEmpty)

        watcher.tick(now: t0.addingTimeInterval(0.9))
        XCTAssertTrue(controller.pressedActions.isEmpty, "existing connection is baseline after reset")
        XCTAssertTrue(alert.asked.isEmpty)
        XCTAssertTrue(logContents(log).contains("event=no_new_client"))
    }

    func testPausedDoesNotActAndResetsBaselineOnResume() {
        chains.chains[new.pid] = piChain()
        startWatcher()
        establishBaseline()

        watcher.setPausedOnQueue(true)
        XCTAssertEqual(watcher.status, .paused)

        triggerPrompt(with: new, at: t0.addingTimeInterval(0.3))
        XCTAssertTrue(controller.pressedActions.isEmpty)
        XCTAssertTrue(alert.asked.isEmpty)
        XCTAssertFalse(logContents(log).contains("event=prompt_detected"))

        // Resume while the same prompt is still on screen: the first tick resets the baseline
        // to the current connections, so nothing is attributed or acted on.
        watcher.setPausedOnQueue(false)
        XCTAssertEqual(watcher.status, .watching)
        watcher.tick(now: t0.addingTimeInterval(0.6))
        XCTAssertTrue(controller.pressedActions.isEmpty)
        XCTAssertTrue(alert.asked.isEmpty)
        XCTAssertTrue(logContents(log).contains("event=baseline_reset"))
        watcher.tick(now: t0.addingTimeInterval(0.9))
        XCTAssertTrue(controller.pressedActions.isEmpty)
        XCTAssertTrue(alert.asked.isEmpty)
        XCTAssertTrue(logContents(log).contains("event=no_new_client"))
    }

    // MARK: - F5/F6: late prompts and late connections

    func testPromptAppearingAfterConnectionPromotedIsAttributed() throws {
        try policy.add(AllowRule(kind: .processTitle, value: "pi", displayName: "pi"))
        chains.chains[new.pid] = piChain()
        startWatcher()
        establishBaseline()

        // Connection appears without a prompt; after settleInterval it is promoted to baseline.
        lister.clients = [existing, new]
        watcher.tick(now: t0.addingTimeInterval(0.3))
        watcher.tick(now: t0.addingTimeInterval(2.0))

        // Prompt only becomes visible later (busy Chrome / queued prompt).
        controller.showPrompt()
        watcher.tick(now: t0.addingTimeInterval(2.2))

        XCTAssertTrue(alert.asked.isEmpty)
        XCTAssertEqual(controller.pressedActions, [.allow])
        XCTAssertTrue(logContents(log).contains("event=auto_allow pids=43489 rules=processTitle:pi"))
    }

    func testLateConnectionAttributedWhilePromptStillVisible() throws {
        try policy.add(AllowRule(kind: .processTitle, value: "pi", displayName: "pi"))
        chains.chains[new.pid] = piChain()
        startWatcher()
        establishBaseline()

        // Prompt visible with no new client → ignored for now.
        controller.showPrompt()
        watcher.tick(now: t0.addingTimeInterval(0.3))
        XCTAssertTrue(logContents(log).contains("event=no_new_client"))
        XCTAssertTrue(controller.pressedActions.isEmpty)

        // A client connects while the same prompt is still on screen: it is attributed.
        lister.clients = [existing, new]
        watcher.tick(now: t0.addingTimeInterval(0.6))

        XCTAssertEqual(controller.pressedActions, [.allow])
        let text = logContents(log)
        XCTAssertTrue(text.contains("event=late_client_attributed pids=43489 generation=1"))
        XCTAssertTrue(text.contains("event=auto_allow pids=43489"))
    }

    // MARK: - F8: unresolvable chains are dropped

    func testRequesterWithEmptyChainIsDroppedAndRetriedWhenResolvable() {
        alert.answer = .alwaysAllow()
        chains.chains[new.pid] = []  // client vanished / sysctl could not resolve it
        startWatcher()
        establishBaseline()

        triggerPrompt(with: new, at: t0.addingTimeInterval(0.3))
        XCTAssertTrue(alert.asked.isEmpty, "no alert with an empty chain")
        XCTAssertTrue(controller.pressedActions.isEmpty)
        XCTAssertTrue(policy.rules.isEmpty, "no empty-hash rule")
        let text = logContents(log)
        XCTAssertTrue(text.contains("event=client_gone pid=43489 reason=empty_chain"))
        XCTAssertTrue(text.contains("event=no_new_client reason=clients_gone"))

        // Prompt is still visible; once the chain is resolvable the same prompt is attributed
        // (also exercises F6 late attribution).
        chains.chains[new.pid] = detachedChain(mcpPID: new.pid, triggerPID: 43488)
        watcher.tick(now: t0.addingTimeInterval(0.6))
        XCTAssertEqual(alert.asked.count, 1)
        XCTAssertEqual(controller.pressedActions, [.allow])
        XCTAssertEqual(policy.rules.count, 1)
        XCTAssertEqual(policy.rules.first?.kind, .chainSignature)
    }

    // MARK: - F4: sheet diagnostics

    func testObservedAndUnrecognizedSheetTitlesAreLogged() throws {
        try policy.add(AllowRule(kind: .processTitle, value: "pi", displayName: "pi"))
        chains.chains[new.pid] = piChain()
        startWatcher()
        establishBaseline()

        // A sheet whose title the matcher does not recognize (and no prompt) is logged once.
        controller.lastObservedSheetTitles = ["Some unrelated sheet"]
        watcher.tick(now: t0.addingTimeInterval(0.3))
        XCTAssertTrue(logContents(log).contains("event=unrecognized_sheet titles=\"Some unrelated sheet\""))
        watcher.tick(now: t0.addingTimeInterval(0.45))
        XCTAssertEqual(
            logContents(log).components(separatedBy: "event=unrecognized_sheet").count - 1, 1)

        // Recognized prompt: observed titles + generation + match kind are logged.
        controller.lastObservedSheetTitles = ["Allow remote debugging?"]
        controller.showPrompt(matchKind: .structure)
        lister.clients = [existing, new]
        watcher.tick(now: t0.addingTimeInterval(0.6))
        let text = logContents(log)
        XCTAssertTrue(text.contains("event=observed_sheets titles=\"Allow remote debugging?\""))
        XCTAssertTrue(text.contains("generation=1 match=structure"))
    }

    func testTruncatedSheetScanIsLoggedOnce() {
        startWatcher()
        establishBaseline()
        controller.lastSheetScanTruncated = true
        watcher.tick(now: t0.addingTimeInterval(0.3))
        watcher.tick(now: t0.addingTimeInterval(0.6))
        let text = logContents(log)
        XCTAssertEqual(text.components(separatedBy: "event=sheet_scan_truncated").count - 1, 1)
    }

    // MARK: - Status

    func testStatusTransitions() {
        var observed: [ChromeWatcher.Status] = []
        watcher = ChromeWatcher(
            controller: controller,
            connections: lister,
            chainProvider: chains,
            policy: policy,
            log: log,
            askUser: alert.ask,
            dismissUserAlert: alert.dismiss,
            deliverToMain: { $0() },
            returnToQueue: { $0() }
        )
        watcher.onStatusChange = { observed.append($0) }
        watcher.startOnQueue(scheduleTimer: false)
        XCTAssertEqual(watcher.status, .needsAccessibilityPermission)
        watcher.setAccessibilityTrustedOnQueue(true)
        XCTAssertEqual(watcher.status, .watching)
        watcher.setPausedOnQueue(true)
        XCTAssertEqual(watcher.status, .paused)
        watcher.setPausedOnQueue(false)
        XCTAssertEqual(watcher.status, .watching)
        watcher.setAccessibilityTrustedOnQueue(false)
        XCTAssertEqual(watcher.status, .needsAccessibilityPermission)
        watcher.setAccessibilityTrustedOnQueue(true)
        watcher.stopOnQueue()
        XCTAssertEqual(watcher.status, .stopped)
        XCTAssertEqual(
            observed,
            [.needsAccessibilityPermission, .watching, .paused, .watching, .needsAccessibilityPermission, .watching, .stopped])
    }

    func testTimerSuspendsWhenIdlePausedUntrustedOrChromeClosed() {
        watcher = ChromeWatcher(
            controller: controller,
            connections: lister,
            chainProvider: chains,
            policy: policy,
            log: log,
            pollInterval: 3600,
            verifyTimeout: 0.15,
            askUser: alert.ask,
            dismissUserAlert: alert.dismiss,
            deliverToMain: { $0() },
            returnToQueue: { $0() }
        )
        watcher.startOnQueue(scheduleTimer: true)
        XCTAssertFalse(watcher.isTimerActive, "untrusted watcher must not keep a live timer")

        watcher.setAccessibilityTrustedOnQueue(true)
        XCTAssertTrue(watcher.isTimerActive, "trusted + running + Chrome active arms timer")

        watcher.setPausedOnQueue(true)
        XCTAssertFalse(watcher.isTimerActive, "paused watcher cancels timer")

        watcher.setPausedOnQueue(false)
        XCTAssertTrue(watcher.isTimerActive)

        watcher.setChromeRunningOnQueue(false)
        XCTAssertFalse(watcher.isTimerActive, "closing Chrome cancels timer")
        XCTAssertEqual(watcher.chromeHealth, .chromeNotRunning)

        watcher.setChromeRunningOnQueue(true)
        XCTAssertTrue(watcher.isTimerActive, "relaunching Chrome re-arms timer")

        watcher.stopOnQueue()
        XCTAssertFalse(watcher.isTimerActive)
    }

    func testActivityAndChromeHealthCallbacksFire() throws {
        var activities: [WatcherActivity] = []
        var healthUpdates: [ChromeHealth] = []
        try policy.add(AllowRule(kind: .processTitle, value: "pi", displayName: "pi"))
        chains.chains[new.pid] = piChain()

        final class PortAwareLister: ConnectionListing {
            var clients: [ClientConnection] = []
            var listening: Bool = false
            func establishedClients() -> [ClientConnection] { clients }
            func isDebugPortListening() -> Bool? { listening }
        }
        let portLister = PortAwareLister()
        portLister.clients = [existing]

        watcher = ChromeWatcher(
            controller: controller,
            connections: portLister,
            chainProvider: chains,
            policy: policy,
            log: log,
            pollInterval: 3600,
            verifyTimeout: 0.15,
            askUser: alert.ask,
            dismissUserAlert: alert.dismiss,
            deliverToMain: { $0() },
            returnToQueue: { $0() }
        )
        watcher.onActivity = { activities.append($0) }
        watcher.onChromeHealthChange = { healthUpdates.append($0) }
        watcher.startOnQueue(scheduleTimer: false)
        watcher.setAccessibilityTrustedOnQueue(true)

        // Port inactive on first tick
        watcher.tick(now: t0)
        XCTAssertEqual(watcher.chromeHealth, .debugPortInactive)

        // Port active + known prompt auto-allowed
        portLister.listening = true
        portLister.clients = [existing, new]
        controller.showPrompt()
        watcher.tick(now: t0.addingTimeInterval(0.3))

        XCTAssertEqual(watcher.chromeHealth, .watching)
        XCTAssertEqual(healthUpdates, [.debugPortInactive, .watching])
        XCTAssertEqual(activities.count, 1)
        XCTAssertEqual(activities.first?.kind, .autoAllowed)
        XCTAssertEqual(activities.first?.summary, "pi")
    }

    func testSharedPolicyAutoAllowsChromeDevOnDynamicPortAndIsolatesOtherChannel() throws {
        var activities: [WatcherActivity] = []
        var targetUpdates: [[DebugTarget]] = []
        try policy.add(AllowRule(kind: .processTitle, value: "pi", displayName: "pi"))

        let stablePID: pid_t = 79082
        let devPID: pid_t = 52600
        let stableBaseline = ClientConnection(
            pid: 41572, processName: "node", localPort: 50001, remotePort: 9222, serverPID: stablePID)
        let stableUnknown = ClientConnection(
            pid: 38880, processName: "node", localPort: 50002, remotePort: 9222, serverPID: stablePID)
        let devKnown = ClientConnection(
            pid: 52596, processName: "node", localPort: 60456, remotePort: 60157, serverPID: devPID)
        chains.chains[devKnown.pid] = piChain()
        chains.chains[stableUnknown.pid] = detachedChain(mcpPID: stableUnknown.pid, triggerPID: 38879)

        final class MultiChannelLister: ConnectionListing {
            var clients: [ClientConnection] = []
            var targets: [DebugTarget] = []
            func establishedClients() -> [ClientConnection] { clients }
            func isDebugPortListening() -> Bool? { !targets.isEmpty }
            func activeDebugTargets() -> [DebugTarget] { targets }
        }
        let multiLister = MultiChannelLister()
        multiLister.clients = [stableBaseline]
        multiLister.targets = [
            DebugTarget(chromePID: stablePID, bundleIdentifier: ChromeChannel.stable.bundleIdentifier, displayName: "Google Chrome", port: 9222),
            DebugTarget(chromePID: devPID, bundleIdentifier: ChromeChannel.dev.bundleIdentifier, displayName: "Google Chrome Dev", port: 60157),
        ]

        watcher = ChromeWatcher(
            controller: controller,
            connections: multiLister,
            chainProvider: chains,
            policy: policy,
            log: log,
            pollInterval: 3600,
            verifyTimeout: 0.15,
            askUser: alert.ask,
            dismissUserAlert: alert.dismiss,
            deliverToMain: { $0() },
            returnToQueue: { $0() }
        )
        watcher.onActivity = { activities.append($0) }
        watcher.onActiveTargetsChange = { targetUpdates.append($0) }
        watcher.startOnQueue(scheduleTimer: false)
        watcher.setAccessibilityTrustedOnQueue(true)

        // Baseline tick with Stable's existing client.
        watcher.tick(now: t0)
        XCTAssertEqual(targetUpdates.last?.count, 2)

        // Both an unknown Stable client and a known Dev client connect; Dev shows a prompt.
        multiLister.clients = [stableBaseline, stableUnknown, devKnown]
        controller.showPrompt(
            chromePID: devPID,
            chromeBundleIdentifier: ChromeChannel.dev.bundleIdentifier,
            chromeDisplayName: ChromeChannel.dev.displayName)
        watcher.tick(now: t0.addingTimeInterval(0.3))

        // Shared allowlist auto-approves Dev without being polluted by Stable's unknown client.
        XCTAssertTrue(alert.asked.isEmpty)
        XCTAssertEqual(controller.pressedActions, [.allow])
        XCTAssertEqual(activities.count, 1)
        XCTAssertEqual(activities.first?.kind, .autoAllowed)
        XCTAssertEqual(activities.first?.summary, "pi")
        XCTAssertTrue(activities.first?.detail?.contains("Google Chrome Dev (:60157)") ?? false)
        let text = logContents(log)
        XCTAssertTrue(text.contains("bundle_id=com.google.Chrome.dev"))
        XCTAssertTrue(text.contains("ports=60157"))
        XCTAssertTrue(text.contains("event=auto_allow pids=52596 rules=processTitle:pi"))
    }

    func testUnknownClientOnChromeDevCarriesChannelAndDynamicPort() {
        let devPID: pid_t = 52600
        let devUnknown = ClientConnection(
            pid: 52596, processName: "node", localPort: 60456, remotePort: 60157, serverPID: devPID)
        chains.chains[devUnknown.pid] = detachedChain(mcpPID: devUnknown.pid, triggerPID: 52595)
        alert.answer = .allowOnce

        startWatcher()
        establishBaseline()

        lister.clients = [existing, devUnknown]
        controller.showPrompt(
            chromePID: devPID,
            chromeBundleIdentifier: ChromeChannel.dev.bundleIdentifier,
            chromeDisplayName: ChromeChannel.dev.displayName)
        watcher.tick(now: t0.addingTimeInterval(0.3))

        XCTAssertEqual(alert.asked.count, 1)
        XCTAssertEqual(alert.asked.first?.prompt.chromeBundleIdentifier, "com.google.Chrome.dev")
        XCTAssertEqual(alert.asked.first?.prompt.chromeDisplayName, "Google Chrome Dev")
        XCTAssertEqual(alert.asked.first?.debugPort, 60157)
        XCTAssertEqual(controller.pressedActions, [.allow])
    }

    func testAlwaysAllowWithSelectedAncestorRuleAutoAllowsSubsequentConnectionsUnderSameParent() throws {
        var activities: [WatcherActivity] = []
        let pythonExe = "/opt/homebrew/Cellar/python@3.15/3.15.3/Frameworks/Python.framework/Versions/3.15/Resources/Python.app/Contents/MacOS/Python"
        let bridgeExe = "/Applications/Imp Agent.app/Contents/MacOS/ImpAgentBridge"
        let impAgentExe = "/Applications/Imp Agent.app/Contents/MacOS/Imp Agent"

        let firstChain = [
            node(new.pid, 61000, exe: pythonExe, title: pythonExe),
            node(61000, 60500, exe: nodeExecutable, title: nodeExecutable),
            node(60500, 60100, exe: bridgeExe, title: bridgeExe),
            node(60100, 1, exe: impAgentExe, title: impAgentExe),
            launchdNode,
        ]
        // User overrides default ImpAgentBridge and chooses parent Imp Agent.
        let parentRule = try XCTUnwrap(ProcessIdentity.rule(for: firstChain[3]))
        alert.answer = .alwaysAllow(rules: [parentRule])
        chains.chains[new.pid] = firstChain

        startWatcher()
        watcher.onActivity = { activities.append($0) }
        establishBaseline()

        triggerPrompt(with: new, at: t0.addingTimeInterval(0.3))
        XCTAssertEqual(alert.asked.count, 1)
        XCTAssertEqual(controller.pressedActions, [.allow])
        XCTAssertEqual(policy.rules.count, 1)
        XCTAssertEqual(policy.rules.first?.value, impAgentExe)
        XCTAssertEqual(activities.last?.kind, .alwaysAllowed)
        XCTAssertEqual(activities.last?.summary, "Imp Agent")

        dismissPrompt(at: t0.addingTimeInterval(1.0))

        // Second connection from a different child spawned under Imp Agent auto-allows!
        let secondChain = [
            node(secondNew.pid, 60100, exe: "/Users/rxliuli/.local/bin/other-helper", title: "other-helper"),
            node(60100, 1, exe: impAgentExe, title: impAgentExe),
            launchdNode,
        ]
        chains.chains[secondNew.pid] = secondChain
        triggerPrompt(with: secondNew, at: t0.addingTimeInterval(1.3))

        XCTAssertEqual(alert.asked.count, 1, "subsequent connection under Imp Agent must auto-allow")
        XCTAssertEqual(controller.pressedActions, [.allow, .allow])
        XCTAssertEqual(activities.last?.kind, .autoAllowed)
        XCTAssertEqual(activities.last?.summary, "Imp Agent")
    }

    // MARK: - Display sleep, system sleep, screen lock, and AX failure handling

    /// Regression test for issue #3: client connects while lid is closed (display asleep),
    /// system sleeps for 20s, and prompt becomes visible right after lid reopens.
    func testConnectionDuringDisplaySleepAndSystemSleepAutoApprovesOnWake() throws {
        try policy.add(AllowRule(kind: .executablePath, value: agyExecutable, displayName: "agy"))
        chains.chains[new.pid] = agyChain()
        startWatcher()
        establishBaseline()

        // 20:32:19 — Lid closes (display turns off).
        watcher.setDisplayAsleepOnQueue(true, now: t0.addingTimeInterval(1.0))

        // 20:32:22 ~ 20:32:24 — Client connects while display is off; AX returns no prompt.
        // Even if ticks/nudges fire during display sleep, connection must NOT settle into baseline.
        lister.clients = [existing, new]
        controller.clearPrompt()
        watcher.tick(now: t0.addingTimeInterval(4.0))
        watcher.tick(now: t0.addingTimeInterval(6.0))

        // 20:32:24 ~ 20:32:43 — System enters clamshell sleep for 20 seconds.
        watcher.setSystemSleepingOnQueue(true, now: t0.addingTimeInterval(6.0))
        watcher.tick(now: t0.addingTimeInterval(26.0))

        // 20:32:43 — Lid opens: system wakes and display turns on.
        let tWake = t0.addingTimeInterval(26.0)
        watcher.setSystemSleepingOnQueue(false, now: tWake)
        watcher.setDisplayAsleepOnQueue(false, now: tWake)

        // 20:32:44 — Prompt becomes visible on wake → client is attributed and auto-approved.
        controller.showPrompt()
        watcher.tick(now: tWake.addingTimeInterval(0.3))

        XCTAssertTrue(alert.asked.isEmpty)
        XCTAssertEqual(controller.pressedActions, [.allow])
        let text = logContents(log)
        XCTAssertFalse(text.contains("event=no_new_client"))
        XCTAssertTrue(text.contains("event=auto_allow pids=43489 rules=executablePath:\(agyExecutable)"))
        XCTAssertTrue(text.contains("event=environment_state reason=display_sleep suspended=true"))
        XCTAssertTrue(text.contains("event=environment_state reason=display_wake suspended=false"))
    }

    func testConnectionBeforeSleepRemainsAttributableAfterLongSleepWhenPromptAppearsAfterWake() throws {
        try policy.add(AllowRule(kind: .processTitle, value: "pi", displayName: "pi"))
        chains.chains[new.pid] = piChain()
        startWatcher()
        establishBaseline()

        // Client connects 1.0s before display sleeps; Chrome hasn't exposed the sheet yet.
        lister.clients = [existing, new]
        watcher.tick(now: t0.addingTimeInterval(0.3))

        // Display sleeps and system sleeps for 60s.
        watcher.setDisplayAsleepOnQueue(true, now: t0.addingTimeInterval(1.3))
        watcher.setSystemSleepingOnQueue(true, now: t0.addingTimeInterval(2.0))

        let tWake = t0.addingTimeInterval(62.0)
        watcher.setSystemSleepingOnQueue(false, now: tWake)
        watcher.setDisplayAsleepOnQueue(false, now: tWake)

        // First tick after wake (0.2s): sheet still not exposed yet; must not prematurely settle.
        watcher.tick(now: tWake.addingTimeInterval(0.2))
        XCTAssertTrue(controller.pressedActions.isEmpty)

        // Sheet becomes visible 0.5s after wake → auto-approved.
        controller.showPrompt()
        watcher.tick(now: tWake.addingTimeInterval(0.5))

        XCTAssertTrue(alert.asked.isEmpty)
        XCTAssertEqual(controller.pressedActions, [.allow])
    }

    func testRecentlyPromotedConnectionSurvivesLongSleepAndAutoApprovesOnWake() throws {
        try policy.add(AllowRule(kind: .processTitle, value: "pi", displayName: "pi"))
        chains.chains[new.pid] = piChain()
        startWatcher()
        establishBaseline()

        // Client connects and settles into baseline 0.5s before sleep.
        lister.clients = [existing, new]
        watcher.tick(now: t0.addingTimeInterval(0.3))
        watcher.tick(now: t0.addingTimeInterval(2.0))

        watcher.setDisplayAsleepOnQueue(true, now: t0.addingTimeInterval(2.5))
        watcher.setSystemSleepingOnQueue(true, now: t0.addingTimeInterval(3.0))

        // Wakes 120s later; prompt appears 1.0s after wake (1.5s active time since promotion <= 5.0s).
        let tWake = t0.addingTimeInterval(123.0)
        watcher.setSystemSleepingOnQueue(false, now: tWake)
        watcher.setDisplayAsleepOnQueue(false, now: tWake)

        controller.showPrompt()
        watcher.tick(now: tWake.addingTimeInterval(1.0))

        XCTAssertTrue(alert.asked.isEmpty)
        XCTAssertEqual(controller.pressedActions, [.allow])
        XCTAssertTrue(logContents(log).contains("event=auto_allow pids=43489"))
    }

    func testScreenLockSuspendsPollingAndAutoApprovesOnUnlock() throws {
        try policy.add(AllowRule(kind: .processTitle, value: "pi", displayName: "pi"))
        chains.chains[new.pid] = piChain()
        startWatcher()
        establishBaseline()

        watcher.setScreenLockedOnQueue(true, now: t0.addingTimeInterval(1.0))
        let promptReadsBefore = controller.currentPromptCalls
        let listerCallsBefore = lister.listCalls

        lister.clients = [existing, new]
        controller.showPrompt()
        watcher.tick(now: t0.addingTimeInterval(10.0))
        XCTAssertEqual(controller.currentPromptCalls, promptReadsBefore, "locked screen must not poll AX")
        XCTAssertEqual(lister.listCalls, listerCallsBefore, "locked screen must not scan connections")
        XCTAssertTrue(controller.pressedActions.isEmpty)

        // Screen unlocks 5 minutes later → immediate tick attributes and auto-approves without baseline reset.
        let tUnlock = t0.addingTimeInterval(301.0)
        watcher.setScreenLockedOnQueue(false, now: tUnlock)
        watcher.tick(now: tUnlock)

        XCTAssertTrue(alert.asked.isEmpty)
        XCTAssertEqual(controller.pressedActions, [.allow])
    }

    func testUnreliableAXScanDoesNotPromotePendingConnectionOrDismissPendingAlert() throws {
        try policy.add(AllowRule(kind: .processTitle, value: "pi", displayName: "pi"))
        chains.chains[new.pid] = piChain()
        startWatcher()
        establishBaseline()

        // AX scan fails for 5 seconds while a new client connects.
        controller.lastPromptScanReliable = false
        controller.lastPromptScanErrorCode = AXError.cannotComplete.rawValue
        lister.clients = [existing, new]
        watcher.tick(now: t0.addingTimeInterval(0.3))
        watcher.tick(now: t0.addingTimeInterval(5.3))
        XCTAssertTrue(controller.pressedActions.isEmpty)
        let failedLog = logContents(log)
        XCTAssertEqual(failedLog.components(separatedBy: "event=ax_scan_failed").count - 1, 1)

        // AX recovers and exposes the prompt → still attributed and auto-approved!
        controller.lastPromptScanReliable = true
        controller.lastPromptScanErrorCode = nil
        controller.showPrompt()
        watcher.tick(now: t0.addingTimeInterval(5.6))

        XCTAssertEqual(controller.pressedActions, [.allow])
        let recoveredLog = logContents(log)
        XCTAssertTrue(recoveredLog.contains("event=ax_scan_recovered"))
        XCTAssertTrue(recoveredLog.contains("event=auto_allow pids=43489"))

        // Also verify an open unknown-client alert is NOT dismissed by a transient AX scan failure.
        dismissPrompt(at: t0.addingTimeInterval(6.0))
        alert.autoAnswer = false
        chains.chains[secondNew.pid] = detachedChain(mcpPID: secondNew.pid, triggerPID: 52000)
        triggerPrompt(with: secondNew, at: t0.addingTimeInterval(6.3))
        XCTAssertEqual(alert.asked.count, 1)
        XCTAssertEqual(alert.dismissCount, 0)

        controller.clearPrompt()
        controller.lastPromptScanReliable = false
        controller.lastPromptScanErrorCode = AXError.cannotComplete.rawValue
        watcher.tick(now: t0.addingTimeInterval(6.6))
        XCTAssertEqual(alert.dismissCount, 0, "transient AX error must not dismiss an open confirmation panel")

        // When AX recovers and confirms prompt is still visible, user decision still applies cleanly.
        controller.lastPromptScanReliable = true
        controller.lastPromptScanErrorCode = nil
        controller.showPrompt()
        alert.respondFirst(.allowOnce)
    }

    func testStillVisiblePromptRetriesAfterSleepWakeCycle() throws {
        try policy.add(AllowRule(kind: .processTitle, value: "pi", displayName: "pi"))
        chains.chains[new.pid] = piChain()
        startWatcher()
        establishBaseline()

        // Press has no effect and fallback does not clear (e.g. lid closing mid-press).
        controller.pressBehaviors = [.pressedNoEffect, .pressedNoEffect]
        controller.fallbackClearsPrompt = false
        controller.fallbackResult = .notDismissed
        triggerPrompt(with: new, at: t0.addingTimeInterval(0.3))
        XCTAssertEqual(controller.pressedActions, [.allow, .allow])

        // While still awake, does not spam retries on subsequent ticks.
        watcher.tick(now: t0.addingTimeInterval(0.6))
        XCTAssertEqual(controller.pressedActions, [.allow, .allow])

        // Display sleeps and wakes; press now succeeds cleanly.
        controller.fallbackClearsPrompt = true
        watcher.setDisplayAsleepOnQueue(true, now: t0.addingTimeInterval(1.0))
        watcher.setDisplayAsleepOnQueue(false, now: t0.addingTimeInterval(20.0))
        watcher.tick(now: t0.addingTimeInterval(20.0))

        XCTAssertEqual(controller.pressedActions, [.allow, .allow, .allow])
        XCTAssertNil(controller.prompt)
    }

    func testTimerSuspendsDuringDisplaySleepSystemSleepAndScreenLock() {
        watcher = ChromeWatcher(
            controller: controller,
            connections: lister,
            chainProvider: chains,
            policy: policy,
            log: log,
            pollInterval: 3600,
            verifyTimeout: 0.15,
            askUser: alert.ask,
            dismissUserAlert: alert.dismiss,
            deliverToMain: { $0() },
            returnToQueue: { $0() }
        )
        watcher.startOnQueue(scheduleTimer: true)
        watcher.setAccessibilityTrustedOnQueue(true)
        XCTAssertTrue(watcher.isTimerActive)

        watcher.setDisplayAsleepOnQueue(true, now: t0)
        XCTAssertFalse(watcher.isTimerActive)

        watcher.setSystemSleepingOnQueue(true, now: t0.addingTimeInterval(1.0))
        watcher.setScreenLockedOnQueue(true, now: t0.addingTimeInterval(1.0))
        XCTAssertFalse(watcher.isTimerActive)

        // Clearing only two of three flags keeps timer suspended.
        watcher.setSystemSleepingOnQueue(false, now: t0.addingTimeInterval(10.0))
        watcher.setDisplayAsleepOnQueue(false, now: t0.addingTimeInterval(10.0))
        XCTAssertFalse(watcher.isTimerActive, "timer must stay suspended while screen is still locked")

        // Clearing the final flag re-arms the timer.
        watcher.setScreenLockedOnQueue(false, now: t0.addingTimeInterval(15.0))
        XCTAssertTrue(watcher.isTimerActive)

        watcher.stopOnQueue()
        XCTAssertFalse(watcher.isTimerActive)
    }

    // MARK: - Orphaned prompt auto-cancellation

    /// Regression test: background clients timed out and disconnected during DarkWake while
    /// the lid was closed, leaving queued orphaned prompts with zero active TCP connections
    /// after unlock. Each orphaned prompt must be auto-cancelled (never auto-allowed).
    func testOrphanedQueuedPromptsAfterSleepAutoCancelSequentially() {
        var activities: [WatcherActivity] = []
        startWatcher()
        watcher.onActivity = { activities.append($0) }
        establishBaseline()

        // Lid closes and system sleeps overnight.
        watcher.setSystemSleepingOnQueue(true, now: t0.addingTimeInterval(1.0))
        watcher.setDisplayAsleepOnQueue(true, now: t0.addingTimeInterval(1.0))
        watcher.setScreenLockedOnQueue(true, now: t0.addingTimeInterval(1.0))

        // Wake & unlock 8 hours later: all clients are gone, 2 orphaned prompts are queued.
        let tWake = t0.addingTimeInterval(8 * 3600)
        lister.clients = []
        controller.showPrompt()  // generation 1
        controller.pressBehaviors = [.pressedReplacesWithNewPrompt, .pressedClears]
        watcher.setDisplayAsleepOnQueue(false, now: tWake)
        watcher.setSystemSleepingOnQueue(false, now: tWake)
        watcher.setScreenLockedOnQueue(false, now: tWake)

        // Tick at unlock: prompt 1 detected with connections=0, not cancelled immediately.
        watcher.tick(now: tWake)
        XCTAssertTrue(controller.pressedActions.isEmpty)
        XCTAssertTrue(alert.asked.isEmpty)

        // Still before orphanCancelDelay (3.0s): no press yet.
        watcher.tick(now: tWake.addingTimeInterval(2.7))
        XCTAssertTrue(controller.pressedActions.isEmpty)

        // At 3.0s active time: prompt 1 is auto-cancelled, immediately revealing queued prompt 2.
        watcher.tick(now: tWake.addingTimeInterval(3.0))
        XCTAssertEqual(controller.pressedActions, [.cancel])
        XCTAssertEqual(controller.prompt?.generation, 2)
        XCTAssertEqual(activities.count, 1)
        XCTAssertEqual(activities.first?.kind, .autoCancelledOrphan)

        // Next tick sees generation 2 != acted generation 1 -> resets session to idle;
        // following tick begins orphan countdown for generation 2.
        watcher.tick(now: tWake.addingTimeInterval(3.3))
        watcher.tick(now: tWake.addingTimeInterval(3.6))
        XCTAssertEqual(controller.pressedActions, [.cancel])

        // 3.0s later: prompt 2 is also auto-cancelled.
        watcher.tick(now: tWake.addingTimeInterval(6.6))
        XCTAssertEqual(controller.pressedActions, [.cancel, .cancel])
        XCTAssertNil(controller.prompt)
        XCTAssertEqual(activities.count, 2)
        XCTAssertTrue(alert.asked.isEmpty)
        XCTAssertTrue(policy.rules.isEmpty)

        let text = logContents(log)
        XCTAssertTrue(text.contains("event=orphan_prompt_detected chrome_pid=43010 generation=1"))
        XCTAssertTrue(text.contains("event=auto_cancel_orphan chrome_pid=43010 generation=1"))
        XCTAssertTrue(text.contains("event=orphan_prompt_detected chrome_pid=43010 generation=2"))
        XCTAssertTrue(text.contains("event=auto_cancel_orphan chrome_pid=43010 generation=2"))
    }

    func testLateClientArrivingBeforeOrphanDelayAutoAllowsInsteadOfCancelling() throws {
        try policy.add(AllowRule(kind: .processTitle, value: "pi", displayName: "pi"))
        chains.chains[new.pid] = piChain()
        startWatcher()
        establishBaseline()

        // Prompt visible with zero clients initially.
        lister.clients = []
        controller.showPrompt()
        watcher.tick(now: t0.addingTimeInterval(0.3))
        watcher.tick(now: t0.addingTimeInterval(1.8))
        XCTAssertTrue(controller.pressedActions.isEmpty)

        // Before 3.0s expires, a real allowed client connects and is attributed.
        lister.clients = [new]
        watcher.tick(now: t0.addingTimeInterval(2.1))
        XCTAssertEqual(controller.pressedActions, [.allow])
        XCTAssertTrue(logContents(log).contains("event=auto_allow pids=43489"))
        XCTAssertFalse(logContents(log).contains("event=auto_cancel_orphan"))
    }

    func testPromptWithExistingBaselineClientIsNeverAutoCancelledAsOrphan() {
        startWatcher()
        establishBaseline()

        // Baseline client is still connected (e.g. watcher restarted while prompt was open).
        controller.showPrompt()
        lister.clients = [existing]
        watcher.tick(now: t0.addingTimeInterval(0.3))
        watcher.tick(now: t0.addingTimeInterval(5.0))
        watcher.tick(now: t0.addingTimeInterval(15.0))

        XCTAssertTrue(controller.pressedActions.isEmpty)
        XCTAssertTrue(alert.asked.isEmpty)
        XCTAssertFalse(logContents(log).contains("event=auto_cancel_orphan"))
    }

    func testPromptWithActiveOrUnknownServerSidePresenceIsNeverAutoCancelled() {
        startWatcher()
        establishBaseline()

        // Client list is empty (e.g. root/other-user client could not be inspected via libproc),
        // but server-side socket table still reports an active connection.
        lister.clients = []
        lister.serverPresenceOverride = .active
        controller.showPrompt()
        watcher.tick(now: t0.addingTimeInterval(0.3))
        watcher.tick(now: t0.addingTimeInterval(10.0))
        XCTAssertTrue(controller.pressedActions.isEmpty)

        // Unknown server-side presence (could not verify Chrome's listening port) must also not cancel.
        lister.serverPresenceOverride = .unknown
        watcher.tick(now: t0.addingTimeInterval(20.0))
        XCTAssertTrue(controller.pressedActions.isEmpty)
        XCTAssertFalse(logContents(log).contains("event=auto_cancel_orphan"))
    }

    func testOrphanTimerFreezesAcrossSleepAndAXScanFailures() throws {
        startWatcher()
        establishBaseline()

        lister.clients = []
        controller.showPrompt()
        watcher.tick(now: t0.addingTimeInterval(0.3))
        watcher.tick(now: t0.addingTimeInterval(1.8))  // 1.5s active elapsed
        XCTAssertTrue(controller.pressedActions.isEmpty)

        // Sleep for 60s: active observation time freezes at 1.5s.
        watcher.setDisplayAsleepOnQueue(true, now: t0.addingTimeInterval(1.8))
        let tWake = t0.addingTimeInterval(61.8)
        watcher.setDisplayAsleepOnQueue(false, now: tWake)
        watcher.tick(now: tWake.addingTimeInterval(0.5))  // 2.0s total active < 3.0s
        XCTAssertTrue(controller.pressedActions.isEmpty)

        // AX recovers with same prompt still visible (generation preserved).
        let saved = try XCTUnwrap(controller.prompt)
        controller.clearPrompt()
        controller.lastPromptScanReliable = false
        controller.lastPromptScanErrorCode = AXError.cannotComplete.rawValue
        watcher.tick(now: tWake.addingTimeInterval(10.5))
        XCTAssertTrue(controller.pressedActions.isEmpty)

        // AX recovers with the exact same prompt snapshot: still only 2.0s active elapsed.
        controller.lastPromptScanReliable = true
        controller.lastPromptScanErrorCode = nil
        controller.restorePrompt(saved)
        watcher.tick(now: tWake.addingTimeInterval(11.0))  // resumes clock at 2.0s
        XCTAssertTrue(controller.pressedActions.isEmpty)

        // 0.8s later -> 2.8s active (< 3.0s) -> still not cancelled.
        watcher.tick(now: tWake.addingTimeInterval(11.8))
        XCTAssertTrue(controller.pressedActions.isEmpty)

        // 0.2s later -> 3.0s active -> auto-cancelled!
        watcher.tick(now: tWake.addingTimeInterval(12.0))
        XCTAssertEqual(controller.pressedActions, [.cancel])
    }

    func testMultiChannelOrphanCancelsEmptyStableWhileDevHasActiveClient() {
        let stablePID: pid_t = 79082
        let devPID: pid_t = 52600
        let devClient = ClientConnection(
            pid: 52596, processName: "node", localPort: 60456, remotePort: 60157, serverPID: devPID)

        final class PerChannelPresenceLister: ConnectionListing {
            var clients: [ClientConnection] = []
            var presenceByPID: [pid_t: ServerClientPresence] = [:]
            func establishedClients() -> [ClientConnection] { clients }
            func serverClientPresence(forChromePID chromePID: pid_t) -> ServerClientPresence {
                presenceByPID[chromePID] ?? .unknown
            }
        }
        let multiLister = PerChannelPresenceLister()
        multiLister.clients = [devClient]
        multiLister.presenceByPID = [stablePID: .none, devPID: .active]

        watcher = ChromeWatcher(
            controller: controller,
            connections: multiLister,
            chainProvider: chains,
            policy: policy,
            log: log,
            pollInterval: 3600,
            verifyTimeout: 0.15,
            orphanCancelDelay: 3.0,
            askUser: alert.ask,
            dismissUserAlert: alert.dismiss,
            deliverToMain: { $0() },
            returnToQueue: { $0() }
        )
        watcher.startOnQueue(scheduleTimer: false)
        watcher.setAccessibilityTrustedOnQueue(true)

        // Baseline tick with Dev's client connected.
        watcher.tick(now: t0)

        // Stable shows an orphaned prompt while Dev still has an active client.
        controller.showPrompt(
            chromePID: stablePID,
            chromeBundleIdentifier: ChromeChannel.stable.bundleIdentifier,
            chromeDisplayName: ChromeChannel.stable.displayName)
        watcher.tick(now: t0.addingTimeInterval(0.3))
        watcher.tick(now: t0.addingTimeInterval(3.3))

        XCTAssertEqual(controller.pressedActions, [.cancel])
        XCTAssertTrue(alert.asked.isEmpty)
        XCTAssertTrue(logContents(log).contains("event=auto_cancel_orphan chrome_pid=\(stablePID) generation=1"))
    }
}
