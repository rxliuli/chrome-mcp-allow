import XCTest
@testable import ChromeMCPAllowCore

final class ProcessIdentityTests: XCTestCase {
    func testAgyChainResolvesToAgyExecutablePath() {
        let identity = ProcessIdentity.analyze(chain: agyChain())
        XCTAssertEqual(identity.initiator?.pid, 41548)
        XCTAssertEqual(identity.initiatorValue, agyExecutable)
        XCTAssertNil(identity.initiator?.processTitle.range(of: "npm"))
    }

    func testPiChainResolvesToPiProcessTitle() {
        let identity = ProcessIdentity.analyze(chain: piChain())
        XCTAssertEqual(identity.initiator?.pid, 41365)
        XCTAssertEqual(identity.initiatorValue, "pi")
        // Skips chrome-devtools-mcp, node, bash, zsh, login, iTermServer and iTerm2.
        XCTAssertEqual(identity.displayNames.first, "chrome-devtools-mcp")
    }

    func testDetachedRuntimeOnlyChainHasNoInitiatorAndUsesStableSignature() {
        let first = ProcessIdentity.analyze(chain: detachedChain(mcpPID: 51001, triggerPID: 51000))
        let second = ProcessIdentity.analyze(chain: detachedChain(mcpPID: 62001, triggerPID: 62000))
        XCTAssertNil(first.initiator)
        XCTAssertNil(first.initiatorValue)
        XCTAssertEqual(first.chainSignature.count, 64)
        // PIDs differ between connections; the signature is identical.
        XCTAssertEqual(first.chainSignature, second.chainSignature)
        XCTAssertEqual(first.displayNames, ["chrome-devtools-mcp", "node", "launchd"])
    }

    func testChainSignatureIgnoresLaunchd() {
        let withLaunchd = piChain()
        let withoutLaunchd = withLaunchd.filter { $0.pid != 1 }
        XCTAssertEqual(
            ProcessIdentity.chainSignature(of: withLaunchd),
            ProcessIdentity.chainSignature(of: withoutLaunchd))
    }

    func testChainSignatureDiffersForDifferentChains() {
        XCTAssertNotEqual(
            ProcessIdentity.chainSignature(of: agyChain()),
            ProcessIdentity.chainSignature(of: piChain()))
        XCTAssertNotEqual(
            ProcessIdentity.chainSignature(of: piChain()),
            ProcessIdentity.chainSignature(of: detachedChain()))
    }

    func testGenericNameDetection() {
        for name in [
            "node", "npm", "npx", "sh", "bash", "zsh", "-zsh", "fish", "login", "launchd",
            "iTerm2", "iTermServer-3.7.6", "Terminal", "chrome-devtools-mcp", "env",
            "Ghostty", "ghostty", "WezTerm", "wezterm-gui", "Warp",
            "Alacritty", "alacritty", "kitty", "tmux", "screen",
            // F9: general-purpose interpreters are runtimes, never an initiator identity.
            "python", "python2", "python3", "python3.12", "ruby", "perl", "java", "php",
            "osascript", "uv", "uvx", "pipx",
        ] {
            XCTAssertTrue(ProcessIdentity.isGenericName(name), "\(name) should be generic")
        }
        for name in ["pi", "agy", "Google Chrome", "python-tool", "uvicorn-app"] {
            XCTAssertFalse(ProcessIdentity.isGenericName(name), "\(name) should not be generic")
        }
    }

    func testIdentityValueHandlesProcessTitles() {
        // node with default title → generic.
        XCTAssertNil(
            ProcessIdentity.identityValue(
                of: node(1, 1, exe: nodeExecutable, title: nodeExecutable)))
        // node with title "npm exec ..." → generic.
        XCTAssertNil(
            ProcessIdentity.identityValue(
                of: node(1, 1, exe: nodeExecutable, title: "npm exec chrome-devtools-mcp@latest")))
        // node that sets process.title = "pi" → identity "pi".
        XCTAssertEqual(
            ProcessIdentity.identityValue(of: node(1, 1, exe: nodeExecutable, title: "pi")), "pi")
        // Real binary → executable path.
        XCTAssertEqual(
            ProcessIdentity.identityValue(of: node(1, 1, exe: agyExecutable, title: agyExecutable)),
            agyExecutable)
    }

    /// F9: a python-based client must not save a blanket `executablePath:/usr/bin/python3` rule.
    func testInterpreterInitiatorFallsThroughToStricterIdentity() {
        let pythonChain = [
            node(60001, 60000, exe: nodeExecutable, title: "chrome-devtools-mcp"),
            node(60000, 1, exe: "/usr/bin/python3", title: "/usr/bin/python3"),
            launchdNode,
        ]
        let identity = ProcessIdentity.analyze(chain: pythonChain)
        XCTAssertNil(identity.initiator)
        let rule = ProcessIdentity.defaultRule(for: pythonChain)
        XCTAssertEqual(rule?.kind, .chainSignature)
        XCTAssertNotEqual(rule?.value, "/usr/bin/python3")
        // A python tool that sets its own process title gets the tighter processTitle rule.
        let titledChain = [
            node(60001, 60000, exe: nodeExecutable, title: "chrome-devtools-mcp"),
            node(60000, 1, exe: "/usr/bin/python3", title: "my-debug-tool"),
            launchdNode,
        ]
        let titledRule = ProcessIdentity.defaultRule(for: titledChain)
        XCTAssertEqual(titledRule?.kind, .processTitle)
        XCTAssertEqual(titledRule?.value, "my-debug-tool")
    }

    func testDefaultRuleForAgyIsExecutablePathAndMatches() throws {
        let rule = try XCTUnwrap(ProcessIdentity.defaultRule(for: agyChain()))
        XCTAssertEqual(rule.kind, .executablePath)
        XCTAssertEqual(rule.value, agyExecutable)
        XCTAssertEqual(rule.displayName, "agy")
        XCTAssertEqual(rule.decision, .allow)
        XCTAssertTrue(rule.matches(chain: agyChain()))
        XCTAssertFalse(rule.matches(chain: piChain()))
    }

    func testDefaultRuleForPiIsProcessTitleAndMatchesRepeatChains() throws {
        let rule = try XCTUnwrap(ProcessIdentity.defaultRule(for: piChain()))
        XCTAssertEqual(rule.kind, .processTitle)
        XCTAssertEqual(rule.value, "pi")
        XCTAssertEqual(rule.displayName, "pi")
        XCTAssertTrue(rule.matches(chain: piChain()))
        XCTAssertFalse(rule.matches(chain: detachedChain()))
        XCTAssertFalse(rule.matches(chain: agyChain()))
    }

    func testDefaultRuleForDetachedChainIsChainSignatureAndMatchesRepeatConnections() throws {
        let rule = try XCTUnwrap(
            ProcessIdentity.defaultRule(for: detachedChain(mcpPID: 51001, triggerPID: 51000)))
        XCTAssertEqual(rule.kind, .chainSignature)
        XCTAssertEqual(rule.value, ProcessIdentity.chainSignature(of: detachedChain()))
        XCTAssertEqual(rule.displayName, "Chain: chrome-devtools-mcp → node → launchd")
        XCTAssertTrue(rule.matches(chain: detachedChain(mcpPID: 77777, triggerPID: 77776)))
        XCTAssertFalse(rule.matches(chain: piChain()))
    }

    /// F8: an empty/unresolvable chain must never produce a catch-all empty-hash rule.
    func testEmptyChainNeverProducesRuleOrSignature() {
        XCTAssertEqual(ProcessIdentity.chainSignature(of: []), "")
        XCTAssertEqual(ProcessIdentity.chainSignature(of: [launchdNode]), "")
        XCTAssertNil(ProcessIdentity.defaultRule(for: []))
        XCTAssertNil(ProcessIdentity.defaultRule(for: [launchdNode]))

        let emptySignatureRule = AllowRule(kind: .chainSignature, value: "")
        XCTAssertFalse(emptySignatureRule.matches(chain: []))
        XCTAssertFalse(emptySignatureRule.matches(chain: detachedChain()))
        // The old buggy rule (hash of the empty payload) must not match anything either.
        let emptyHashRule = AllowRule(
            kind: .chainSignature, value: "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        XCTAssertFalse(emptyHashRule.matches(chain: []))
    }
}
