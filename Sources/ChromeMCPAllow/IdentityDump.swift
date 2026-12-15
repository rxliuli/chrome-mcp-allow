import ChromeMCPAllowCore
import Foundation

/// Prints the production identity heuristic for a PID and its ancestry chain:
///   ChromeMCPAllow --identity <pid>
/// Used by the E2E harness to derive the expected rule from the real kernel chain instead of
/// reimplementing the heuristic in shell.
enum IdentityDump {
    static func run(arguments: [String]) -> Int32 {
        guard let raw = arguments.first, let pid = pid_t(raw), pid > 0 else {
            FileHandle.standardError.write(Data("usage: ChromeMCPAllow --identity <pid>\n".utf8))
            return 2
        }
        let chain = SystemProcessChainProvider().chain(for: pid)
        guard let rule = ProcessIdentity.defaultRule(for: chain) else {
            print("error=empty_chain")
            return 2
        }
        let identity = ProcessIdentity.analyze(chain: chain)
        print("kind=\(rule.kind.rawValue)")
        print("value=\(rule.value)")
        print("display_name=\(rule.displayName ?? "")")
        print("initiator=\(identity.initiatorValue ?? "none")")
        print("initiator_pid=\(identity.initiator?.pid ?? 0)")
        print("chain_signature=\(identity.chainSignature)")
        print("chain_count=\(chain.count)")
        for node in chain {
            print("chain pid=\(node.pid) ppid=\(node.ppid) exe=\(node.executablePath) title=\(node.processTitle)")
        }
        return 0
    }
}
