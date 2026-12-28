import Foundation

/// Interactive selection state for the confirmation panel, allowing the user to override which
/// ancestor node is saved per unmatched requester while defaulting to auto-detection.
public struct RequestSelectionState: Equatable {
    public let request: UnknownRequest
    /// Indices of requesters that the user can configure (unmatched requesters, or all
    /// requesters if every requester unexpectedly matched a rule).
    public let targetRequesterIndices: [Int]
    /// Auto-detected default node index in each requester's `chain` (nil for runtime-only chains).
    public let defaultNodeIndices: [Int: Int]
    /// Currently selected node index in each target requester's `chain` (nil means fall back to
    /// `ProcessIdentity.defaultRule(for:)`, i.e. `chainSignature` for runtime-only chains).
    public private(set) var selectedNodeIndices: [Int: Int]

    public init(request: UnknownRequest) {
        self.request = request
        let unmatched = request.requesters.indices.filter { request.requesters[$0].matchedRule == nil }
        let targets = unmatched.isEmpty ? Array(request.requesters.indices) : unmatched
        self.targetRequesterIndices = targets

        var defaults: [Int: Int] = [:]
        for index in targets {
            let requester = request.requesters[index]
            if let initiator = requester.identity.initiator,
                let nodeIdx = requester.chain.firstIndex(of: initiator),
                ProcessIdentity.isSelectable(requester.chain[nodeIdx])
            {
                defaults[index] = nodeIdx
            }
        }
        self.defaultNodeIndices = defaults
        self.selectedNodeIndices = defaults
    }

    public func isEditableRequester(at requesterIndex: Int) -> Bool {
        targetRequesterIndices.contains(requesterIndex)
    }

    public func defaultNodeIndex(forRequesterAt requesterIndex: Int) -> Int? {
        defaultNodeIndices[requesterIndex]
    }

    public func selectedNodeIndex(forRequesterAt requesterIndex: Int) -> Int? {
        selectedNodeIndices[requesterIndex]
    }

    public func selectedNode(forRequesterAt requesterIndex: Int) -> ProcessNode? {
        guard requesterIndex >= 0, requesterIndex < request.requesters.count,
            let nodeIndex = selectedNodeIndices[requesterIndex],
            nodeIndex >= 0, nodeIndex < request.requesters[requesterIndex].chain.count
        else { return nil }
        return request.requesters[requesterIndex].chain[nodeIndex]
    }

    public func canSelect(requesterIndex: Int, nodeIndex: Int) -> Bool {
        guard isEditableRequester(at: requesterIndex),
            requesterIndex >= 0, requesterIndex < request.requesters.count,
            nodeIndex >= 0, nodeIndex < request.requesters[requesterIndex].chain.count
        else { return false }
        return ProcessIdentity.isSelectable(request.requesters[requesterIndex].chain[nodeIndex])
    }

    /// Selects a node for the given requester. Returns `true` if the selection changed.
    /// For runtime-only chains (no default initiator), clicking the already-selected generic node
    /// toggles back to the default `chainSignature` rule.
    @discardableResult
    public mutating func select(requesterIndex: Int, nodeIndex: Int) -> Bool {
        guard canSelect(requesterIndex: requesterIndex, nodeIndex: nodeIndex) else { return false }
        if selectedNodeIndices[requesterIndex] == nodeIndex {
            if defaultNodeIndices[requesterIndex] == nil {
                selectedNodeIndices.removeValue(forKey: requesterIndex)
                return true
            }
            return false
        }
        selectedNodeIndices[requesterIndex] = nodeIndex
        return true
    }

    /// Effective rule for one target requester based on current selection.
    public func effectiveRule(forRequesterAt requesterIndex: Int) -> AllowRule? {
        guard requesterIndex >= 0, requesterIndex < request.requesters.count else { return nil }
        if let node = selectedNode(forRequesterAt: requesterIndex) {
            return ProcessIdentity.rule(for: node)
        }
        return ProcessIdentity.defaultRule(for: request.requesters[requesterIndex].chain)
    }

    /// Deduplicated allow rules to persist when the user clicks "Always Allow".
    public func selectedRules() -> [AllowRule] {
        var seen = Set<String>()
        var rules: [AllowRule] = []
        for index in targetRequesterIndices {
            guard let rule = effectiveRule(forRequesterAt: index) else { continue }
            if seen.insert(rule.key).inserted {
                rules.append(rule)
            }
        }
        return rules
    }

    /// Display names of any currently selected generic runtimes/shells/terminals (deduplicated).
    public func selectedBroadProcessNames() -> [String] {
        var seen = Set<String>()
        var names: [String] = []
        for index in targetRequesterIndices {
            guard let node = selectedNode(forRequesterAt: index),
                ProcessIdentity.isGenericProcess(node)
            else { continue }
            let name = effectiveRule(forRequesterAt: index)?.title ?? ProcessIdentity.displayName(of: node)
            if seen.insert(name).inserted {
                names.append(name)
            }
        }
        return names
    }

    /// Inline warning shown below "Always Allow saves" when a generic runtime/shell/terminal is selected.
    public func broadRuleWarning() -> String? {
        let broadNames = selectedBroadProcessNames()
        guard !broadNames.isEmpty else { return nil }
        if broadNames.count == 1, let only = broadNames.first {
            return "Broad rule: allowing “\(only)” permits any Chrome debugging connection launched under it."
        }
        let joined = broadNames.map { "“\($0)”" }.joined(separator: ", ")
        return "Broad rule: allowing \(joined) permits any Chrome debugging connection launched under those processes."
    }

    public func headline() -> String {
        let browserName = request.prompt.chromeDisplayName
        if targetRequesterIndices.count == 1, let firstIdx = targetRequesterIndices.first {
            let requester = request.requesters[firstIdx]
            if let node = selectedNode(forRequesterAt: firstIdx),
                let rule = ProcessIdentity.rule(for: node)
            {
                return "Allow “\(rule.title)” to debug \(browserName)?"
            }
            return "Allow unknown process (PID \(requester.pid)) to debug \(browserName)?"
        }
        return "Allow \(targetRequesterIndices.count) processes to debug \(browserName)?"
    }

    public func subtitle() -> String {
        let browserName = request.prompt.chromeDisplayName
        if let port = request.debugPort {
            return "A local process connected to \(browserName) remote debugging (127.0.0.1:\(port)). Allow only if you recognize the initiating app."
        }
        return "A local process connected to \(browserName) remote debugging. Allow only if you recognize the initiating app."
    }

    public func summaryLines(
        abbreviatePath: (String) -> String = { $0 }
    ) -> (initiator: String, rulePreview: String) {
        var seenInitiators = Set<String>()
        var initiators: [String] = []
        for index in targetRequesterIndices {
            let text: String
            if let node = selectedNode(forRequesterAt: index),
                let rule = ProcessIdentity.rule(for: node)
            {
                text = rule.kind == .executablePath ? abbreviatePath(rule.value) : rule.value
            } else {
                text = "None identified (runtime-only chain)"
            }
            if seenInitiators.insert(text).inserted {
                initiators.append(text)
            }
        }

        let rules = selectedRules().map { rule -> String in
            switch rule.kind {
            case .executablePath:
                return "executablePath · \(abbreviatePath(rule.value))"
            case .processTitle:
                return "processTitle · \(rule.value)"
            case .chainSignature:
                return "chainSignature · \(rule.value.prefix(16))…"
            }
        }

        return (
            initiators.joined(separator: ", "),
            rules.isEmpty ? "None (unresolvable chain)" : rules.joined(separator: "; ")
        )
    }

    public func plainTextDetails(abbreviatePath: (String) -> String = { $0 }) -> String {
        let (initiator, rulePreview) = summaryLines(abbreviatePath: abbreviatePath)
        let targetLine: String
        if let port = request.debugPort {
            targetLine = "\(request.prompt.chromeDisplayName) (127.0.0.1:\(port))"
        } else {
            targetLine = request.prompt.chromeDisplayName
        }

        var lines: [String] = []
        for (reqIdx, requester) in request.requesters.enumerated() {
            if reqIdx > 0 { lines.append("") }
            if let rule = requester.matchedRule {
                lines.append("PID \(requester.pid) — matches saved rule \(rule.key)")
            } else {
                lines.append("PID \(requester.pid) — no matching allow rule")
            }
            let selectedIdx = selectedNodeIndices[reqIdx]
            for (nodeIdx, node) in requester.chain.enumerated() {
                let name = ProcessIdentity.displayName(of: node)
                let titleSuffix: String
                if node.processTitle.isEmpty || node.processTitle.hasPrefix("/") || node.processTitle == name {
                    titleSuffix = ""
                } else {
                    titleSuffix = " (\(node.processTitle))"
                }
                let exe = node.executablePath.isEmpty ? "(unknown executable)" : abbreviatePath(node.executablePath)
                let marker = selectedIdx == nodeIdx ? "▸" : "•"
                lines.append("  \(marker) \(name)\(titleSuffix) — \(exe) [pid \(node.pid)]")
            }
        }

        var header = """
        \(headline())
        Browser: \(targetLine)
        Initiator: \(initiator)
        Always Allow saves: \(rulePreview)
        """
        if let warning = broadRuleWarning() {
            header += "\nWarning: \(warning)"
        }
        return "\(header)\n\n\(lines.joined(separator: "\n"))"
    }
}
