import XCTest
@testable import ChromeMCPAllowCore

final class PolicyStoreTests: XCTestCase {
    private var tempDir: URL!
    private var policyURL: URL!

    override func setUp() {
        super.setUp()
        tempDir = makeTempDirectory("policy")
        policyURL = tempDir.appendingPathComponent("policy.json")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    func testPolicyJSONRoundTrip() throws {
        let store = PolicyStore(policyURL: policyURL)
        let created = Date(timeIntervalSince1970: 1_700_000_000)
        let rule = AllowRule(
            kind: .executablePath, value: agyExecutable, displayName: "agy", decision: .allow, createdAt: created)
        try store.add(rule)

        let reloaded = PolicyStore(policyURL: policyURL)
        try reloaded.load()
        XCTAssertEqual(reloaded.rules, [rule])
        XCTAssertEqual(reloaded.rules.first?.createdAt, created)

        let json = try String(contentsOf: policyURL, encoding: .utf8)
        XCTAssertFalse(json.contains("\\/"), "Executable paths should not have escaped forward slashes")
        XCTAssertTrue(json.contains("\"\(agyExecutable)\""))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        XCTAssertEqual(object["version"] as? Int, 1)
        let rules = try XCTUnwrap(object["rules"] as? [[String: Any]])
        XCTAssertEqual(rules.count, 1)
        XCTAssertEqual(rules.first?["kind"] as? String, "executablePath")
        XCTAssertEqual(rules.first?["value"] as? String, agyExecutable)
        XCTAssertEqual(rules.first?["decision"] as? String, "allow")
    }

    func testDefaultPolicyURLUsesEnvironmentOverride() {
        let url = PolicyStore.defaultPolicyURL(environment: ["CHROME_MCP_ALLOW_POLICY": "/tmp/custom/policy.json"])
        XCTAssertEqual(url.path, "/tmp/custom/policy.json")

        let defaultURL = PolicyStore.defaultPolicyURL(environment: [:])
        XCTAssertTrue(defaultURL.path.hasSuffix("/Library/Application Support/ChromeMCPAllow/policy.json"))
    }

    func testDefaultLogURLUsesEnvironmentOverride() {
        let url = AppLog.defaultLogURL(environment: ["CHROME_MCP_ALLOW_LOG": "/tmp/custom/app.log"])
        XCTAssertEqual(url.path, "/tmp/custom/app.log")

        let defaultURL = AppLog.defaultLogURL(environment: [:])
        XCTAssertTrue(defaultURL.path.hasSuffix("/Library/Logs/ChromeMCPAllow.log"))
    }

    func testMissingPolicyFileYieldsEmptyRules() throws {
        let store = PolicyStore(policyURL: policyURL)
        try store.load()
        XCTAssertTrue(store.rules.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: policyURL.path))
    }

    func testMalformedPolicyFileThrows() throws {
        try Data("{ not json".utf8).write(to: policyURL)
        let store = PolicyStore(policyURL: policyURL)
        XCTAssertThrowsError(try store.load())
    }

    func testAddReplacesDuplicateAndRemovePersists() throws {
        let store = PolicyStore(policyURL: policyURL)
        let first = AllowRule(kind: .executablePath, value: agyExecutable, displayName: "old")
        let updated = AllowRule(kind: .executablePath, value: agyExecutable, displayName: "new")
        try store.add(first)
        try store.add(updated)
        XCTAssertEqual(store.rules.count, 1)
        XCTAssertEqual(store.rules.first?.displayName, "new")

        try store.add(AllowRule(kind: .processTitle, value: "pi", displayName: "pi"))
        XCTAssertEqual(store.rules.count, 2)

        let reloaded = PolicyStore(policyURL: policyURL)
        try reloaded.load()
        XCTAssertEqual(reloaded.rules.count, 2)

        try store.remove(updated)
        let afterRemove = PolicyStore(policyURL: policyURL)
        try afterRemove.load()
        XCTAssertEqual(afterRemove.rules.map(\.key), ["processTitle:pi"])
    }

    func testExecutablePathRuleMatchesChain() {
        let rule = AllowRule(kind: .executablePath, value: agyExecutable, displayName: "agy")
        let chain = agyChain()
        XCTAssertTrue(rule.matches(chain: chain))
        XCTAssertFalse(rule.matches(chain: piChain()))
        XCTAssertFalse(rule.matches(chain: detachedChain()))
    }

    func testProcessTitleRuleMatchesChain() {
        let rule = AllowRule(kind: .processTitle, value: "pi", displayName: "pi")
        XCTAssertTrue(rule.matches(chain: piChain()))
        XCTAssertFalse(rule.matches(chain: agyChain()))
        XCTAssertFalse(rule.matches(chain: detachedChain()))
        // A title must match exactly, not by prefix.
        XCTAssertFalse(AllowRule(kind: .processTitle, value: "p").matches(chain: piChain()))
    }

    func testChainSignatureRuleMatchesOnlyIdenticalRuntimeChain() throws {
        let chain = detachedChain()
        let rule = try XCTUnwrap(ProcessIdentity.defaultRule(for: chain))
        XCTAssertEqual(rule.kind, .chainSignature)
        XCTAssertTrue(rule.matches(chain: detachedChain()))

        var differentExecutable = detachedChain()
        differentExecutable[1] = node(51000, 1, exe: "/opt/homebrew/Cellar/node/27.0.0/bin/node", title: "node")
        XCTAssertFalse(rule.matches(chain: differentExecutable))
    }

    func testDenyRuleNeverMatches() {
        let rule = AllowRule(kind: .executablePath, value: agyExecutable, decision: .deny)
        XCTAssertFalse(rule.matches(chain: agyChain()))
    }

    func testSymlinkExecutablePathMatchesResolvedPath() throws {
        let symlinkDir = tempDir.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: symlinkDir, withIntermediateDirectories: true)
        let realBinary = tempDir.appendingPathComponent("agy-real")
        FileManager.default.createFile(atPath: realBinary.path, contents: Data("#!/bin/sh\n".utf8))
        let symlink = symlinkDir.appendingPathComponent("agy")
        try FileManager.default.createSymbolicLink(atPath: symlink.path, withDestinationPath: realBinary.path)

        let rule = AllowRule(kind: .executablePath, value: symlink.path)
        let chain = [node(100, 1, exe: realBinary.path, title: symlink.path), launchdNode]
        XCTAssertTrue(rule.matches(chain: chain))
    }

    func testLoadDoesNotRewritePolicyFile() throws {
        try Data("{\"version\":1,\"rules\":[]}".utf8).write(to: policyURL)
        let before = try Data(contentsOf: policyURL)

        let store = PolicyStore(policyURL: policyURL)
        try store.load()
        XCTAssertTrue(store.rules.isEmpty)

        let after = try Data(contentsOf: policyURL)
        XCTAssertEqual(after, before)
    }

    /// F7: matching only consults persisted rules; "Allow Once" is a press-only action and
    /// leaves no in-memory rule behind.
    func testMatchingOnlyUsesPersistedRules() throws {
        let store = PolicyStore(policyURL: policyURL)
        try store.load()
        XCTAssertNil(store.matchingRule(for: piChain()))

        try store.add(AllowRule(kind: .processTitle, value: "pi", displayName: "pi"))
        XCTAssertEqual(store.matchingRule(for: piChain())?.key, "processTitle:pi")
        XCTAssertNil(store.matchingRule(for: detachedChain()))
    }

    /// F8: an empty chain never matches any rule, including a hand-written empty signature.
    func testEmptyChainNeverMatchesRules() throws {
        let store = PolicyStore(policyURL: policyURL)
        try store.add(AllowRule(kind: .chainSignature, value: ""))
        try store.add(AllowRule(kind: .processTitle, value: "pi"))
        XCTAssertNil(store.matchingRule(for: []))
        XCTAssertNil(store.matchingRule(for: [launchdNode]))
    }

    /// F15: when the write fails, the in-memory rules must stay unchanged (mutation + write
    /// are one atomic step under the store's lock).
    func testFailedWriteLeavesInMemoryRulesUnchanged() throws {
        // Point the policy URL at a directory so the atomic write cannot succeed.
        let directoryAsPolicy = tempDir.appendingPathComponent("not-a-file", isDirectory: true)
        try FileManager.default.createDirectory(at: directoryAsPolicy, withIntermediateDirectories: true)
        let store = PolicyStore(policyURL: directoryAsPolicy)
        XCTAssertThrowsError(try store.add(AllowRule(kind: .processTitle, value: "pi")))
        XCTAssertTrue(store.rules.isEmpty)

        let good = PolicyStore(policyURL: policyURL)
        try good.add(AllowRule(kind: .processTitle, value: "pi"))
        XCTAssertEqual(good.rules.count, 1)
        try good.remove(AllowRule(kind: .processTitle, value: "pi"))
        XCTAssertTrue(good.rules.isEmpty)
        XCTAssertEqual(try PolicyStore(policyURL: policyURL).reload(), [])
    }

    func testAppLogRotatesWhenExceedingMaxSizeAndRecoversAfterExternalDelete() throws {
        let logURL = tempDir.appendingPathComponent("rotate.log")
        let backupURL = URL(fileURLWithPath: logURL.path + ".1")
        let log = AppLog(fileURL: logURL, maxFileSize: 120)

        log.log("first-line-payload-0123456789-abcdefghijklmnopqrstuvwxyz")
        log.log("second-line-payload-0123456789-abcdefghijklmnopqrstuvwxyz")
        XCTAssertTrue(FileManager.default.fileExists(atPath: backupURL.path), "oversized log should rotate to .1")
        XCTAssertTrue(logContents(log).contains("second-line-payload"))
        XCTAssertTrue((try String(contentsOf: backupURL, encoding: .utf8)).contains("first-line-payload"))

        // External deletion: subsequent log call recreates the file cleanly.
        try FileManager.default.removeItem(at: logURL)
        log.log("after-delete")
        XCTAssertTrue(logContents(log).contains("after-delete"))
    }
}
