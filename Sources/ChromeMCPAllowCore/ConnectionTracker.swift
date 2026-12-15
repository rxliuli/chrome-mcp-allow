import Foundation

/// One client-side TCP connection to Chrome's remote debugging port.
///
/// Identity is `(pid, localPort)`; `processName` is informational only. The kernel command
/// name reported by `lsof` can change between polls (truncation, runtime renaming) and must not
/// make the same socket look like a new connection.
public struct ClientConnection: Codable, Hashable, Equatable {
    public let pid: pid_t
    /// Process command reported by `lsof` (best effort, for logging only).
    public let processName: String
    /// Client-side ephemeral port (`127.0.0.1:<localPort>->127.0.0.1:9222`).
    public let localPort: Int

    public init(pid: pid_t, processName: String, localPort: Int) {
        self.pid = pid
        self.processName = processName
        self.localPort = localPort
    }

    public static func == (lhs: ClientConnection, rhs: ClientConnection) -> Bool {
        lhs.pid == rhs.pid && lhs.localPort == rhs.localPort
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(pid)
        hasher.combine(localPort)
    }
}

public protocol ConnectionListing {
    /// Clients with an ESTABLISHED TCP connection to the remote debugging port
    /// (the Chrome-side/server rows are excluded).
    func establishedClients() -> [ClientConnection]
}

/// Lists established connections with `lsof -nP -Fpcn -iTCP:9222 -sTCP:ESTABLISHED`.
public struct LsofConnectionLister: ConnectionListing {
    public let port: Int
    public let lsofPath: String

    public init(port: Int = 9222, lsofPath: String = "/usr/sbin/lsof") {
        self.port = port
        self.lsofPath = lsofPath
    }

    public func establishedClients() -> [ClientConnection] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: lsofPath)
        process.arguments = ["-nP", "-Fpcn", "-iTCP:\(port)", "-sTCP:ESTABLISHED"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return []
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let output = String(decoding: data, as: UTF8.self)
        return LsofConnectionLister.parse(output: output, port: port)
    }

    /// Parses `lsof -Fpcn` output. Process blocks start with `p<pid>`, followed by `c<command>`,
    /// `f<fd>` and one `n<name>` line per socket. Only client rows pointing at the debugging
    /// port are returned:
    ///   `127.0.0.1:58959->127.0.0.1:9222` → pid, localPort 58959
    /// Server rows (`127.0.0.1:9222->127.0.0.1:58959`) and listening sockets are ignored.
    public static func parse(output: String, port: Int = 9222) -> [ClientConnection] {
        let loopbackHosts: Set<String> = ["127.0.0.1", "localhost", "::1", "[::1]"]
        var result: [ClientConnection] = []
        var seen = Set<ClientConnection>()
        var currentPID: pid_t?
        var currentName = ""
        for line in output.split(whereSeparator: \.isNewline) {
            guard let tag = line.first else { continue }
            let rest = String(line.dropFirst())
            switch tag {
            case "p":
                currentPID = pid_t(rest)
                currentName = ""
            case "c":
                currentName = rest
            case "n":
                guard let pid = currentPID else { continue }
                let parts = rest.components(separatedBy: "->")
                guard parts.count == 2 else { continue }
                let local = parts[0]
                let remote = parts[1]
                guard let remoteColon = remote.lastIndex(of: ":") else { continue }
                let remoteHost = String(remote[..<remoteColon])
                let remotePortText = String(remote[remote.index(after: remoteColon)...])
                guard Int(remotePortText) == port, loopbackHosts.contains(remoteHost) else { continue }
                guard let localColon = local.lastIndex(of: ":"),
                    let localPort = Int(local[local.index(after: localColon)...])
                else { continue }
                let connection = ClientConnection(pid: pid, processName: currentName, localPort: localPort)
                if seen.insert(connection).inserted {
                    result.append(connection)
                }
            default:
                continue
            }
        }
        return result
    }
}

/// Classifies established connections relative to a baseline so only connections created for
/// the prompt currently on screen are treated as requesters.
///
/// A new connection is deliberately NOT added to the baseline until it has survived
/// `settleInterval` without a prompt appearing, and never while a prompt is visible. That
/// closes the race where a connection is observed one tick before Chrome's prompt becomes
/// visible through Accessibility. If the prompt shows up after the connection has already
/// settled (busy Chrome, queued prompt), connections promoted within `recentPromotionWindow`
/// are still attributed to it.
public final class ConnectionTracker {
    public let settleInterval: TimeInterval
    /// Connections promoted to the baseline within this window are treated as requesters when
    /// a prompt appears with no fresh connections.
    public let recentPromotionWindow: TimeInterval

    private var baseline: Set<ClientConnection> = []
    private var pendingSince: [ClientConnection: Date] = [:]
    private var promotedAt: [ClientConnection: Date] = [:]
    private var initialized = false
    private var wasPromptVisible = false
    /// Connections attributed to the prompt currently on screen; promoted to the baseline when
    /// the prompt closes.
    private var promptSessionRequesters: Set<ClientConnection> = []

    public init(settleInterval: TimeInterval = 1.5, recentPromotionWindow: TimeInterval = 5.0) {
        self.settleInterval = settleInterval
        self.recentPromotionWindow = recentPromotionWindow
    }

    /// Known-good connections (existing before the current prompt).
    public var baselineConnections: Set<ClientConnection> { baseline }
    /// Connections seen but not yet promoted to the baseline.
    public var pendingConnections: Set<ClientConnection> { Set(pendingSince.keys) }
    /// Baseline connections promoted by the settle timer (not part of the initial baseline).
    public var recentlyPromotedConnections: Set<ClientConnection> { Set(promotedAt.keys) }

    /// Forgets tracking state and treats `snapshot` as the known baseline (used on start, while
    /// paused, without Accessibility permission, or while Chrome is not running).
    public func reset(to snapshot: [ClientConnection]) {
        initialized = true
        baseline = Set(snapshot)
        pendingSince = [:]
        promotedAt = [:]
        wasPromptVisible = false
        promptSessionRequesters = []
    }

    /// Marks connections as requesters of the currently visible prompt so they are promoted to
    /// the baseline when it closes. Used when a late connection is attributed while the prompt
    /// is still on screen.
    public func markPromptRequesters(_ connections: [ClientConnection]) {
        guard wasPromptVisible else { return }
        for connection in connections {
            promptSessionRequesters.insert(connection)
            promotedAt.removeValue(forKey: connection)
        }
    }

    /// Feeds one poll result. Returns the connections attributed to the visible prompt (fresh
    /// non-baseline connections, or recently promoted ones when none are fresh); empty when no
    /// prompt is visible.
    @discardableResult
    public func observe(_ snapshot: [ClientConnection], promptVisible: Bool, now: Date) -> [ClientConnection] {
        let current = Set(snapshot)
        if !initialized {
            initialized = true
            baseline = current
            pendingSince = [:]
            promotedAt = [:]
            wasPromptVisible = promptVisible
            promptSessionRequesters = []
            return []
        }
        if promptVisible {
            var fresh = snapshot.filter { !baseline.contains($0) }
            if fresh.isEmpty {
                // F5: the prompt appeared after its connection was already promoted to the
                // baseline (busy Chrome, queued prompt). Attribute recently promoted connections.
                fresh = snapshot.filter { connection in
                    guard baseline.contains(connection), let promoted = promotedAt[connection] else {
                        return false
                    }
                    return now.timeIntervalSince(promoted) <= recentPromotionWindow
                }
            }
            if !wasPromptVisible {
                promptSessionRequesters = Set(fresh)
                for connection in promptSessionRequesters {
                    promotedAt.removeValue(forKey: connection)
                }
            }
            wasPromptVisible = true
            return fresh
        }
        if wasPromptVisible {
            // Prompt just closed: promote only the connections that existed before the prompt
            // or were attributed to it. A connection that appeared only after the prompt
            // vanished stays pending so its own prompt is not missed.
            let known = baseline.union(promptSessionRequesters)
            baseline = current.intersection(known)
            wasPromptVisible = false
            promptSessionRequesters = []
        }
        baseline.formIntersection(current)
        for connection in current where !baseline.contains(connection) {
            if let since = pendingSince[connection] {
                if now.timeIntervalSince(since) >= settleInterval {
                    baseline.insert(connection)
                    pendingSince.removeValue(forKey: connection)
                    promotedAt[connection] = now
                }
            } else {
                pendingSince[connection] = now
            }
        }
        pendingSince = pendingSince.filter { current.contains($0.key) }
        promotedAt = promotedAt.filter { baseline.contains($0.key) && current.contains($0.key) }
        return []
    }
}
