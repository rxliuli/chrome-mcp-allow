import AppKit
import Darwin
import Foundation

/// One client-side TCP connection to a Chrome remote debugging port.
///
/// Identity is `(pid, localPort, remotePort)`; `processName` and `serverPID` are informational.
/// The kernel command name reported by `lsof`/`libproc` can change between polls (truncation,
/// runtime renaming) and must not make the same socket look like a new connection.
public struct ClientConnection: Codable, Hashable, Equatable {
    public let pid: pid_t
    /// Process command reported by `lsof` / `libproc` (best effort, for logging only).
    public let processName: String
    /// Client-side ephemeral port (`127.0.0.1:<localPort>->127.0.0.1:<remotePort>`).
    public let localPort: Int
    /// Server-side Chrome debugging port (`9222`, or an ephemeral/channel port such as `60157`).
    public let remotePort: Int
    /// Owning Chrome main process PID when known (used to scope attribution across channels).
    public let serverPID: pid_t?

    public init(
        pid: pid_t,
        processName: String,
        localPort: Int,
        remotePort: Int = 9222,
        serverPID: pid_t? = nil
    ) {
        self.pid = pid
        self.processName = processName
        self.localPort = localPort
        self.remotePort = remotePort
        self.serverPID = serverPID
    }

    public func matches(serverPID targetServerPID: pid_t?) -> Bool {
        guard let targetServerPID, let ownServerPID = serverPID else { return true }
        return ownServerPID == targetServerPID
    }

    public static func == (lhs: ClientConnection, rhs: ClientConnection) -> Bool {
        lhs.pid == rhs.pid && lhs.localPort == rhs.localPort && lhs.remotePort == rhs.remotePort
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(pid)
        hasher.combine(localPort)
        hasher.combine(remotePort)
    }
}

/// Whether the Chrome server process itself reports active established debugging sockets.
public enum ServerClientPresence: Equatable {
    /// Verified directly from Chrome's socket table that zero debugging clients are connected.
    case none
    /// At least one established debugging socket exists on the Chrome server side (even if
    /// the peer client PID could not be inspected due to permissions).
    case active
    /// Server-side socket state could not be verified for this Chrome process.
    case unknown
}

public protocol ConnectionListing {
    /// Clients with an ESTABLISHED TCP connection to any active Chrome remote debugging port
    /// (the Chrome-side/server rows are excluded).
    func establishedClients() -> [ClientConnection]
    /// Whether at least one Chrome remote debugging port is currently listening, if known.
    /// Returns `nil` when the lister cannot determine listen state without extra work.
    func isDebugPortListening() -> Bool?
    /// Active Chrome remote debugging listeners observed during the last scan.
    func activeDebugTargets() -> [DebugTarget]
    /// Server-side established connection presence for the given Chrome main PID, used to
    /// confirm a prompt is truly orphaned before auto-cancelling it.
    func serverClientPresence(forChromePID chromePID: pid_t) -> ServerClientPresence
}

public extension ConnectionListing {
    func isDebugPortListening() -> Bool? { nil }
    func activeDebugTargets() -> [DebugTarget] { [] }
    func serverClientPresence(forChromePID chromePID: pid_t) -> ServerClientPresence { .unknown }
}

/// Native Darwin `libproc`-based client connection lister with a two-tier fast path:
/// 1. Inspects only Chrome's (or the discovered listeners') socket file descriptors to find
///    which debugging ports are listening (supporting both `9222` and dynamic/channel ports via
///    `DevToolsActivePort` and loopback `LISTEN` sockets) and which client ephemeral ports are
///    currently ESTABLISHED (~0.04 ms, zero subprocesses).
/// 2. Only when the set of established client ephemeral ports changes (or a cached client PID
///    exits) does it scan all processes via `proc_listallpids` + `proc_pidinfo` (~0.8 ms) to map
///    each ephemeral port back to its owning client PID and target Chrome server PID.
public final class LibprocConnectionLister: ConnectionListing {
    /// Fixed port when restricted to a single port (e.g. unit tests); `nil` enables automatic
    /// discovery across every running Chrome channel and its dynamic debugging port.
    public let fixedPort: Int?
    public var port: Int { fixedPort ?? 9222 }

    private let processesProvider: () -> [ChromeProcessInfo]
    private let activePortProvider: (ChromeChannel) -> UInt16?
    private let listenerProbeInterval: TimeInterval

    private struct EstablishedPortPair: Hashable {
        let serverPort: UInt16
        let clientPort: Int
        let serverPID: pid_t?
    }

    private let lock = NSLock()
    private var discoveredHelperListeners: [UInt16: pid_t] = [:]
    private var lastListenerProbe: Date = .distantPast
    private var lastListeningState: Bool?
    private var lastActiveTargets: [DebugTarget] = []
    private var cachedPortPairs: Set<EstablishedPortPair> = []
    private var cachedClients: [ClientConnection] = []

    public init(
        port: Int? = nil,
        listenerProbeInterval: TimeInterval = 5.0,
        processesProvider: @escaping () -> [ChromeProcessInfo] = {
            ChromeChannel.runningApplications().map(ChromeProcessInfo.init(application:))
        },
        activePortProvider: @escaping (ChromeChannel) -> UInt16? = {
            DevToolsActivePortReader.readPort(for: $0)
        }
    ) {
        self.fixedPort = port
        self.listenerProbeInterval = listenerProbeInterval
        self.processesProvider = processesProvider
        self.activePortProvider = activePortProvider
    }

    public convenience init(
        port: Int,
        listenerProbeInterval: TimeInterval = 5.0,
        serverPIDsProvider: @escaping () -> [pid_t]
    ) {
        self.init(
            port: Optional(port),
            listenerProbeInterval: listenerProbeInterval,
            processesProvider: {
                serverPIDsProvider().map { ChromeProcessInfo(pid: $0) }
            }
        )
    }

    public func isDebugPortListening() -> Bool? {
        lock.lock()
        defer { lock.unlock() }
        return lastListeningState
    }

    public func activeDebugTargets() -> [DebugTarget] {
        lock.lock()
        defer { lock.unlock() }
        return lastActiveTargets
    }

    public func serverClientPresence(forChromePID chromePID: pid_t) -> ServerClientPresence {
        lock.lock()
        defer { lock.unlock() }
        let inspectedTarget: Bool
        if lastActiveTargets.contains(where: { $0.chromePID == chromePID }) {
            inspectedTarget = true
        } else if fixedPort != nil && lastListeningState == true && lastActiveTargets.isEmpty {
            // Fixed-port listener owned by a helper process outside `processesProvider`.
            inspectedTarget = true
        } else {
            inspectedTarget = false
        }
        guard inspectedTarget else { return .unknown }
        let hasEstablished = cachedPortPairs.contains { pair in
            pair.serverPID == nil || pair.serverPID == chromePID
        }
        return hasEstablished ? .active : .none
    }

    public func establishedClients() -> [ClientConnection] {
        if let fixedPort {
            guard fixedPort > 0, fixedPort <= Int(UInt16.max) else { return [] }
            return establishedClients(fixedPort: UInt16(fixedPort))
        }
        return establishedClientsAutoDiscover()
    }

    // MARK: - Fixed-port scan

    private func establishedClients(fixedPort targetPort: UInt16) -> [ClientConnection] {
        lock.lock()
        let prevHelper = discoveredHelperListeners[targetPort]
        let prevProbe = lastListenerProbe
        let prevPairs = cachedPortPairs
        let prevClients = cachedClients
        lock.unlock()

        let processes = processesProvider()
        var excludedPIDs = Set(processes.map(\.pid).filter { $0 > 0 })

        var foundListen = false
        var activeTargets: [DebugTarget] = []
        var activePortPairs = Set<EstablishedPortPair>()
        var matchedServerPID: pid_t?
        var activeHelperPID: pid_t?

        for proc in processes where proc.pid > 0 {
            let inspection = Self.inspectServerSockets(pid: proc.pid, port: targetPort)
            if inspection.isListening || !inspection.remotePorts.isEmpty {
                foundListen = true
                matchedServerPID = proc.pid
                activeTargets.append(
                    DebugTarget(
                        chromePID: proc.pid,
                        bundleIdentifier: proc.bundleIdentifier,
                        displayName: proc.displayName,
                        port: Int(targetPort)))
                for remotePort in inspection.remotePorts {
                    activePortPairs.insert(
                        EstablishedPortPair(serverPort: targetPort, clientPort: remotePort, serverPID: proc.pid))
                }
            }
        }

        if !foundListen, let prevHelper, prevHelper > 0, !excludedPIDs.contains(prevHelper) {
            let inspection = Self.inspectServerSockets(pid: prevHelper, port: targetPort)
            if inspection.isListening || !inspection.remotePorts.isEmpty {
                foundListen = true
                activeHelperPID = prevHelper
                excludedPIDs.insert(prevHelper)
                for remotePort in inspection.remotePorts {
                    activePortPairs.insert(
                        EstablishedPortPair(serverPort: targetPort, clientPort: remotePort, serverPID: nil))
                }
            }
        }

        let now = Date()
        if !foundListen {
            let shouldProbe = now.timeIntervalSince(prevProbe) >= listenerProbeInterval
            if shouldProbe {
                if let helperPID = Self.findListenerPID(port: targetPort, excluding: excludedPIDs) {
                    let inspection = Self.inspectServerSockets(pid: helperPID, port: targetPort)
                    if inspection.isListening || !inspection.remotePorts.isEmpty {
                        foundListen = true
                        activeHelperPID = helperPID
                        excludedPIDs.insert(helperPID)
                        for remotePort in inspection.remotePorts {
                            activePortPairs.insert(
                                EstablishedPortPair(
                                    serverPort: targetPort, clientPort: remotePort, serverPID: nil))
                        }
                    }
                }
                lock.lock()
                lastListenerProbe = now
                if let activeHelperPID {
                    discoveredHelperListeners[targetPort] = activeHelperPID
                } else {
                    discoveredHelperListeners.removeValue(forKey: targetPort)
                }
                lastListeningState = foundListen
                lastActiveTargets = activeTargets
                if !foundListen {
                    cachedPortPairs = []
                    cachedClients = []
                    lock.unlock()
                    return []
                }
                lock.unlock()
            } else {
                lock.lock()
                discoveredHelperListeners.removeValue(forKey: targetPort)
                lastListeningState = false
                lastActiveTargets = []
                cachedPortPairs = []
                cachedClients = []
                lock.unlock()
                return []
            }
        }

        return resolveClients(
            activeTargets: activeTargets,
            isListening: foundListen,
            activePortPairs: activePortPairs,
            portToServerPID: [targetPort: matchedServerPID],
            excludedPIDs: excludedPIDs,
            helperUpdates: activeHelperPID.map { [targetPort: $0] } ?? [:],
            prevPairs: prevPairs,
            prevClients: prevClients)
    }

    // MARK: - Multi-channel auto-discovery scan

    private func establishedClientsAutoDiscover() -> [ClientConnection] {
        lock.lock()
        let prevHelpers = discoveredHelperListeners
        let prevProbe = lastListenerProbe
        let prevPairs = cachedPortPairs
        let prevClients = cachedClients
        lock.unlock()

        let processes = processesProvider()
        var excludedPIDs = Set(processes.map(\.pid).filter { $0 > 0 })

        var activeTargets: [DebugTarget] = []
        var activePortPairs = Set<EstablishedPortPair>()
        var portToServerPID: [UInt16: pid_t?] = [:]
        var unmatchedCandidates: [(proc: ChromeProcessInfo, port: UInt16)] = []

        // Tier 1: inspect loopback sockets directly on each running Chrome main process (~0.04 ms).
        for proc in processes where proc.pid > 0 {
            let inspection = Self.inspectAllLoopbackServerSockets(pid: proc.pid)
            let filePort = proc.channel.flatMap(activePortProvider)
            var chosenPorts = Self.selectDebugPorts(
                listeningPorts: inspection.listeningPorts,
                activePortFromFile: filePort)
            if chosenPorts.isEmpty, let filePort, inspection.establishedByLocalPort[filePort] != nil {
                chosenPorts = [filePort]
            }
            if chosenPorts.isEmpty {
                if let filePort {
                    unmatchedCandidates.append((proc: proc, port: filePort))
                }
                continue
            }
            for port in chosenPorts {
                activeTargets.append(
                    DebugTarget(
                        chromePID: proc.pid,
                        bundleIdentifier: proc.bundleIdentifier,
                        displayName: proc.displayName,
                        port: Int(port)))
                portToServerPID[port] = proc.pid
                for remotePort in inspection.establishedByLocalPort[port] ?? [] {
                    activePortPairs.insert(
                        EstablishedPortPair(serverPort: port, clientPort: remotePort, serverPID: proc.pid))
                }
            }
        }

        // Fallback for any running Chrome whose DevToolsActivePort exists on disk but is owned
        // by a helper process rather than the browser main PID.
        var helperUpdates: [UInt16: pid_t] = [:]
        var probedNow = false
        let now = Date()
        let canProbeHelpers = now.timeIntervalSince(prevProbe) >= listenerProbeInterval
        for candidate in unmatchedCandidates where portToServerPID[candidate.port] == nil {
            var helperPID: pid_t?
            if let cachedHelper = prevHelpers[candidate.port], cachedHelper > 0, !excludedPIDs.contains(cachedHelper) {
                let check = Self.inspectServerSockets(pid: cachedHelper, port: candidate.port)
                if check.isListening || !check.remotePorts.isEmpty {
                    helperPID = cachedHelper
                }
            }
            if helperPID == nil, canProbeHelpers {
                probedNow = true
                helperPID = Self.findListenerPID(port: candidate.port, excluding: excludedPIDs)
            }
            guard let resolvedHelper = helperPID else { continue }
            let inspection = Self.inspectServerSockets(pid: resolvedHelper, port: candidate.port)
            guard inspection.isListening || !inspection.remotePorts.isEmpty else { continue }
            helperUpdates[candidate.port] = resolvedHelper
            excludedPIDs.insert(resolvedHelper)
            activeTargets.append(
                DebugTarget(
                    chromePID: candidate.proc.pid,
                    bundleIdentifier: candidate.proc.bundleIdentifier,
                    displayName: candidate.proc.displayName,
                    port: Int(candidate.port)))
            portToServerPID[candidate.port] = candidate.proc.pid
            for remotePort in inspection.remotePorts {
                activePortPairs.insert(
                    EstablishedPortPair(
                        serverPort: candidate.port, clientPort: remotePort, serverPID: candidate.proc.pid))
            }
        }

        if probedNow {
            lock.lock()
            lastListenerProbe = now
            lock.unlock()
        }

        return resolveClients(
            activeTargets: activeTargets,
            isListening: !activeTargets.isEmpty,
            activePortPairs: activePortPairs,
            portToServerPID: portToServerPID,
            excludedPIDs: excludedPIDs,
            helperUpdates: helperUpdates,
            prevPairs: prevPairs,
            prevClients: prevClients)
    }

    private func resolveClients(
        activeTargets: [DebugTarget],
        isListening: Bool,
        activePortPairs: Set<EstablishedPortPair>,
        portToServerPID: [UInt16: pid_t?],
        excludedPIDs: Set<pid_t>,
        helperUpdates: [UInt16: pid_t],
        prevPairs: Set<EstablishedPortPair>,
        prevClients: [ClientConnection]
    ) -> [ClientConnection] {
        if activePortPairs.isEmpty {
            lock.lock()
            discoveredHelperListeners = helperUpdates
            lastListeningState = isListening
            lastActiveTargets = activeTargets
            cachedPortPairs = []
            cachedClients = []
            lock.unlock()
            return []
        }

        // Fast reuse when the set of established client ports hasn't changed and cached PIDs live.
        if activePortPairs == prevPairs,
            !prevClients.isEmpty,
            prevClients.allSatisfy({ Self.isProcessAlive($0.pid) })
        {
            lock.lock()
            discoveredHelperListeners = helperUpdates
            lastListeningState = isListening
            lastActiveTargets = activeTargets
            lock.unlock()
            return prevClients
        }

        // Tier 2: resolve client PIDs for all active debugging ports in a single process scan.
        let clients = Self.scanClientSockets(serverPorts: portToServerPID, excludingPIDs: excludedPIDs)

        lock.lock()
        discoveredHelperListeners = helperUpdates
        lastListeningState = isListening
        lastActiveTargets = activeTargets
        cachedPortPairs = activePortPairs
        cachedClients = clients
        lock.unlock()
        return clients
    }

    /// Selects which loopback `LISTEN` port(s) on a Chrome process represent its remote debugging
    /// listener, preferring `DevToolsActivePort` when it matches a live listening socket.
    static func selectDebugPorts(listeningPorts: Set<UInt16>, activePortFromFile: UInt16?) -> [UInt16] {
        guard !listeningPorts.isEmpty else { return [] }
        if let activePortFromFile, listeningPorts.contains(activePortFromFile) {
            return [activePortFromFile]
        }
        if listeningPorts.count == 1, let single = listeningPorts.first {
            return [single]
        }
        if listeningPorts.contains(9222) {
            return [9222]
        }
        return listeningPorts.sorted()
    }

    // MARK: - libproc helpers

    private struct ServerSocketInspection {
        var isListening = false
        var remotePorts: Set<Int> = []
    }

    private struct MultiPortServerInspection {
        var listeningPorts: Set<UInt16> = []
        var establishedByLocalPort: [UInt16: Set<Int>] = [:]
    }

    private static func inspectServerSockets(pid: pid_t, port: UInt16) -> ServerSocketInspection {
        var result = ServerSocketInspection()
        forEachTCPSocket(of: pid) { family, state, ini in
            let localPort = UInt16(bigEndian: UInt16(truncatingIfNeeded: ini.insi_lport))
            guard localPort == port else { return }
            if state == TSI_S_LISTEN {
                if isLocalLoopbackAddress(family: family, addr: ini.insi_laddr) {
                    result.isListening = true
                }
            } else if state == TSI_S_ESTABLISHED {
                if isRemoteLoopbackAddress(family: family, addr: ini.insi_faddr) {
                    let remotePort = Int(UInt16(bigEndian: UInt16(truncatingIfNeeded: ini.insi_fport)))
                    if remotePort > 0 {
                        result.remotePorts.insert(remotePort)
                    }
                }
            }
        }
        return result
    }

    private static func inspectAllLoopbackServerSockets(pid: pid_t) -> MultiPortServerInspection {
        var result = MultiPortServerInspection()
        forEachTCPSocket(of: pid) { family, state, ini in
            let localPort = UInt16(bigEndian: UInt16(truncatingIfNeeded: ini.insi_lport))
            guard localPort > 0 else { return }
            guard isLocalLoopbackAddress(family: family, addr: ini.insi_laddr) else { return }
            if state == TSI_S_LISTEN {
                result.listeningPorts.insert(localPort)
            } else if state == TSI_S_ESTABLISHED {
                guard isRemoteLoopbackAddress(family: family, addr: ini.insi_faddr) else { return }
                let remotePort = Int(UInt16(bigEndian: UInt16(truncatingIfNeeded: ini.insi_fport)))
                if remotePort > 0 {
                    result.establishedByLocalPort[localPort, default: []].insert(remotePort)
                }
            }
        }
        return result
    }

    private static func findListenerPID(port: UInt16, excluding: Set<pid_t>) -> pid_t? {
        for pid in allProcessIDs() where pid > 0 && !excluding.contains(pid) {
            var found = false
            forEachTCPSocket(of: pid) { family, state, ini in
                guard !found, state == TSI_S_LISTEN else { return }
                let localPort = UInt16(bigEndian: UInt16(truncatingIfNeeded: ini.insi_lport))
                if localPort == port, isLocalLoopbackAddress(family: family, addr: ini.insi_laddr) {
                    found = true
                }
            }
            if found { return pid }
        }
        return nil
    }

    static func scanClientSockets(port: UInt16, excludingPIDs: Set<pid_t> = []) -> [ClientConnection] {
        scanClientSockets(serverPorts: [port: nil], excludingPIDs: excludingPIDs)
    }

    static func scanClientSockets(
        serverPorts: [UInt16: pid_t?],
        excludingPIDs: Set<pid_t> = []
    ) -> [ClientConnection] {
        guard !serverPorts.isEmpty else { return [] }
        var results: [ClientConnection] = []
        var seen = Set<ClientConnection>()
        for pid in allProcessIDs() where pid > 0 && !excludingPIDs.contains(pid) {
            var matches: [(localPort: Int, remotePort: UInt16, serverPID: pid_t?)] = []
            forEachTCPSocket(of: pid) { family, state, ini in
                guard state == TSI_S_ESTABLISHED else { return }
                let remotePort = UInt16(bigEndian: UInt16(truncatingIfNeeded: ini.insi_fport))
                guard let serverPIDEntry = serverPorts[remotePort] else { return }
                guard isRemoteLoopbackAddress(family: family, addr: ini.insi_faddr) else { return }
                let localPort = Int(UInt16(bigEndian: UInt16(truncatingIfNeeded: ini.insi_lport)))
                if localPort > 0 {
                    matches.append((localPort: localPort, remotePort: remotePort, serverPID: serverPIDEntry))
                }
            }
            guard !matches.isEmpty else { continue }
            let name = processName(of: pid)
            for match in matches {
                let conn = ClientConnection(
                    pid: pid,
                    processName: name,
                    localPort: match.localPort,
                    remotePort: Int(match.remotePort),
                    serverPID: match.serverPID)
                if seen.insert(conn).inserted {
                    results.append(conn)
                }
            }
        }
        return results
    }

    static func allProcessIDs() -> [pid_t] {
        // `proc_listallpids(nil, 0)` returns the estimated number of PIDs (not bytes), whereas
        // the `buffersize` parameter expects bytes (`capacity * sizeof(pid_t)`). Retry with a
        // larger buffer if the process count grows between the size probe and the read.
        let estimatedCount = proc_listallpids(nil, 0)
        guard estimatedCount > 0 else { return [] }
        var capacity = Int(estimatedCount) + 128
        for attempt in 0..<4 {
            var pids = [pid_t](repeating: 0, count: capacity)
            let bufferBytes = Int32(clamping: capacity * MemoryLayout<pid_t>.size)
            let count = proc_listallpids(&pids, bufferBytes)
            guard count > 0 else { return [] }
            let actualCount = min(Int(count), capacity)
            if actualCount < capacity || attempt == 3 {
                if actualCount < pids.count {
                    pids.removeLast(pids.count - actualCount)
                }
                return pids
            }
            capacity = max(capacity * 2, actualCount + 256)
        }
        return []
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

    private static func isRemoteLoopbackAddress(family: Int32, addr: in_sockinfo.__Unnamed_union_insi_faddr) -> Bool {
        if family == AF_INET {
            return isLoopbackIPv4(addr.ina_46.i46a_addr4.s_addr)
        }
        if family == AF_INET6 {
            return isLoopbackIPv6(addr.ina_6)
        }
        return false
    }

    private static func isLocalLoopbackAddress(family: Int32, addr: in_sockinfo.__Unnamed_union_insi_laddr) -> Bool {
        if family == AF_INET {
            return isLoopbackIPv4(addr.ina_46.i46a_addr4.s_addr)
        }
        if family == AF_INET6 {
            return isLoopbackIPv6(addr.ina_6)
        }
        return false
    }

    private static func isLoopbackIPv4(_ sAddr: UInt32) -> Bool {
        UInt32(bigEndian: sAddr) == 0x7F00_0001
    }

    private static func isLoopbackIPv6(_ addr: in6_addr) -> Bool {
        var a6 = addr
        return withUnsafeBytes(of: &a6) { raw -> Bool in
            guard raw.count >= 16 else { return false }
            // ::1
            var isV6Loopback = true
            for i in 0..<15 where raw[i] != 0 {
                isV6Loopback = false
                break
            }
            if isV6Loopback && raw[15] == 1 { return true }
            // ::ffff:127.0.0.1 (IPv4-mapped loopback on dual-stack sockets)
            for i in 0..<10 where raw[i] != 0 { return false }
            return raw[10] == 0xFF && raw[11] == 0xFF
                && raw[12] == 127 && raw[13] == 0 && raw[14] == 0 && raw[15] == 1
        }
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
                let connection = ClientConnection(
                    pid: pid, processName: currentName, localPort: localPort, remotePort: port)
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
    private var pendingSince: [ClientConnection: TimeInterval] = [:]
    private var promotedAt: [ClientConnection: TimeInterval] = [:]
    private var initialized = false
    private var wasPromptVisible = false
    private var activePromptServerPID: pid_t?
    /// Connections attributed to the prompt currently on screen; promoted to the baseline when
    /// the prompt closes.
    private var promptSessionRequesters: Set<ClientConnection> = []
    /// Cumulative active observation time (seconds). Pauses during system sleep, display sleep,
    /// screen lock, and unreliable AX scans so non-observable wall time never expires
    /// `settleInterval` or `recentPromotionWindow`.
    private var activeClock: TimeInterval = 0
    private var lastActiveSample: Date?
    private var suspended = false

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
    /// True while active observation time is frozen (display sleep, system sleep, or screen lock).
    public var isTimeSuspended: Bool { suspended }
    /// Cumulative awake/unlocked/AX-reliable observation time in seconds.
    public var activeObservationTime: TimeInterval { activeClock }

    /// Suspends or resumes the active-time clock used for `settleInterval` and
    /// `recentPromotionWindow` without modifying `baseline` or pending connections.
    public func setSuspended(_ isSuspended: Bool, now: Date) {
        guard suspended != isSuspended else { return }
        if isSuspended {
            advanceActiveClock(to: now)
            suspended = true
            lastActiveSample = nil
        } else {
            suspended = false
            lastActiveSample = now
        }
    }

    /// Forgets tracking state and treats `snapshot` as the known baseline (used on start, while
    /// paused, without Accessibility permission, or while Chrome is not running).
    public func reset(to snapshot: [ClientConnection]) {
        initialized = true
        baseline = Set(snapshot)
        pendingSince = [:]
        promotedAt = [:]
        wasPromptVisible = false
        activePromptServerPID = nil
        promptSessionRequesters = []
        activeClock = 0
        lastActiveSample = nil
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
    /// prompt is visible. When `promptServerPID` is provided, only connections matching that
    /// Chrome process (or connections with an unspecified `serverPID`) are attributed.
    ///
    /// Pass `canObservePrompts: false` when Accessibility cannot reliably inspect Chrome windows:
    /// new connections are kept pending without advancing `settleInterval` or promoting them into
    /// `baseline`, and `recentPromotionWindow` does not expire while observation is unreliable.
    @discardableResult
    public func observe(
        _ snapshot: [ClientConnection],
        promptVisible: Bool,
        promptServerPID: pid_t? = nil,
        canObservePrompts: Bool = true,
        now: Date
    ) -> [ClientConnection] {
        let current = Set(snapshot)
        if !initialized {
            initialized = true
            baseline = current
            pendingSince = [:]
            promotedAt = [:]
            wasPromptVisible = promptVisible
            activePromptServerPID = promptVisible ? promptServerPID : nil
            promptSessionRequesters = []
            activeClock = 0
            lastActiveSample = (!suspended && canObservePrompts) ? now : nil
            return []
        }
        if promptVisible {
            if !suspended && canObservePrompts {
                advanceActiveClock(to: now)
            } else {
                lastActiveSample = nil
            }
            if wasPromptVisible,
                let previousPID = activePromptServerPID,
                let currentPID = promptServerPID,
                previousPID != currentPID
            {
                // Switched directly from one Chrome channel's prompt to another's: promote the
                // previous channel's attributed requesters before evaluating the new channel.
                let promoted = promptSessionRequesters.filter { $0.serverPID == previousPID }
                baseline.formUnion(current.intersection(promoted))
                promptSessionRequesters.subtract(promoted)
                wasPromptVisible = false
            }

            let relevant = snapshot.filter { $0.matches(serverPID: promptServerPID) }
            var fresh = relevant.filter { !baseline.contains($0) }
            if fresh.isEmpty {
                // F5: the prompt appeared after its connection was already promoted to the
                // baseline (busy Chrome, queued prompt). Attribute recently promoted connections.
                fresh = relevant.filter { connection in
                    guard baseline.contains(connection), let promoted = promotedAt[connection] else {
                        return false
                    }
                    return (activeClock - promoted) <= recentPromotionWindow
                }
            }
            if !wasPromptVisible {
                promptSessionRequesters = Set(fresh)
                for connection in promptSessionRequesters {
                    promotedAt.removeValue(forKey: connection)
                }
            }
            wasPromptVisible = true
            activePromptServerPID = promptServerPID
            return fresh
        }

        if suspended || !canObservePrompts {
            // While display/system sleep, screen lock, or an AX IPC error prevents reliably
            // seeing prompts, freeze active time and keep new connections pending instead of
            // promoting them into baseline or closing an active prompt session.
            lastActiveSample = nil
            baseline.formIntersection(current)
            for connection in current where !baseline.contains(connection) {
                if pendingSince[connection] == nil {
                    pendingSince[connection] = activeClock
                }
            }
            pendingSince = pendingSince.filter { current.contains($0.key) }
            promotedAt = promotedAt.filter { baseline.contains($0.key) && current.contains($0.key) }
            return []
        }

        advanceActiveClock(to: now)
        if wasPromptVisible {
            // Prompt just closed: promote only the connections that existed before the prompt
            // or were attributed to it. A connection that appeared only after the prompt
            // vanished stays pending so its own prompt is not missed.
            let known = baseline.union(promptSessionRequesters)
            baseline = current.intersection(known)
            wasPromptVisible = false
            activePromptServerPID = nil
            promptSessionRequesters = []
        }
        baseline.formIntersection(current)
        for connection in current where !baseline.contains(connection) {
            if let since = pendingSince[connection] {
                if (activeClock - since) >= settleInterval {
                    baseline.insert(connection)
                    pendingSince.removeValue(forKey: connection)
                    promotedAt[connection] = activeClock
                }
            } else {
                pendingSince[connection] = activeClock
            }
        }
        pendingSince = pendingSince.filter { current.contains($0.key) }
        promotedAt = promotedAt.filter { baseline.contains($0.key) && current.contains($0.key) }
        return []
    }

    private func advanceActiveClock(to now: Date) {
        guard !suspended else { return }
        if let last = lastActiveSample {
            let delta = now.timeIntervalSince(last)
            if delta > 0 {
                activeClock += delta
            }
        }
        lastActiveSample = now
    }
}
