import ApplicationServices
import Foundation
@testable import ChromeMCPAllowCore

// MARK: - Fixtures

func makeTempDirectory(_ name: String = "cda-tests") -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

func node(_ pid: pid_t, _ ppid: pid_t, exe: String, title: String? = nil) -> ProcessNode {
    ProcessNode(pid: pid, ppid: ppid, executablePath: exe, processTitle: title ?? (exe as NSString).lastPathComponent)
}

let nodeExecutable = "/opt/homebrew/Cellar/node/26.13.1_4/bin/node"
let agyExecutable = "/Users/rxliuli/.local/bin/agy"
let launchdNode = node(1, 0, exe: "/sbin/launchd", title: "/sbin/launchd")

/// Mirrors a pi-spawned chrome-devtools-mcp connection observed on this machine.
func piChain() -> [ProcessNode] {
    [
        node(43489, 43483, exe: nodeExecutable, title: "chrome-devtools-mcp"),
        node(43483, 43481, exe: nodeExecutable, title: nodeExecutable),
        node(43481, 42916, exe: "/bin/bash", title: "/bin/bash"),
        node(42916, 41365, exe: nodeExecutable, title: nodeExecutable),
        node(41365, 41322, exe: nodeExecutable, title: "pi"),
        node(41322, 41321, exe: "/bin/zsh", title: "-zsh"),
        node(41321, 32949, exe: "/usr/bin/login", title: "/usr/bin/login"),
        node(32949, 32944, exe: "/Users/rxliuli/Library/Application Support/iTerm2/iTermServer-3.7.6", title: "/Users/rxliuli/Library/Application Support/iTerm2/iTermServer-3.7.6"),
        node(32944, 1, exe: "/Applications/iTerm.app/Contents/MacOS/iTerm2", title: "/Applications/iTerm.app/Contents/MacOS/iTerm2"),
        launchdNode,
    ]
}

/// Mirrors an agy-spawned chrome-devtools-mcp connection observed on this machine.
func agyChain() -> [ProcessNode] {
    [
        node(41572, 41553, exe: nodeExecutable, title: "chrome-devtools-mcp"),
        node(41553, 41548, exe: nodeExecutable, title: "npm exec chrome-devtools-mcp@latest --autoConnect --workspace=/"),
        node(41548, 1, exe: agyExecutable, title: agyExecutable),
        launchdNode,
    ]
}

/// A double-forked trigger: chrome-devtools-mcp → node → launchd (no identifiable initiator).
func detachedChain(mcpPID: pid_t = 51001, triggerPID: pid_t = 51000) -> [ProcessNode] {
    [
        node(mcpPID, triggerPID, exe: nodeExecutable, title: "chrome-devtools-mcp"),
        node(triggerPID, 1, exe: nodeExecutable, title: nodeExecutable),
        launchdNode,
    ]
}

// MARK: - Fakes

final class FakePromptController: ChromePromptControlling {
    enum Behavior {
        /// Press reports success and clears the prompt.
        case pressedClears
        /// Press reports success but the same prompt stays visible.
        case pressedNoEffect
        /// Press reports success, the old prompt closes, and a brand-new prompt appears
        /// (new generation) within the verify window.
        case pressedReplacesWithNewPrompt
        /// A different prompt (new generation) is visible at press time; nothing is pressed.
        case changed
        case notFound
        case failed(Int32)
    }

    private(set) var prompt: PromptSnapshot?
    private(set) var generation: UInt64 = 0
    var pressBehaviors: [Behavior] = []
    var fallbackResult: PromptFallbackResult = .dismissedByAxCancel
    var fallbackClearsPrompt = true
    var fallbackReplacesWithNewPrompt = false
    var chromeRunning = true
    var lastObservedSheetTitles: [String] = []
    var lastSheetScanTruncated = false
    var lastPromptScanReliable = true
    var lastPromptScanErrorCode: Int32?
    private(set) var pressedActions: [PromptAction] = []
    private(set) var fallbackCalls = 0
    private(set) var currentPromptCalls = 0
    private(set) var chromeRunningCalls = 0

    init(promptTitle: String? = nil) {
        if let promptTitle { showPrompt(title: promptTitle) }
    }

    func showPrompt(
        chromePID: pid_t = 43010,
        chromeBundleIdentifier: String = ChromeChannel.stable.bundleIdentifier,
        chromeDisplayName: String? = nil,
        title: String = "Allow remote debugging?",
        hasAllow: Bool = true,
        hasCancel: Bool = true,
        matchKind: PromptMatchKind = .title
    ) {
        generation &+= 1
        prompt = PromptSnapshot(
            chromePID: chromePID,
            chromeBundleIdentifier: chromeBundleIdentifier,
            chromeDisplayName: chromeDisplayName,
            title: title,
            hasAllowButton: hasAllow,
            hasCancelButton: hasCancel,
            generation: generation,
            matchKind: matchKind)
    }

    func clearPrompt() {
        prompt = nil
    }

    func restorePrompt(_ snapshot: PromptSnapshot) {
        prompt = snapshot
    }

    func isChromeRunning() -> Bool {
        chromeRunningCalls += 1
        return chromeRunning
    }

    func currentPrompt() -> PromptSnapshot? {
        currentPromptCalls += 1
        return prompt
    }

    func press(_ action: PromptAction, expecting expected: PromptSnapshot) -> PromptPressResult {
        pressedActions.append(action)
        guard let current = prompt else { return .notFound }
        guard current == expected else { return .changed(generation: current.generation) }
        let behavior = pressBehaviors.isEmpty ? .pressedClears : pressBehaviors.removeFirst()
        switch behavior {
        case .pressedClears:
            prompt = nil
            return .pressed
        case .pressedNoEffect:
            return .pressed
        case .pressedReplacesWithNewPrompt:
            showPrompt()
            return .pressed
        case .changed:
            showPrompt()
            return .changed(generation: generation)
        case .notFound:
            return .notFound
        case .failed(let code):
            return .actionFailed(code)
        }
    }

    @discardableResult
    func dismissWithFallback(expecting expected: PromptSnapshot) -> PromptFallbackResult {
        fallbackCalls += 1
        guard let current = prompt else { return .stalePrompt }
        guard current == expected else { return .stalePrompt }
        if fallbackReplacesWithNewPrompt {
            showPrompt()
            return .stalePrompt
        }
        if fallbackClearsPrompt { prompt = nil }
        return fallbackResult
    }
}

final class FakeConnectionLister: ConnectionListing {
    var clients: [ClientConnection] = []
    var serverPresenceOverride: ServerClientPresence?
    private(set) var listCalls = 0
    init(clients: [ClientConnection] = []) {
        self.clients = clients
    }
    func establishedClients() -> [ClientConnection] {
        listCalls += 1
        return clients
    }
    func serverClientPresence(forChromePID chromePID: pid_t) -> ServerClientPresence {
        if let override = serverPresenceOverride { return override }
        return clients.contains(where: { $0.matches(serverPID: chromePID) }) ? .active : .none
    }
}

final class FakeChainProvider: ProcessChainProviding {
    var chains: [pid_t: [ProcessNode]] = [:]
    init(chains: [pid_t: [ProcessNode]] = [:]) {
        self.chains = chains
    }
    func chain(for pid: pid_t) -> [ProcessNode] {
        chains[pid] ?? []
    }
}

final class FakeAXNode: AXTreeNode {
    let role: String
    let subrole: String
    let title: String
    let children: [any AXTreeNode]
    let sheets: [any AXTreeNode]
    var sheetsError: AXError?
    var childrenError: AXError?
    var pressError: AXError
    private(set) var pressCount = 0

    init(
        role: String,
        subrole: String = "",
        title: String = "",
        children: [any AXTreeNode] = [],
        sheets: [any AXTreeNode] = [],
        sheetsError: AXError? = nil,
        childrenError: AXError? = nil,
        pressError: AXError = .success
    ) {
        self.role = role
        self.subrole = subrole
        self.title = title
        self.children = children
        self.sheets = sheets
        self.sheetsError = sheetsError
        self.childrenError = childrenError
        self.pressError = pressError
    }

    func readSheets() -> (nodes: [any AXTreeNode], error: AXError?) {
        (sheets, sheetsError)
    }

    func readChildren() -> (nodes: [any AXTreeNode], error: AXError?) {
        (children, childrenError)
    }

    func performPress() -> AXError {
        pressCount += 1
        return pressError
    }
}

/// A huge non-sheet window child that counts how often its children are enumerated, proving
/// the prompt scan never descends into web content.
final class HugeSiblingNode: AXTreeNode {
    let role = "AXGroup"
    let subrole = ""
    let title = ""
    let sheets: [any AXTreeNode] = []
    private(set) var childrenAccessCount = 0
    private lazy var cachedChildren: [any AXTreeNode] = Array(
        repeating: FakeAXNode(role: "AXStaticText", title: "web content"), count: 3000)

    var children: [any AXTreeNode] {
        childrenAccessCount += 1
        return cachedChildren
    }

    func performPress() -> AXError { .success }
}

// MARK: - Synthetic DataPack fixture (Chrome locale.pak v5)

struct SyntheticDataPackSpec {
    var resources: [UInt16: String]
    var aliases: [UInt16: UInt16] = [:]  // alias id -> target resource id
    var prependBOM: Bool = false
    var appendNUL: Bool = false
}

/// Builds a minimal DataPack v5 byte stream with the same layout as Chrome's locale.pak:
/// header, sorted resource entries, 6-byte sentinel, sorted alias entries (index into the
/// resource entry array), then the concatenated string blob.
func buildDataPack(_ spec: SyntheticDataPackSpec) -> Data {
    let sortedIDs = spec.resources.keys.sorted()
    let resourceCount = sortedIDs.count
    let sortedAliases = spec.aliases.keys.sorted()
    let aliasCount = sortedAliases.count
    let dataStart = 12 + resourceCount * 6 + 6 + aliasCount * 4

    var blob: [UInt8] = []
    var offsets: [UInt16: UInt32] = [:]
    let bom: [UInt8] = [0xEF, 0xBB, 0xBF]
    for id in sortedIDs {
        offsets[id] = UInt32(dataStart + blob.count)
        if spec.prependBOM { blob.append(contentsOf: bom) }
        blob.append(contentsOf: Array((spec.resources[id] ?? "").utf8))
        if spec.appendNUL { blob.append(0) }
    }
    let fileSize = dataStart + blob.count

    var out: [UInt8] = []
    func appendU16(_ value: UInt16) {
        out.append(UInt8(value & 0xFF))
        out.append(UInt8((value >> 8) & 0xFF))
    }
    func appendU32(_ value: UInt32) {
        out.append(UInt8(value & 0xFF))
        out.append(UInt8((value >> 8) & 0xFF))
        out.append(UInt8((value >> 16) & 0xFF))
        out.append(UInt8((value >> 24) & 0xFF))
    }
    appendU32(5)  // version
    out.append(1)  // encoding UTF-8
    out.append(contentsOf: [0, 0, 0])  // reserved
    appendU16(UInt16(resourceCount))
    appendU16(UInt16(aliasCount))
    for id in sortedIDs {
        appendU16(id)
        appendU32(offsets[id]!)
    }
    // sentinel entry: id 0, offset = file size
    appendU16(0)
    appendU32(UInt32(fileSize))
    for aliasID in sortedAliases {
        let targetID = spec.aliases[aliasID]!
        let entryIndex = sortedIDs.firstIndex(of: targetID) ?? 0
        appendU16(aliasID)
        appendU16(UInt16(entryIndex))
    }
    out.append(contentsOf: blob)
    return Data(out)
}

func writeFixtureLocalePaks(root: URL, paks: [String: SyntheticDataPackSpec]) throws {
    let fm = FileManager.default
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    for (locale, spec) in paks {
        let dir = root.appendingPathComponent("\(locale).lproj", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try buildDataPack(spec).write(to: dir.appendingPathComponent("locale.pak"))
    }
}

func makeLog(in directory: URL) -> AppLog {
    AppLog(fileURL: directory.appendingPathComponent("app.log"))
}

func logContents(_ log: AppLog) -> String {
    (try? String(contentsOf: log.fileURL, encoding: .utf8)) ?? ""
}
