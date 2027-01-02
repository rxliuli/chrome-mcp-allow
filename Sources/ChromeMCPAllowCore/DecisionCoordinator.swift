import Foundation

/// A client that connected to Chrome's remote debugging port, resolved to its ancestry chain.
public struct RequesterChain: Equatable {
    public let pid: pid_t
    public let chain: [ProcessNode]
    public let identity: ChainIdentity
    public let matchedRule: AllowRule?

    public init(pid: pid_t, chain: [ProcessNode], identity: ChainIdentity, matchedRule: AllowRule?) {
        self.pid = pid
        self.chain = chain
        self.identity = identity
        self.matchedRule = matchedRule
    }
}

/// Prompt plus all requesters that are not covered by a saved allow rule.
public struct UnknownRequest: Equatable {
    public let prompt: PromptSnapshot
    public let requesters: [RequesterChain]
    /// Remote debugging TCP port the connecting client targeted, if known (e.g. 9222 or 60157).
    public let debugPort: Int?

    public init(prompt: PromptSnapshot, requesters: [RequesterChain], debugPort: Int? = nil) {
        self.prompt = prompt
        self.requesters = requesters
        self.debugPort = debugPort
    }
}

public enum Decision: String {
    case allowOnce = "allow_once"
    case alwaysAllow = "always_allow"
    case deny = "deny"
}

/// User response from the confirmation panel, optionally carrying explicit allow rule(s)
/// selected by the user for `.alwaysAllow`. When `selectedRules` is nil, `DecisionCoordinator`
/// falls back to `ProcessIdentity.defaultRule(for:)`.
public struct DecisionResponse: Equatable {
    public let decision: Decision
    public let selectedRules: [AllowRule]?

    public init(decision: Decision, selectedRules: [AllowRule]? = nil) {
        self.decision = decision
        self.selectedRules = selectedRules
    }

    public static let allowOnce = DecisionResponse(decision: .allowOnce)
    public static let deny = DecisionResponse(decision: .deny)
    public static func alwaysAllow(rules: [AllowRule]? = nil) -> DecisionResponse {
        DecisionResponse(decision: .alwaysAllow, selectedRules: rules)
    }
}

public enum PromptActionResult: Equatable {
    /// Prompt disappeared after AXPress.
    case dismissed
    /// AXPress did not dismiss it (or reported failure); the AX-Cancel / guarded-Escape
    /// fallback did.
    case dismissedWithFallback
    /// Aborted without pressing: a different prompt is visible (or the expected prompt is no
    /// longer the visible one).
    case aborted(String)
    /// The same prompt is still on screen after press, retry and fallback.
    case stillVisible(String)
}

/// Applies a decision to Chrome's prompt. Every press is conditioned on the prompt snapshot
/// (including its generation) captured when the prompt was attributed, so a stale decision or
/// retry can never act on a newer prompt. Presses are verified, retried once, then handed to
/// the controller's safe fallback. Every decision and prompt interaction is written to the log.
public final class DecisionCoordinator {
    public let controller: ChromePromptControlling
    public let policy: PolicyStore
    public let log: AppLog
    public let verifyTimeout: TimeInterval
    public let verifyPollInterval: TimeInterval

    public init(
        controller: ChromePromptControlling,
        policy: PolicyStore,
        log: AppLog,
        verifyTimeout: TimeInterval = 1.0,
        verifyPollInterval: TimeInterval = 0.1
    ) {
        self.controller = controller
        self.policy = policy
        self.log = log
        self.verifyTimeout = verifyTimeout
        self.verifyPollInterval = verifyPollInterval
    }

    /// All requesters matched a saved allow rule.
    @discardableResult
    public func autoAllow(requesters: [RequesterChain], prompt: PromptSnapshot) -> PromptActionResult {
        let pids = requesters.map { String($0.pid) }.joined(separator: ",")
        let rules = requesters.compactMap { $0.matchedRule?.key }.joined(separator: ",")
        log.log("event=auto_allow pids=\(pids) rules=\(rules) generation=\(prompt.generation)")
        return pressAndVerify(action: .allow, expecting: prompt)
    }

    /// Dismisses an orphaned prompt (no active client connected to Chrome's debugging port).
    /// Always presses Cancel (never Allow) and persists nothing.
    @discardableResult
    public func cancelOrphan(prompt: PromptSnapshot) -> PromptActionResult {
        log.log("event=auto_cancel_orphan chrome_pid=\(prompt.chromePID) generation=\(prompt.generation)")
        return pressAndVerify(action: .cancel, expecting: prompt)
    }

    /// The user answered the alert.
    @discardableResult
    public func apply(
        decision: Decision,
        requesters: [RequesterChain],
        prompt: PromptSnapshot,
        selectedRules: [AllowRule]? = nil
    ) -> PromptActionResult {
        let pids = requesters.map { String($0.pid) }.joined(separator: ",")
        switch decision {
        case .deny:
            // Deny is once-only: press Cancel on Chrome's prompt and persist nothing.
            log.log("event=decision_deny pids=\(pids) generation=\(prompt.generation)")
        case .allowOnce:
            // Press Allow once; nothing is saved or remembered for later connections.
            log.log("event=decision_allow_once pids=\(pids) persisted=false generation=\(prompt.generation)")
        case .alwaysAllow:
            var saved: [AllowRule] = []
            if let selectedRules {
                if selectedRules.isEmpty {
                    log.log("event=rule_skipped pids=\(pids) reason=empty_selection")
                } else {
                    var seenKeys = Set<String>()
                    for rule in selectedRules where seenKeys.insert(rule.key).inserted {
                        do {
                            try policy.add(rule)
                            saved.append(rule)
                        } catch {
                            log.log("event=policy_save_failed rule=\(rule.key) error=\(error.localizedDescription)")
                        }
                    }
                }
            } else {
                for requester in requesters {
                    guard let rule = ProcessIdentity.defaultRule(for: requester.chain) else {
                        log.log("event=rule_skipped pid=\(requester.pid) reason=empty_chain")
                        continue
                    }
                    do {
                        try policy.add(rule)
                        saved.append(rule)
                    } catch {
                        log.log("event=policy_save_failed rule=\(rule.key) error=\(error.localizedDescription)")
                    }
                }
            }
            let ruleKeys = saved.map { $0.key }.joined(separator: ",")
            log.log(
                "event=decision_always_allow pids=\(pids) rules=\(ruleKeys) generation=\(prompt.generation)")
        }
        let action: PromptAction = decision == .deny ? .cancel : .allow
        return pressAndVerify(action: action, expecting: prompt)
    }

    /// Presses the requested button only while the expected prompt (same generation) is
    /// visible, waits for that prompt to disappear, retries once, then uses the controller's
    /// fallback. A different prompt becoming visible aborts without pressing it.
    @discardableResult
    public func pressAndVerify(action: PromptAction, expecting prompt: PromptSnapshot) -> PromptActionResult {
        let actionName = action.rawValue
        var lastDetail = "not_attempted"

        for attempt in 1...2 {
            let started = Date()
            switch checkPrompt(prompt) {
            case .gone:
                log.log("event=prompt_dismissed action=\(actionName) attempt=\(attempt) method=already_gone")
                return .dismissed
            case .different(let current):
                logStaleAbort(action: actionName, stage: "pre_press", attempt: attempt, expected: prompt, current: current)
                return .aborted("different_prompt")
            case .matches:
                break
            }

            let result = controller.press(action, expecting: prompt)
            switch result {
            case .pressed:
                log.log(
                    "event=press action=\(actionName) attempt=\(attempt) result=pressed generation=\(prompt.generation)"
                )
                switch waitForDismissal(expecting: prompt) {
                case .dismissed:
                    let elapsed = Int(Date().timeIntervalSince(started) * 1000)
                    log.log(
                        "event=prompt_dismissed action=\(actionName) attempt=\(attempt) method=axpress elapsed_ms=\(elapsed)"
                    )
                    return .dismissed
                case .differentPrompt(let current):
                    logStaleAbort(
                        action: actionName, stage: "verify", attempt: attempt, expected: prompt, current: current)
                    let elapsed = Int(Date().timeIntervalSince(started) * 1000)
                    log.log(
                        "event=prompt_dismissed action=\(actionName) attempt=\(attempt) method=replaced_by_new_prompt elapsed_ms=\(elapsed)"
                    )
                    return .dismissed
                case .stillVisible:
                    lastDetail = "axpress_not_effective"
                    log.log(
                        "event=press action=\(actionName) attempt=\(attempt) result=not_effective prompt_still_visible=true"
                    )
                }
            case .notFound:
                lastDetail = "button_not_found"
                log.log("event=press action=\(actionName) attempt=\(attempt) result=not_found")
                switch checkPrompt(prompt) {
                case .gone:
                    log.log("event=prompt_dismissed action=\(actionName) attempt=\(attempt) method=already_gone")
                    return .dismissed
                case .different(let current):
                    logStaleAbort(
                        action: actionName, stage: "press", attempt: attempt, expected: prompt, current: current)
                    return .aborted("different_prompt")
                case .matches:
                    break
                }
            case .changed(let generation):
                lastDetail = "prompt_changed"
                log.log(
                    "event=stale_prompt_abort action=\(actionName) stage=press attempt=\(attempt) expected_generation=\(prompt.generation) current_generation=\(generation) expected_title=\"\(prompt.title)\" current_title=\"\(controller.currentPrompt()?.title ?? "")\""
                )
                return .aborted("different_prompt")
            case .actionFailed(let code):
                lastDetail = "ax_error_\(code)"
                log.log("event=press action=\(actionName) attempt=\(attempt) result=failed err=\(code)")
                switch checkPrompt(prompt) {
                case .gone:
                    log.log("event=prompt_dismissed action=\(actionName) attempt=\(attempt) method=already_gone")
                    return .dismissed
                case .different(let current):
                    logStaleAbort(
                        action: actionName, stage: "press", attempt: attempt, expected: prompt, current: current)
                    return .aborted("different_prompt")
                case .matches:
                    break
                }
            }
        }

        // Both AXPress attempts had no effect. Prefer AX Cancel, then a frontmost-guarded Escape.
        let fallback = controller.dismissWithFallback(expecting: prompt)
        log.log(
            "event=fallback_dismissal action=\(actionName) result=\(fallback.rawValue) expected_generation=\(prompt.generation)"
        )
        switch waitForDismissal(expecting: prompt) {
        case .dismissed:
            log.log(
                "event=prompt_dismissed action=\(actionName) method=fallback result=\(fallback.rawValue)")
            return .dismissedWithFallback
        case .differentPrompt(let current):
            logStaleAbort(action: actionName, stage: "fallback", attempt: 0, expected: prompt, current: current)
            return .aborted("different_prompt")
        case .stillVisible:
            log.log("event=prompt_still_visible action=\(actionName) detail=\(lastDetail)")
            return .stillVisible(lastDetail)
        }
    }

    // MARK: - Prompt identity checks

    private enum PromptCheck {
        case matches
        case gone
        case different(PromptSnapshot)
    }

    private enum DismissalWait {
        case dismissed
        case stillVisible
        case differentPrompt(PromptSnapshot)
    }

    private func checkPrompt(_ expected: PromptSnapshot) -> PromptCheck {
        guard let current = controller.currentPrompt() else { return .gone }
        return current == expected ? .matches : .different(current)
    }

    private func waitForDismissal(
        expecting expected: PromptSnapshot,
        timeout: TimeInterval? = nil
    ) -> DismissalWait {
        let deadline = Date().addingTimeInterval(timeout ?? verifyTimeout)
        while Date() < deadline {
            if let current = controller.currentPrompt() {
                if current != expected { return .differentPrompt(current) }
            } else {
                return .dismissed
            }
            Thread.sleep(forTimeInterval: verifyPollInterval)
        }
        if let current = controller.currentPrompt() {
            return current == expected ? .stillVisible : .differentPrompt(current)
        }
        return .dismissed
    }

    private func logStaleAbort(
        action: String,
        stage: String,
        attempt: Int,
        expected: PromptSnapshot,
        current: PromptSnapshot
    ) {
        log.log(
            "event=stale_prompt_abort action=\(action) stage=\(stage) attempt=\(attempt) expected_generation=\(expected.generation) current_generation=\(current.generation) expected_title=\"\(expected.title)\" current_title=\"\(current.title)\""
        )
    }
}
