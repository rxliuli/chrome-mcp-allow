import AppKit
import Darwin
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
    /// Whether the remote debugging port is currently listening, if known by the lister.
    /// Returns `nil` when the lister cannot determine listen state without extra work.
    func isDebugPortListening() -> Bool?
}

public extension ConnectionListing {
    func isDebugPortListening() -> Bool? { nil }
}

/// Native Darwin `libproc`-based client connection lister with a two-tier fast path:
/// 1. Inspects only Chrome's (or the discovered listener's) socket file descriptors to find
///    whether the debugging port is listening and which client ephemeral ports are currently
///    ESTABLISHED (~0.04 ms, zero subprocesses).
/// 2. Only when the set of established client ephemeral ports changes (or a cached client PID
///    exits) does it scan all processes via `proc_listallpids` + `proc_pidinfo` (~0.8 ms) to map
///    each ephemeral port back to its owning client PID.
public final class LibprocConnectionLister: ConnectionListing {
    public let port: Int
    private let serverPIDsProvider: () -> [pid_t]
    private let listenerProbeInterval: TimeInterval

    private let lock = NSLock()
    private var discoveredListenerPID: pid_t?
    private var lastListenerProbe: Date = .distantPast
    private var lastListeningState: Bool?
    private var cachedRemotePorts: Set<Int> = []
    private var cachedClients: [ClientConnection] = []

    public init(
        port: Int = 9222,
        listenerProbeInterval: TimeInterval = 5.0,
        serverPIDsProvider: @escaping () -> [pid_t] = {
            NSRunningApplication.runningApplications(withBundleIdentifier: ChromeAccessibilityController.chromeBundleIdentifier)
                .map(\.processIdentifier)
        }
    ) {
        self.port = port
        self.listenerProbeInterval = listenerProbeInterval
        self.serverPIDsProvider = serverPIDsProvider
    }

    public func isDebugPortListening() -> Bool? {
        lock.lock()
        defer { lock.unlock() }
        return lastListeningState
    }

    public func establishedClients() -> [ClientConnection] {
        guard port > 0, port <= Int(UInt16.max) else { return [] }
        let targetPort = UInt16(port)

        lock.lock()
        let prevListener = discoveredListenerPID
        let prevProbe = lastListenerProbe
        let prevPorts = cachedRemotePorts
        let prevClients = cachedClients
        lock.unlock()

        var serverPIDs = serverPIDsProvider()
        if let prevListener, prevListener > 0, !serverPIDs.contains(prevListener) {
            serverPIDs.append(prevListener)
        }

        // Tier 1: inspect server-side sockets only (~0.04 ms).
        var foundListen = false
        var remotePorts = Set<Int>()
        var activeListenerPID: pid_t?
        for pid in serverPIDs where pid > 0 {
            let inspection = Self.inspectServerSockets(pid: pid, port: targetPort)
            if inspection.isListening {
                foundListen = true
                activeListenerPID = pid
            }
            if !inspection.remotePorts.isEmpty {
                remotePorts.formUnion(inspection.remotePorts)
                if activeListenerPID == nil { activeListenerPID = pid }
            }
        }

        // If Chrome's main PID doesn't own the listening socket (e.g. remote debugging disabled,
        // or a future Chrome moves the listener into a helper process), occasionally probe for
        // the actual listener PID; otherwise avoid scanning all processes every tick.
        let now = Date()
        if !foundListen && remotePorts.isEmpty {
            let shouldProbe = now.timeIntervalSince(prevProbe) >= listenerProbeInterval
            if shouldProbe {
                if let helperPID = Self.findListenerPID(port: targetPort, excluding: Set(serverPIDs)) {
                    let inspection = Self.inspectServerSockets(pid: helperPID, port: targetPort)
                    foundListen = inspection.isListening
                    remotePorts = inspection.remotePorts
                    activeListenerPID = helperPID
                }
                lock.lock()
                lastListenerProbe = now
                discoveredListenerPID = activeListenerPID
                lastListeningState = foundListen || !remotePorts.isEmpty
                if !foundListen && remotePorts.isEmpty {
                    cachedRemotePorts = []
                    cachedClients = []
                    lock.unlock()
                    return []
                }
                lock.unlock()
            } else {
                lock.lock()
                discoveredListenerPID = nil
                lastListeningState = false
                cachedRemotePorts = []
                cachedClients = []
                lock.unlock()
                return []
            }
        }

        let isListening = foundListen || !remotePorts.isEmpty

        if remotePorts.isEmpty {
            lock.lock()
            discoveredListenerPID = activeListenerPID
            lastListeningState = isListening
            cachedRemotePorts = []
            cachedClients = []
            lock.unlock()
            return []
        }

        // Fast reuse when the set of established client ports hasn't changed and cached PIDs live.
        if remotePorts == prevPorts,
            !prevClients.isEmpty,
            prevClients.allSatisfy({ Self.isProcessAlive($0.pid) })
        {
            lock.lock()
            discoveredListenerPID = activeListenerPID
            lastListeningState = isListening
            lock.unlock()
            return prevClients
        }

        // Tier 2: resolve client PIDs for the established ports (~0.8 ms, zero subprocesses).
        var excludedPIDs = Set(serverPIDs)
        if let activeListenerPID { excludedPIDs.insert(activeListenerPID) }
        let clients = Self.scanClientSockets(port: targetPort, excludingPIDs: excludedPIDs)

        lock.lock()
        discoveredListenerPID = activeListenerPID
        lastListeningState = isListening
        cachedRemotePorts = remotePorts
        cachedClients = clients
        lock.unlock()
        return clients
    }

    // MARK: - libproc helpers

    private struct ServerSocketInspection {
        var isListening = false
        var remotePorts: Set<Int> = []
    }

    private static func inspectServerSockets(pid: pid_t, port: UInt16) -> ServerSocketInspection {
        var result = ServerSocketInspection()
        forEachTCPSocket(of: pid) { family, state, ini in
            let localPort = UInt16(bigEndian: UInt16(truncatingIfNeeded: ini.insi_lport))
            guard localPort == port else { return }
            if state == TSI_S_LISTEN {
                result.isListening = true
            } else if state == TSI_S_ESTABLISHED {
                if isLoopbackAddress(family: family, addr: ini.insi_faddr) {
                    let remotePort = Int(UInt16(bigEndian: UInt16(truncatingIfNeeded: ini.insi_fport)))
                    if remotePort > 0 {
                        result.remotePorts.insert(remotePort)
                    }
                }
            }
        }
        return result
    }

    private static func findListenerPID(port: UInt16, excluding: Set<pid_t>) -> pid_t? {
        for pid in allProcessIDs() where pid > 0 && !excluding.contains(pid) {
            var found = false
            forEachTCPSocket(of: pid) { _, state, ini in
                guard !found, state == TSI_S_LISTEN else { return }
                let localPort = UInt16(bigEndian: UInt16(truncatingIfNeeded: ini.insi_lport))
                if localPort == port { found = true }
            }
            if found { return pid }
        }
        return nil
    }

    static func scanClientSockets(port: UInt16, excludingPIDs: Set<pid_t> = []) -> [ClientConnection] {
        var results: [ClientConnection] = []
        var seen = Set<ClientConnection>()
        for pid in allProcessIDs() where pid > 0 && !excludingPIDs.contains(pid) {
            var localPorts: [Int] = []
            forEachTCPSocket(of: pid) { family, state, ini in
                guard state == TSI_S_ESTABLISHED else { return }
                let remotePort = UInt16(bigEndian: UInt16(truncatingIfNeeded: ini.insi_fport))
                guard remotePort == port else { return }
                guard isLoopbackAddress(family: family, addr: ini.insi_faddr) else { return }
                let localPort = Int(UInt16(bigEndian: UInt16(truncatingIfNeeded: ini.insi_lport)))
                if localPort > 0 {
                    localPorts.append(localPort)
                }
            }
            guard !localPorts.isEmpty else { continue }
            let name = processName(of: pid)
            for localPort in localPorts {
                let conn = ClientConnection(pid: pid, processName: name, localPort: localPort)
                if seen.insert(conn).inserted {
                    results.append(conn)
                }
            }
        }
        return results
    }

    private static func allProcessIDs() -> [pid_t] {
        let byteCount = proc_listallpids(nil, 0)
        guard byteCount > 0 else { return [] }
        let capacity = Int(byteCount) / MemoryLayout<pid_t>.size + 64
        var pids = [pid_t](repeating: 0, count: capacity)
        let count = proc_listallpids(&pids, Int32(capacity * MemoryLayout<pid_t>.size))
        guard count > 0 else { return [] }
        let actualCount = min(Int(count), capacity)
        if actualCount < pids.count {
            pids.removeLast(pids.count - actualCount)
        }
        return pids
    }

    private static func forEachTCPSocket(
        of pid: pid_t,
        _ body: (_ family: Int32, _ state: Int32, _ ini: in_sockinfo) -> Void
    ) {
        let bufSize = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard bufSize > 0 else { return }
        let fdStride = MemoryLayout<proc_fdinfo>.stride
        let count = Int(bufSize) / fdStride + 16
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: count)
        let got = fds.withUnsafeMutableBytes { raw in
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, raw.baseAddress, Int32(raw.count))
        }
        guard got > 0 else { return }
        let fdCount = Int(got) / fdStride
        let siStride = Int32(MemoryLayout<socket_fdinfo>.stride)
        for index in 0..<fdCount {
            guard fds[index].proc_fdtype == PROX_FDTYPE_SOCKET else { continue }
            var si = socket_fdinfo()
            let gotSI = proc_pidfdinfo(pid, fds[index].proc_fd, PROC_PIDFDSOCKETINFO, &si, siStride)
            guard gotSI == siStride else { continue }
            let family = si.psi.soi_family
            guard (family == AF_INET || family == AF_INET6), si.psi.soi_kind == SOCKINFO_TCP else {
                continue
            }
            let tcp = si.psi.soi_proto.pri_tcp
            body(family, tcp.tcpsi_state, tcp.tcpsi_ini)
        }
    }

    private static func isLoopbackAddress(family: Int32, addr: in_sockinfo.__Unnamed_union_insi_faddr) -> Bool {
        if family == AF_INET {
            let ip = UInt32(bigEndian: addr.ina_46.i46a_addr4.s_addr)
            return ip == 0x7F00_0001
        }
        if family == AF_INET6 {
            var a6 = addr.ina_6
            return withUnsafeBytes(of: &a6) { raw -> Bool in
                guard raw.count >= 16 else { return false }
                for i in 0..<15 where raw[i] != 0 { return false }
                return raw[15] == 1
            }
        }
        return false
    }

    private static func processName(of pid: pid_t) -> String {
        var buffer = [CChar](repeating: 0, count: Int(MAXCOMLEN) * 2 + 1)
        let length = proc_name(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return "" }
        return String(cString: buffer)
    }

    private static func isProcessAlive(_ pid: pid_t) -> Bool {
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }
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
