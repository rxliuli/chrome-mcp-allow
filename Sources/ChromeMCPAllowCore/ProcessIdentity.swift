import CryptoKit
import Foundation

/// Result of reducing an ancestry chain to an identity that can be stored in the policy file.
public struct ChainIdentity: Equatable {
    /// Nearest process in the chain that is not a generic runtime, wrapper, shell or terminal.
    public let initiator: ProcessNode?
    /// `initiator.executablePath` for a real binary (e.g. `/Users/rxliuli/.local/bin/agy`),
    /// or its process title when a runtime sets a distinct title (e.g. `pi` on node).
    public let initiatorValue: String?
    /// Stable digest over the ordered chain (launchd excluded). Used when no initiator exists.
    public let chainSignature: String
    /// Short readable names for each process, nearest first (for logs and alerts).
    public let displayNames: [String]
}

/// The identity heuristic.
///
/// Rules match if a saved value appears anywhere in the client's ancestor chain. When the
/// user chooses "Always Allow", the rule is derived as follows:
/// 1. Walk the chain from the client upwards. Skip generic runtimes/wrappers/shells/terminals:
///    node/package runners, shells, `env`/`login`/`launchd`, `chrome-devtools-mcp`, Terminal and
///    iTerm processes, and general-purpose interpreters (`python*`, `ruby`, `perl`, `java`,
///    `php`, `osascript`, `uv`, `uvx`, `pipx`).
/// 2. The first remaining process is the initiator:
///    - a real binary (e.g. `/Users/rxliuli/.local/bin/agy`) → `executablePath` rule;
///    - a runtime that carries its own process title (e.g. `pi` runs on node with
///      `process.title = "pi"`) → `processTitle` rule.
/// 3. If the whole chain is only runtimes (e.g. a detached `node` trigger:
///    `chrome-devtools-mcp → node → launchd`, or a script run by `python3`), store a
///    `chainSignature` rule: the SHA-256 over the ordered `executablePath|processTitle` pairs
///    of the chain excluding launchd. It is stable for repeat connections from the same
///    runtime chain and tighter than approving every `python3` process. An empty/unresolvable
///    chain never yields a rule.
public enum ProcessIdentity {
    /// Names that only describe a runtime, wrapper, shell, interpreter or terminal and
    /// therefore never identify which app asked Chrome to start remote debugging.
    public static let genericNames: Set<String> = [
        "node", "npm", "npx", "yarn", "pnpm", "bun", "deno",
        "sh", "bash", "zsh", "fish", "dash", "ksh", "tcsh",
        "env", "login", "launchd",
        "chrome-devtools-mcp",
        "Terminal", "iTerm", "iTerm2",
        "Ghostty", "ghostty", "WezTerm", "wezterm-gui", "Warp",
        "Alacritty", "alacritty", "kitty", "tmux", "screen",
        "python", "python2", "python3", "ruby", "perl", "java", "php",
        "osascript", "uv", "uvx", "pipx",
    ]

    public static let genericPrefixes: [String] = ["iTermServer"]

    private static let lowercasedGenericNames: Set<String> = Set(genericNames.map { $0.lowercased() })
    private static let lowercasedGenericPrefixes: [String] = genericPrefixes.map { $0.lowercased() }

    public static func isGenericName(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        // Login shells report titles like "-zsh".
        let cleaned = trimmed.hasPrefix("-") ? String(trimmed.dropFirst()) : trimmed
        guard !cleaned.isEmpty else { return true }
        let lowered = cleaned.lowercased()
        if lowercasedGenericNames.contains(lowered) { return true }
        if lowered.hasPrefix("python") {
            let suffix = lowered.dropFirst("python".count)
            // Versioned interpreter binaries such as python3.12 or Python3.12 are just as generic.
            if !suffix.isEmpty, suffix.allSatisfy({ $0.isNumber || $0 == "." }) { return true }
        }
        return lowercasedGenericPrefixes.contains { lowered.hasPrefix($0) }
    }

    /// True when the node represents `launchd` (PID 1), which is shown for context only and
    /// must never be selected or persisted as an allow rule.
    public static func isLaunchd(_ node: ProcessNode) -> Bool {
        node.pid == 1 || (node.executablePath as NSString).lastPathComponent.lowercased() == "launchd"
    }

    /// True when the process is a generic runtime, wrapper, shell, interpreter, terminal, or
    /// `launchd` (i.e. carries no app-specific identity of its own).
    public static func isGenericProcess(_ node: ProcessNode) -> Bool {
        identityValue(of: node) == nil
    }

    /// True when the user may select this process node in the confirmation panel.
    public static func isSelectable(_ node: ProcessNode) -> Bool {
        guard !isLaunchd(node) else { return false }
        if identityValue(of: node) != nil { return true }
        return !node.executablePath.isEmpty && node.executablePath.hasPrefix("/")
    }

    /// Derives a single-process allow rule directly from a user-selected `ProcessNode`:
    /// - `launchd` (PID 1) always returns `nil`.
    /// - A standalone executable returns an `executablePath` rule.
    /// - A generic runtime with a non-generic `processTitle` (e.g. `pi` on `node`) returns a
    ///   `processTitle` rule.
    /// - An explicitly selected generic runtime/shell/terminal returns an `executablePath` rule
    ///   (never a forced `chainSignature`).
    public static func rule(for node: ProcessNode) -> AllowRule? {
        guard !isLaunchd(node) else { return nil }
        if let value = identityValue(of: node) {
            if value.hasPrefix("/") {
                let name = (value as NSString).lastPathComponent
                return AllowRule(
                    kind: .executablePath,
                    value: value,
                    displayName: name.isEmpty ? value : name,
                    decision: .allow,
                    createdAt: Date())
            }
            return AllowRule(
                kind: .processTitle,
                value: value,
                displayName: value,
                decision: .allow,
                createdAt: Date())
        }
        guard !node.executablePath.isEmpty, node.executablePath.hasPrefix("/") else { return nil }
        let name = (node.executablePath as NSString).lastPathComponent
        return AllowRule(
            kind: .executablePath,
            value: node.executablePath,
            displayName: name.isEmpty ? node.executablePath : name,
            decision: .allow,
            createdAt: Date())
    }

    /// The non-generic identity carried by one process, or nil when the process is only a
    /// runtime/wrapper/shell/interpreter/terminal.
    public static func identityValue(of node: ProcessNode) -> String? {
        let executableBase = (node.executablePath as NSString).lastPathComponent
        if !node.executablePath.isEmpty, !isGenericName(executableBase) {
            return node.executablePath
        }
        let title = node.processTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return nil }
        if title.hasPrefix("/") {
            let titleBase = (title as NSString).lastPathComponent
            return isGenericName(titleBase) ? nil : title
        }
        let firstToken = String(title.split(separator: " ").first ?? "")
        guard !firstToken.isEmpty else { return nil }
        if isGenericName(firstToken) || isGenericName((firstToken as NSString).lastPathComponent) {
            return nil
        }
        return title
    }

    public static func analyze(chain: [ProcessNode]) -> ChainIdentity {
        let initiator = chain.first { identityValue(of: $0) != nil }
        let initiatorValue = initiator.flatMap { identityValue(of: $0) }
        return ChainIdentity(
            initiator: initiator,
            initiatorValue: initiatorValue,
            chainSignature: chainSignature(of: chain),
            displayNames: chain.map { displayName(of: $0) }
        )
    }

    /// SHA-256 over the ordered `executablePath|processTitle` pairs of the chain, excluding
    /// launchd and its pid. Stable for repeat connections from the same runtime chain.
    /// Returns an empty string when nothing remains after excluding launchd (empty or
    /// unresolvable chain), so such chains can never be hashed into a catch-all empty rule.
    public static func chainSignature(of chain: [ProcessNode]) -> String {
        let relevant = chain.filter { !isLaunchd($0) }
        guard !relevant.isEmpty else { return "" }
        let payload = relevant.map { "\($0.executablePath)|\($0.processTitle)" }.joined(separator: ">")
        let digest = SHA256.hash(data: Data(payload.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func displayName(of node: ProcessNode) -> String {
        let title = node.processTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty {
            if title.hasPrefix("/") {
                return (title as NSString).lastPathComponent
            }
            let firstToken = String(title.split(separator: " ").first ?? "")
            if !firstToken.isEmpty { return firstToken }
        }
        let executableBase = (node.executablePath as NSString).lastPathComponent
        if !executableBase.isEmpty { return executableBase }
        return "pid \(node.pid)"
    }

    /// Rule persisted when the user chooses "Always Allow" for a chain. Returns nil for an
    /// empty/unresolvable chain: no rule is created rather than a rule keyed on an empty hash.
    public static func defaultRule(for chain: [ProcessNode]) -> AllowRule? {
        guard !chain.isEmpty else { return nil }
        let identity = analyze(chain: chain)
        if let initiator = identity.initiator, let nodeRule = rule(for: initiator) {
            return nodeRule
        }
        let signature = identity.chainSignature
        guard !signature.isEmpty else { return nil }
        let names = identity.displayNames.prefix(4).joined(separator: " → ")
        let suffix = identity.displayNames.count > 4 ? " → …" : ""
        return AllowRule(
            kind: .chainSignature,
            value: signature,
            displayName: "Chain: \(names)\(suffix)",
            decision: .allow,
            createdAt: Date())
    }
}
