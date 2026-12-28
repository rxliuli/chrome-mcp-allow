import XCTest
@testable import ChromeMCPAllowCore

final class RequestSelectionTests: XCTestCase {
    private let pythonExe = "/opt/homebrew/Cellar/python@3.15/3.15.3/Frameworks/Python.framework/Versions/3.15/Resources/Python.app/Contents/MacOS/Python"
    private let bridgeExe = "/Applications/Imp Agent.app/Contents/MacOS/ImpAgentBridge"
    private let impAgentExe = "/Applications/Imp Agent.app/Contents/MacOS/Imp Agent"

    private func impAgentChain(pythonPID: pid_t = 61001) -> [ProcessNode] {
        [
            node(pythonPID, 61000, exe: pythonExe, title: pythonExe),
            node(61000, 60500, exe: nodeExecutable, title: nodeExecutable),
            node(60500, 60100, exe: bridgeExe, title: bridgeExe),
            node(60100, 1, exe: impAgentExe, title: impAgentExe),
            launchdNode,
        ]
    }

    private func makePrompt(displayName: String = "Google Chrome") -> PromptSnapshot {
        PromptSnapshot(
            chromePID: 43010,
            chromeBundleIdentifier: ChromeChannel.stable.bundleIdentifier,
            chromeDisplayName: displayName,
            title: "Allow remote debugging?",
            hasAllowButton: true,
            hasCancelButton: true,
            generation: 1,
            matchKind: .title)
    }

    private func makeRequester(_ chain: [ProcessNode], matchedRule: AllowRule? = nil) -> RequesterChain {
        RequesterChain(
            pid: chain.first?.pid ?? 0,
            chain: chain,
            identity: ProcessIdentity.analyze(chain: chain),
            matchedRule: matchedRule)
    }

    func testDefaultsToAutoDetectedInitiatorAndUpdatesOnSelection() throws {
        let request = UnknownRequest(
            prompt: makePrompt(),
            requesters: [makeRequester(impAgentChain())],
            debugPort: 9222)
        var state = RequestSelectionState(request: request)

        // Default selection skips Python & node and lands on ImpAgentBridge (index 2).
        XCTAssertEqual(state.selectedNodeIndex(forRequesterAt: 0), 2)
        XCTAssertEqual(state.headline(), "Allow “ImpAgentBridge” to debug Google Chrome?")
        XCTAssertNil(state.broadRuleWarning())
        let defaultSummary = state.summaryLines()
        XCTAssertEqual(defaultSummary.initiator, bridgeExe)
        XCTAssertEqual(defaultSummary.rulePreview, "executablePath · \(bridgeExe)")

        // Clicking Imp Agent (index 3) updates headline, preview, and selected rule.
        XCTAssertTrue(state.select(requesterIndex: 0, nodeIndex: 3))
        XCTAssertEqual(state.headline(), "Allow “Imp Agent” to debug Google Chrome?")
        XCTAssertNil(state.broadRuleWarning())
        let parentSummary = state.summaryLines()
        XCTAssertEqual(parentSummary.initiator, impAgentExe)
        XCTAssertEqual(parentSummary.rulePreview, "executablePath · \(impAgentExe)")
        let selectedRules = state.selectedRules()
        XCTAssertEqual(selectedRules.count, 1)
        XCTAssertEqual(selectedRules.first?.kind, .executablePath)
        XCTAssertEqual(selectedRules.first?.value, impAgentExe)
        XCTAssertTrue(state.plainTextDetails().contains("Allow “Imp Agent” to debug Google Chrome?"))

        // Clicking launchd (index 4) is rejected and does not change selection.
        XCTAssertFalse(state.canSelect(requesterIndex: 0, nodeIndex: 4))
        XCTAssertFalse(state.select(requesterIndex: 0, nodeIndex: 4))
        XCTAssertEqual(state.selectedNodeIndex(forRequesterAt: 0), 3)

        // Clicking generic Python (index 0) selects executablePath and shows broad-rule warning.
        XCTAssertTrue(state.select(requesterIndex: 0, nodeIndex: 0))
        XCTAssertEqual(state.headline(), "Allow “Python” to debug Google Chrome?")
        let broadWarning = try XCTUnwrap(state.broadRuleWarning())
        XCTAssertTrue(broadWarning.contains("Python"))
        XCTAssertEqual(state.selectedRules().first?.kind, .executablePath)
        XCTAssertEqual(state.selectedRules().first?.value, pythonExe)
        XCTAssertTrue(state.plainTextDetails().contains("Warning: "))
    }

    func testRuntimeOnlyChainDefaultsToChainSignatureAndAllowsGenericOverrideToggle() throws {
        let request = UnknownRequest(
            prompt: makePrompt(),
            requesters: [makeRequester(detachedChain())],
            debugPort: 9222)
        var state = RequestSelectionState(request: request)

        // No single node selected by default; uses chainSignature.
        XCTAssertNil(state.selectedNodeIndex(forRequesterAt: 0))
        XCTAssertNil(state.broadRuleWarning())
        XCTAssertEqual(state.selectedRules().first?.kind, .chainSignature)
        XCTAssertEqual(state.headline(), "Allow unknown process (PID 51001) to debug Google Chrome?")

        // Selecting node (index 1) switches to executablePath with a broad-rule warning.
        XCTAssertTrue(state.select(requesterIndex: 0, nodeIndex: 1))
        XCTAssertEqual(state.selectedNodeIndex(forRequesterAt: 0), 1)
        XCTAssertEqual(state.headline(), "Allow “node” to debug Google Chrome?")
        XCTAssertEqual(state.selectedRules().first?.kind, .executablePath)
        XCTAssertEqual(state.selectedRules().first?.value, nodeExecutable)
        XCTAssertNotNil(state.broadRuleWarning())

        // Clicking node again toggles back to chainSignature.
        XCTAssertTrue(state.select(requesterIndex: 0, nodeIndex: 1))
        XCTAssertNil(state.selectedNodeIndex(forRequesterAt: 0))
        XCTAssertNil(state.broadRuleWarning())
        XCTAssertEqual(state.selectedRules().first?.kind, .chainSignature)
    }

    func testMultipleUnmatchedRequestersSelectIndependentlyAndDeduplicateRules() throws {
        let matchedRule = AllowRule(kind: .executablePath, value: agyExecutable, displayName: "agy")
        let reqMatched = makeRequester(agyChain(), matchedRule: matchedRule)
        let reqImp1 = makeRequester(impAgentChain(pythonPID: 61001))
        let reqPi = makeRequester(piChain())

        let request = UnknownRequest(
            prompt: makePrompt(),
            requesters: [reqMatched, reqImp1, reqPi],
            debugPort: 9222)
        var state = RequestSelectionState(request: request)

        // Matched requester (index 0) is not editable.
        XCTAssertFalse(state.isEditableRequester(at: 0))
        XCTAssertFalse(state.canSelect(requesterIndex: 0, nodeIndex: 2))
        XCTAssertTrue(state.isEditableRequester(at: 1))
        XCTAssertTrue(state.isEditableRequester(at: 2))
        XCTAssertEqual(state.headline(), "Allow 2 processes to debug Google Chrome?")

        // Select Imp Agent for requester 1, keep pi for requester 2.
        XCTAssertTrue(state.select(requesterIndex: 1, nodeIndex: 3))
        let rules = state.selectedRules()
        XCTAssertEqual(rules.count, 2)
        XCTAssertEqual(rules[0].kind, .executablePath)
        XCTAssertEqual(rules[0].value, impAgentExe)
        XCTAssertEqual(rules[1].kind, .processTitle)
        XCTAssertEqual(rules[1].value, "pi")

        // Select generic zsh (index 5) in requester 2 and generic Python (index 0) in requester 1.
        XCTAssertTrue(state.select(requesterIndex: 1, nodeIndex: 0))
        XCTAssertTrue(state.select(requesterIndex: 2, nodeIndex: 5))
        let warning = try XCTUnwrap(state.broadRuleWarning())
        XCTAssertTrue(warning.contains("Python"))
        XCTAssertTrue(warning.contains("zsh"))
    }
}
