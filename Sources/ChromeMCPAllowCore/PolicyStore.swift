import Foundation

public enum RuleKind: String, Codable, CaseIterable {
    /// Absolute executable path of the initiating binary (e.g. `/Users/rxliuli/.local/bin/agy`).
    case executablePath
    /// Process title of a runtime process (e.g. `pi` on node).
    case processTitle
    /// SHA-256 digest of an ordered runtime-only ancestry chain.
    case chainSignature
}

public enum PolicyDecision: String, Codable {
    case allow
    case deny
}

/// One saved allow rule. The policy file schema keeps `decision` open for future use; the app
/// only ever persists `allow` rules (Deny is once-only and presses Cancel on Chrome's prompt).
public struct AllowRule: Codable, Equatable, Hashable {
    public var kind: RuleKind
    public var value: String
    public var displayName: String?
    public var decision: PolicyDecision
    public var createdAt: Date?

    public init(
        kind: RuleKind,
        value: String,
        displayName: String? = nil,
        decision: PolicyDecision = .allow,
        createdAt: Date? = nil
    ) {
        self.kind = kind
        self.value = value
        self.displayName = displayName
        self.decision = decision
        self.createdAt = createdAt
    }

    public var key: String { "\(kind.rawValue):\(value)" }

    public var title: String {
        if let displayName, !displayName.isEmpty { return displayName }
        return value
    }

    /// True when this rule authorizes a client with the given ancestry chain.
    public func matches(chain: [ProcessNode]) -> Bool {
        matches(chain: chain, preResolvedRulePath: nil)
    }

    func matches(chain: [ProcessNode], preResolvedRulePath: String?) -> Bool {
        guard decision == .allow, !chain.isEmpty else { return false }
        switch kind {
        case .executablePath:
            return chain.contains { node in
                pathsEqual(node.executablePath, value, resolvedRHS: preResolvedRulePath)
                    || pathsEqual(node.processTitle, value, resolvedRHS: preResolvedRulePath)
            }
        case .processTitle:
            return chain.contains { $0.processTitle == value }
        case .chainSignature:
            guard !value.isEmpty else { return false }
            return ProcessIdentity.chainSignature(of: chain) == value
        }
    }
}

private func pathsEqual(_ lhs: String, _ rhs: String, resolvedRHS: String? = nil) -> Bool {
    guard !lhs.isEmpty, !rhs.isEmpty, rhs.hasPrefix("/") else { return false }
    if lhs == rhs { return true }
    let canonicalRHS = resolvedRHS ?? URL(fileURLWithPath: rhs).resolvingSymlinksInPath().path
    if lhs == canonicalRHS { return true }
    // Only invoke realpath on lhs if it looks like an absolute path (avoids syscall on bare titles).
    guard lhs.hasPrefix("/") else { return false }
    let resolvedLHS = URL(fileURLWithPath: lhs).resolvingSymlinksInPath().path
    return resolvedLHS == canonicalRHS
}

/// On-disk JSON layout of the policy file.
public struct PolicyFile: Codable, Equatable {
    public var version: Int
    public var rules: [AllowRule]

    public init(version: Int = 1, rules: [AllowRule] = []) {
        self.version = version
        self.rules = rules
    }
}

public enum PolicyStoreError: LocalizedError {
    case invalidPolicy(path: String, underlying: Error)

    public var errorDescription: String? {
        switch self {
        case .invalidPolicy(let path, let underlying):
            return "Invalid policy file at \(path): \(underlying.localizedDescription)"
        }
    }
}

/// Loads and persists allow rules in a JSON policy file. "Allow Once" never touches this store:
/// it only presses Allow for the current prompt and persists nothing.
public final class PolicyStore {
    public let policyURL: URL
    private let lock = NSLock()
    private var storedRules: [AllowRule] = []
    /// Cached canonical symlink-resolved paths for `executablePath` rules, keyed by rule.value.
    private var resolvedPaths: [String: String] = [:]

    public init(policyURL: URL = PolicyStore.defaultPolicyURL()) {
        self.policyURL = policyURL
    }

    /// `CHROME_MCP_ALLOW_POLICY` overrides the default
    /// `~/Library/Application Support/ChromeMCPAllow/policy.json`.
    public static func defaultPolicyURL(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let raw = environment["CHROME_MCP_ALLOW_POLICY"], !raw.isEmpty {
            return URL(fileURLWithPath: (raw as NSString).expandingTildeInPath)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base
            .appendingPathComponent("ChromeMCPAllow", isDirectory: true)
            .appendingPathComponent("policy.json")
    }

    /// Persisted rules (in file order).
    public var rules: [AllowRule] {
        withLock { storedRules }
    }

    /// Loads the policy file. A missing file yields no rules; malformed JSON throws.
    public func load() throws {
        let data: Data
        if FileManager.default.fileExists(atPath: policyURL.path) {
            data = try Data(contentsOf: policyURL)
        } else {
            withLock {
                storedRules = []
                resolvedPaths = [:]
            }
            return
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let file: PolicyFile
        do {
            file = try decoder.decode(PolicyFile.self, from: data)
        } catch {
            throw PolicyStoreError.invalidPolicy(path: policyURL.path, underlying: error)
        }
        let preResolved = Self.resolveRulePaths(file.rules)
        withLock {
            storedRules = file.rules
            resolvedPaths = preResolved
        }
    }

    /// Reloads from disk; returns the rules or throws `PolicyStoreError`.
    @discardableResult
    public func reload() throws -> [AllowRule] {
        try load()
        return rules
    }

    /// Writes an empty policy file if none exists yet (used by "Open Policy File").
    public func ensureFileExists() throws {
        try withLock {
            guard !FileManager.default.fileExists(atPath: policyURL.path) else { return }
            try write(storedRules)
        }
    }

    /// Persists the current rules atomically.
    public func save() throws {
        try withLock { try write(storedRules) }
    }

    /// Adds (or replaces by kind + value) a rule and saves the file. Mutation and write happen
    /// inside one lock so concurrent menu removals and watcher additions cannot interleave.
    public func add(_ rule: AllowRule) throws {
        try withLock {
            var updated = storedRules
            updated.removeAll { $0.key == rule.key }
            updated.append(rule)
            try write(updated)
            storedRules = updated
            if rule.kind == .executablePath, rule.value.hasPrefix("/") {
                resolvedPaths[rule.value] = URL(fileURLWithPath: rule.value).resolvingSymlinksInPath().path
            }
        }
    }

    /// Removes a rule by kind + value and saves the file (mutation + write under one lock).
    public func remove(_ rule: AllowRule) throws {
        try withLock {
            let updated = storedRules.filter { $0.key != rule.key }
            try write(updated)
            storedRules = updated
            resolvedPaths = Self.resolveRulePaths(updated)
        }
    }

    /// First persisted rule matching the chain. An empty chain never matches.
    public func matchingRule(for chain: [ProcessNode]) -> AllowRule? {
        guard !chain.isEmpty else { return nil }
        let (persisted, pathCache) = withLock { (storedRules, resolvedPaths) }
        return persisted.first(where: { rule in
            rule.matches(chain: chain, preResolvedRulePath: pathCache[rule.value])
        })
    }

    private static func resolveRulePaths(_ rules: [AllowRule]) -> [String: String] {
        var cache: [String: String] = [:]
        for rule in rules where rule.kind == .executablePath && rule.value.hasPrefix("/") {
            cache[rule.value] = URL(fileURLWithPath: rule.value).resolvingSymlinksInPath().path
        }
        return cache
    }

    // MARK: - Private

    private func write(_ rules: [AllowRule]) throws {
        let directory = policyURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(PolicyFile(rules: rules))
        try data.write(to: policyURL, options: .atomic)
    }

    private func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
}
