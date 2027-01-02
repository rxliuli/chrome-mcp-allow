import ApplicationServices
import XCTest
@testable import ChromeMCPAllowCore

final class DecisionCoordinatorTests: XCTestCase {
    private var tempDir: URL!
    private var policyURL: URL!
    private var log: AppLog!
    private var policy: PolicyStore!

    override func setUp() {
        super.setUp()
        tempDir = makeTempDirectory("coordinator")
        policyURL = tempDir.appendingPathComponent("policy.json")
        log = makeLog(in: tempDir)
        policy = PolicyStore(policyURL: policyURL)
        try? policy.load()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    private func makeCoordinator(_ controller: FakePromptController) -> DecisionCoordinator {
        DecisionCoordinator(
            controller: controller, policy: policy, log: log, verifyTimeout: 0.15, verifyPollInterval: 0.01)
    }

    private func requester(_ chain: [ProcessNode], pid: pid_t? = nil) -> RequesterChain {
        let identity = ProcessIdentity.analyze(chain: chain)
        return RequesterChain(
            pid: pid ?? chain.first?.pid ?? 0, chain: chain, identity: identity, matchedRule: nil)
    }

    func testAutoAllowPressesAllowAndLogs() throws {
        let controller = FakePromptController()
        controller.showPrompt()
        let prompt = try XCTUnwrap(controller.currentPrompt())
        let coordinator = makeCoordinator(controller)

        let result = coordinator.autoAllow(requesters: [requester(piChain())], prompt: prompt)
        XCTAssertEqual(result, .dismissed)
        XCTAssertEqual(controller.pressedActions, [.allow])
        XCTAssertEqual(controller.fallbackCalls, 0)

        let text = logContents(log)
        XCTAssertTrue(text.contains("event=auto_allow pids=43489 rules= generation=1"))
        XCTAssertTrue(text.contains("event=press action=allow attempt=1 result=pressed generation=1"))
        XCTAssertTrue(text.contains("event=prompt_dismissed action=allow attempt=1 method=axpress"))
    }

    func testCancelOrphanPressesCancelLogsAndPersistsNothing() throws {
        let controller = FakePromptController()
        controller.showPrompt()
        let prompt = try XCTUnwrap(controller.currentPrompt())
        let coordinator = makeCoordinator(controller)

        let result = coordinator.cancelOrphan(prompt: prompt)
        XCTAssertEqual(result, .dismissed)
        XCTAssertEqual(controller.pressedActions, [.cancel])
        XCTAssertEqual(controller.fallbackCalls, 0)
        XCTAssertTrue(policy.rules.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: policyURL.path))

        let text = logContents(log)
        XCTAssertTrue(text.contains("event=auto_cancel_orphan chrome_pid=43010 generation=1"))
        XCTAssertTrue(text.contains("event=press action=cancel attempt=1 result=pressed generation=1"))
        XCTAssertTrue(text.contains("event=prompt_dismissed action=cancel attempt=1 method=axpress"))
    }

    func testCancelOrphanAbortsIfDifferentPromptReplacedIt() throws {
        let controller = FakePromptController()
        controller.showPrompt()
        let stalePrompt = try XCTUnwrap(controller.currentPrompt())
        controller.showPrompt()  // generation 2
        let coordinator = makeCoordinator(controller)

        let result = coordinator.cancelOrphan(prompt: stalePrompt)
        XCTAssertEqual(result, .aborted("different_prompt"))
        XCTAssertTrue(controller.pressedActions.isEmpty)
        XCTAssertEqual(controller.prompt?.generation, 2)
    }

    func testRetriesOnceWhenFirstPressHasNoEffect() throws {
        let controller = FakePromptController()
        controller.showPrompt()
        let prompt = try XCTUnwrap(controller.currentPrompt())
        controller.pressBehaviors = [.pressedNoEffect, .pressedClears]
        let coordinator = makeCoordinator(controller)

        let result = coordinator.pressAndVerify(action: .allow, expecting: prompt)
        XCTAssertEqual(result, .dismissed)
        XCTAssertEqual(controller.pressedActions, [.allow, .allow])
        XCTAssertEqual(controller.fallbackCalls, 0)

        let text = logContents(log)
        XCTAssertTrue(text.contains("event=press action=allow attempt=1 result=not_effective"))
        XCTAssertTrue(text.contains("event=press action=allow attempt=2 result=pressed"))
        XCTAssertTrue(text.contains("event=prompt_dismissed action=allow attempt=2 method=axpress"))
        XCTAssertFalse(text.contains("event=fallback_dismissal"))
    }

    // MARK: - F1: prompt identity / stale decisions

    func testStaleDecisionAbortsInsteadOfPressingNewPrompt() throws {
        let controller = FakePromptController()
        controller.showPrompt()  // generation 1 (prompt A)
        let promptA = try XCTUnwrap(controller.currentPrompt())
        controller.showPrompt()  // generation 2 (prompt B) replaces A while alert was open
        let coordinator = makeCoordinator(controller)

        let allowOnceResult = coordinator.apply(
            decision: .allowOnce, requesters: [requester(detachedChain())], prompt: promptA)
        XCTAssertEqual(allowOnceResult, .aborted("different_prompt"))
        XCTAssertTrue(controller.pressedActions.isEmpty, "stale Allow Once must not press prompt B")

        let denyResult = coordinator.apply(
            decision: .deny, requesters: [requester(detachedChain())], prompt: promptA)
        XCTAssertEqual(denyResult, .aborted("different_prompt"))
        XCTAssertTrue(controller.pressedActions.isEmpty, "stale Deny must not press prompt B")

        // Prompt B is untouched and still visible at its own generation.
        XCTAssertEqual(controller.prompt?.generation, 2)

        let text = logContents(log)
        XCTAssertTrue(text.contains("event=stale_prompt_abort action=allow stage=pre_press"))
        XCTAssertTrue(text.contains("expected_generation=1 current_generation=2"))
        XCTAssertTrue(text.contains("event=stale_prompt_abort action=cancel stage=pre_press"))
        XCTAssertFalse(text.contains("event=press "))
    }

    func testPromptReplacedDuringVerifyIsTreatedAsDismissed() throws {
        let controller = FakePromptController()
        controller.showPrompt()
        let promptA = try XCTUnwrap(controller.currentPrompt())
        // Press reports success; sheet A closes and sheet B (new generation) appears immediately.
        controller.pressBehaviors = [.pressedReplacesWithNewPrompt]
        let coordinator = makeCoordinator(controller)

        let result = coordinator.pressAndVerify(action: .allow, expecting: promptA)
        XCTAssertEqual(result, .dismissed)
        // Only one press was attempted; never a second press against the new prompt B.
        XCTAssertEqual(controller.pressedActions, [.allow])
        XCTAssertEqual(controller.fallbackCalls, 0)
        XCTAssertEqual(controller.prompt?.generation, 2, "new prompt must remain for its own decision")

        let text = logContents(log)
        XCTAssertTrue(text.contains("event=stale_prompt_abort action=allow stage=verify"))
        XCTAssertTrue(text.contains("event=prompt_dismissed action=allow attempt=1 method=replaced_by_new_prompt"))
        XCTAssertFalse(text.contains("attempt=2"))
    }

    func testPressRevalidationChangeAbortsWithoutSecondAttempt() throws {
        let controller = FakePromptController()
        controller.showPrompt()
        let promptA = try XCTUnwrap(controller.currentPrompt())
        // Simulates a sheet swap between the pre-press check and the press itself.
        controller.pressBehaviors = [.changed]
        let coordinator = makeCoordinator(controller)

        let result = coordinator.pressAndVerify(action: .allow, expecting: promptA)
        XCTAssertEqual(result, .aborted("different_prompt"))
        XCTAssertEqual(controller.pressedActions.count, 1)
        XCTAssertEqual(controller.prompt?.generation, 2)
        let text = logContents(log)
        XCTAssertTrue(text.contains("event=stale_prompt_abort action=allow stage=press attempt=1"))
        XCTAssertTrue(text.contains("expected_generation=1 current_generation=2"))
    }

    // MARK: - F13: fallback policy

    func testFallbackUsedWhenPressKeepsPromptVisible() throws {
        let controller = FakePromptController()
        controller.showPrompt()
        let prompt = try XCTUnwrap(controller.currentPrompt())
        controller.pressBehaviors = [.pressedNoEffect, .pressedNoEffect]
        controller.fallbackResult = .dismissedByAxCancel
        controller.fallbackClearsPrompt = true
        let coordinator = makeCoordinator(controller)

        let result = coordinator.pressAndVerify(action: .allow, expecting: prompt)
        XCTAssertEqual(result, .dismissedWithFallback)
        XCTAssertEqual(controller.pressedActions, [.allow, .allow])
        XCTAssertEqual(controller.fallbackCalls, 1)

        let text = logContents(log)
        XCTAssertTrue(text.contains("event=fallback_dismissal action=allow result=dismissed_by_ax_cancel"))
        XCTAssertTrue(text.contains("event=prompt_dismissed action=allow method=fallback result=dismissed_by_ax_cancel"))
    }

    func testFallbackSkippedWhenChromeNotFrontmostLeavesPrompt() throws {
        let controller = FakePromptController()
        controller.showPrompt()
        let prompt = try XCTUnwrap(controller.currentPrompt())
        controller.pressBehaviors = [.pressedNoEffect, .pressedNoEffect]
        controller.fallbackResult = .skippedNotFrontmost
        controller.fallbackClearsPrompt = false
        let coordinator = makeCoordinator(controller)

        let result = coordinator.pressAndVerify(action: .allow, expecting: prompt)
        XCTAssertEqual(result, .stillVisible("axpress_not_effective"))
        XCTAssertEqual(controller.fallbackCalls, 1)

        let text = logContents(log)
        XCTAssertTrue(text.contains("event=fallback_dismissal action=allow result=skipped_not_frontmost"))
        XCTAssertTrue(text.contains("event=prompt_still_visible action=allow detail=axpress_not_effective"))
    }

    func testFallbackStalePromptAborts() throws {
        let controller = FakePromptController()
        controller.showPrompt()
        let promptA = try XCTUnwrap(controller.currentPrompt())
        controller.pressBehaviors = [.pressedNoEffect, .pressedNoEffect]
        controller.fallbackReplacesWithNewPrompt = true
        let coordinator = makeCoordinator(controller)

        let result = coordinator.pressAndVerify(action: .allow, expecting: promptA)
        XCTAssertEqual(result, .aborted("different_prompt"))
        XCTAssertEqual(controller.prompt?.generation, 2)
        let text = logContents(log)
        XCTAssertTrue(text.contains("event=fallback_dismissal action=allow result=stale_prompt"))
        XCTAssertTrue(text.contains("event=stale_prompt_abort action=allow stage=fallback"))
    }

    func testStillVisibleWhenAllAttemptsFail() throws {
        let controller = FakePromptController()
        controller.showPrompt()
        let prompt = try XCTUnwrap(controller.currentPrompt())
        controller.pressBehaviors = [.failed(-25204), .failed(-25204)]
        controller.fallbackResult = .notDismissed
        controller.fallbackClearsPrompt = false
        let coordinator = makeCoordinator(controller)

        let result = coordinator.pressAndVerify(action: .cancel, expecting: prompt)
        XCTAssertEqual(result, .stillVisible("ax_error_-25204"))
        XCTAssertEqual(controller.fallbackCalls, 1)

        let text = logContents(log)
        XCTAssertTrue(text.contains("event=press action=cancel attempt=1 result=failed err=-25204"))
        XCTAssertTrue(text.contains("event=fallback_dismissal action=cancel result=not_dismissed"))
        XCTAssertTrue(text.contains("event=prompt_still_visible action=cancel detail=ax_error_-25204"))
    }

    func testAlreadyGonePromptCountsAsDismissed() throws {
        let controller = FakePromptController()
        controller.showPrompt()
        let expected = try XCTUnwrap(controller.currentPrompt())
        controller.clearPrompt()
        let coordinator = makeCoordinator(controller)

        let result = coordinator.pressAndVerify(action: .allow, expecting: expected)
        XCTAssertEqual(result, .dismissed)
        XCTAssertTrue(controller.pressedActions.isEmpty)
        let text = logContents(log)
        XCTAssertTrue(text.contains("event=prompt_dismissed action=allow attempt=1 method=already_gone"))
    }

    // MARK: - Decisions

    func testDenyPressesCancelAndPersistsNothing() throws {
        let controller = FakePromptController()
        controller.showPrompt()
        let prompt = try XCTUnwrap(controller.currentPrompt())
        let coordinator = makeCoordinator(controller)

        let result = coordinator.apply(decision: .deny, requesters: [requester(detachedChain())], prompt: prompt)
        XCTAssertEqual(result, .dismissed)
        XCTAssertEqual(controller.pressedActions, [.cancel])
        XCTAssertTrue(policy.rules.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: policyURL.path))
        let text = logContents(log)
        XCTAssertTrue(text.contains("event=decision_deny pids=51001 generation=1"))
        XCTAssertTrue(text.contains("event=press action=cancel attempt=1 result=pressed"))
    }

    /// F7: Allow Once only presses Allow; there is no in-memory rule store and nothing on disk.
    func testAllowOnceApprovesWithoutPersistingOrRemembering() throws {
        let controller = FakePromptController()
        controller.showPrompt()
        let prompt = try XCTUnwrap(controller.currentPrompt())
        let coordinator = makeCoordinator(controller)

        let result = coordinator.apply(decision: .allowOnce, requesters: [requester(piChain())], prompt: prompt)
        XCTAssertEqual(result, .dismissed)
        XCTAssertEqual(controller.pressedActions, [.allow])
        XCTAssertTrue(policy.rules.isEmpty)
        XCTAssertNil(policy.matchingRule(for: piChain()))
        XCTAssertFalse(FileManager.default.fileExists(atPath: policyURL.path))
        let text = logContents(log)
        XCTAssertTrue(text.contains("event=decision_allow_once pids=43489 persisted=false generation=1"))
    }

    func testAlwaysAllowPersistsRuleAndPressesAllow() throws {
        let controller = FakePromptController()
        controller.showPrompt()
        let prompt = try XCTUnwrap(controller.currentPrompt())
        let coordinator = makeCoordinator(controller)

        let result = coordinator.apply(
            decision: .alwaysAllow, requesters: [requester(detachedChain())], prompt: prompt)
        XCTAssertEqual(result, .dismissed)
        XCTAssertEqual(controller.pressedActions, [.allow])

        XCTAssertEqual(policy.rules.count, 1)
        XCTAssertEqual(policy.rules.first?.kind, .chainSignature)
        XCTAssertEqual(policy.rules.first?.decision, .allow)

        let reloaded = PolicyStore(policyURL: policyURL)
        try reloaded.load()
        XCTAssertEqual(reloaded.rules.count, 1)
        let text = logContents(log)
        XCTAssertTrue(text.contains("event=decision_always_allow"))
        XCTAssertTrue(text.contains("chainSignature:"))
    }

    /// F8: defensive check — an empty chain never saves an empty-hash rule.
    func testAlwaysAllowWithEmptyChainSkipsRule() throws {
        let controller = FakePromptController()
        controller.showPrompt()
        let prompt = try XCTUnwrap(controller.currentPrompt())
        let coordinator = makeCoordinator(controller)

        let result = coordinator.apply(decision: .alwaysAllow, requesters: [requester([], pid: 999)], prompt: prompt)
        XCTAssertEqual(result, .dismissed)
        XCTAssertTrue(policy.rules.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: policyURL.path))
        let text = logContents(log)
        XCTAssertTrue(text.contains("event=rule_skipped pid=999 reason=empty_chain"))
        XCTAssertTrue(text.contains("event=decision_always_allow pids=999 rules= generation=1"))
    }

    func testAlwaysAllowSavesExplicitlySelectedRuleOverDefault() throws {
        let controller = FakePromptController()
        controller.showPrompt()
        let prompt = try XCTUnwrap(controller.currentPrompt())
        let coordinator = makeCoordinator(controller)

        let bridgeExe = "/Applications/Imp Agent.app/Contents/MacOS/ImpAgentBridge"
        let appExe = "/Applications/Imp Agent.app/Contents/MacOS/Imp Agent"
        let chain = [
            node(61001, 60500, exe: "/opt/homebrew/bin/Python", title: "/opt/homebrew/bin/Python"),
            node(60500, 60100, exe: bridgeExe, title: bridgeExe),
            node(60100, 1, exe: appExe, title: appExe),
            launchdNode,
        ]
        let selectedRule = try XCTUnwrap(ProcessIdentity.rule(for: chain[2]))

        let result = coordinator.apply(
            decision: .alwaysAllow,
            requesters: [requester(chain)],
            prompt: prompt,
            selectedRules: [selectedRule, selectedRule]
        )
        XCTAssertEqual(result, .dismissed)
        XCTAssertEqual(controller.pressedActions, [.allow])
        // Deduplicated and saved the user-selected Imp Agent rule instead of default ImpAgentBridge.
        XCTAssertEqual(policy.rules.count, 1)
        XCTAssertEqual(policy.rules.first?.kind, .executablePath)
        XCTAssertEqual(policy.rules.first?.value, appExe)
        XCTAssertEqual(policy.rules.first?.displayName, "Imp Agent")
        XCTAssertNotNil(policy.matchingRule(for: chain))
        let text = logContents(log)
        XCTAssertTrue(text.contains("event=decision_always_allow pids=61001 rules=executablePath:\(appExe)"))
    }

    func testAllowOnceAndDenyIgnoreSelectedRules() throws {
        let controller = FakePromptController()
        controller.showPrompt()
        let prompt = try XCTUnwrap(controller.currentPrompt())
        let coordinator = makeCoordinator(controller)
        let customRule = AllowRule(kind: .executablePath, value: agyExecutable, displayName: "agy")

        let allowResult = coordinator.apply(
            decision: .allowOnce,
            requesters: [requester(agyChain())],
            prompt: prompt,
            selectedRules: [customRule])
        XCTAssertEqual(allowResult, .dismissed)
        XCTAssertTrue(policy.rules.isEmpty)

        controller.showPrompt()
        let prompt2 = try XCTUnwrap(controller.currentPrompt())
        let denyResult = coordinator.apply(
            decision: .deny,
            requesters: [requester(agyChain())],
            prompt: prompt2,
            selectedRules: [customRule])
        XCTAssertEqual(denyResult, .dismissed)
        XCTAssertTrue(policy.rules.isEmpty)
    }
}
