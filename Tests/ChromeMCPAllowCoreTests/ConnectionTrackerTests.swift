import Darwin
import XCTest
@testable import ChromeMCPAllowCore

final class ConnectionTrackerTests: XCTestCase {
    private let lsofSample = """
        p41572
        cnode
        f18
        n127.0.0.1:58959->127.0.0.1:9222
        p43010
        cGoogle Chrome
        f265
        n127.0.0.1:9222->127.0.0.1:58959
        f286
        n127.0.0.1:9222->127.0.0.1:58986
        p43489
        cnode
        f18
        n127.0.0.1:58986->127.0.0.1:9222
        p43010
        cGoogle Chrome
        f10
        n127.0.0.1:9222
        p999
        cOther
        f3
        n127.0.0.1:58990->127.0.0.1:9333
        p1000
        cOther
        f4
        n127.0.0.1:58991->127.0.0.1:9222
        """

    func testParseLsofOutputExtractsOnlyClientConnections() {
        let connections = LsofConnectionLister.parse(output: lsofSample, port: 9222)
        XCTAssertEqual(
            connections,
            [
                ClientConnection(pid: 41572, processName: "node", localPort: 58959),
                ClientConnection(pid: 43489, processName: "node", localPort: 58986),
                ClientConnection(pid: 1000, processName: "Other", localPort: 58991),
            ])
        XCTAssertEqual(connections.map(\.processName), ["node", "node", "Other"])
        XCTAssertEqual(connections.map(\.localPort), [58959, 58986, 58991])
    }

    func testConnectionIdentityIgnoresProcessName() {
        let first = ClientConnection(pid: 43489, processName: "node", localPort: 58986)
        let renamed = ClientConnection(pid: 43489, processName: "chrome-devtools-mcp", localPort: 58986)
        let otherPort = ClientConnection(pid: 43489, processName: "node", localPort: 59000)
        XCTAssertEqual(first, renamed)
        XCTAssertEqual(first.hashValue, renamed.hashValue)
        XCTAssertNotEqual(first, otherPort)
    }

    func testRenamedProcessNameDoesNotMakeSameSocketLookNew() {
        let tracker = ConnectionTracker(settleInterval: 1.5)
        let t0 = Date(timeIntervalSince1970: 1000)
        _ = tracker.observe([existing, newConn], promptVisible: false, now: t0)
        // Same socket (pid + localPort) now reports a different command name.
        let renamed = ClientConnection(pid: newConn.pid, processName: "renamed", localPort: newConn.localPort)
        let reported = tracker.observe(
            [existing, renamed, anotherConn], promptVisible: true, now: t0.addingTimeInterval(0.3))
        XCTAssertEqual(reported, [anotherConn])
    }

    func testParseLsofOutputEmptyOrMalformed() {
        XCTAssertTrue(LsofConnectionLister.parse(output: "", port: 9222).isEmpty)
        XCTAssertTrue(LsofConnectionLister.parse(output: "garbage\nn-no-pid", port: 9222).isEmpty)
        // Server-side row only.
        let serverOnly = "p43010\ncGoogle Chrome\nf265\nn127.0.0.1:9222->127.0.0.1:58959\n"
        XCTAssertTrue(LsofConnectionLister.parse(output: serverOnly, port: 9222).isEmpty)
    }

    private let existing = ClientConnection(pid: 41572, processName: "node", localPort: 58959)
    private let newConn = ClientConnection(pid: 43489, processName: "node", localPort: 58986)
    private let anotherConn = ClientConnection(pid: 43490, processName: "node", localPort: 59001)

    func testInitialSnapshotBecomesBaselineEvenWhenPromptVisible() {
        let tracker = ConnectionTracker(settleInterval: 1.5)
        let t0 = Date(timeIntervalSince1970: 1000)
        let result = tracker.observe([existing, newConn], promptVisible: true, now: t0)
        XCTAssertTrue(result.isEmpty)
        XCTAssertEqual(tracker.baselineConnections, [existing, newConn])
    }

    func testNewConnectionReportedWhenPromptVisible() {
        let tracker = ConnectionTracker(settleInterval: 1.5)
        let t0 = Date(timeIntervalSince1970: 1000)
        XCTAssertTrue(tracker.observe([existing], promptVisible: false, now: t0).isEmpty)

        let t1 = t0.addingTimeInterval(0.3)
        let reported = tracker.observe([existing, newConn], promptVisible: true, now: t1)
        XCTAssertEqual(reported, [newConn])
        // Baseline is not mutated while the prompt is visible.
        XCTAssertEqual(tracker.baselineConnections, [existing])
    }

    /// Regression test for the race: the connection is first seen one tick before Chrome's
    /// prompt becomes visible. It must still be reported as the requester.
    func testConnectionObservedBeforePromptIsStillReported() {
        let tracker = ConnectionTracker(settleInterval: 1.5)
        let t0 = Date(timeIntervalSince1970: 1000)
        XCTAssertTrue(tracker.observe([existing], promptVisible: false, now: t0).isEmpty)

        // Tick 1: connection exists, prompt not visible yet.
        let t1 = t0.addingTimeInterval(0.3)
        XCTAssertTrue(tracker.observe([existing, newConn], promptVisible: false, now: t1).isEmpty)
        XCTAssertEqual(tracker.pendingConnections, [newConn])
        XCTAssertFalse(tracker.baselineConnections.contains(newConn))

        // Tick 2: prompt now visible; newConn must be reported.
        let t2 = t1.addingTimeInterval(0.3)
        let reported = tracker.observe([existing, newConn], promptVisible: true, now: t2)
        XCTAssertEqual(reported, [newConn])
    }

    func testPromptDismissalPromotesCurrentConnectionsToBaseline() {
        let tracker = ConnectionTracker(settleInterval: 1.5)
        let t0 = Date(timeIntervalSince1970: 1000)
        _ = tracker.observe([existing], promptVisible: false, now: t0)
        let t1 = t0.addingTimeInterval(0.3)
        XCTAssertEqual(tracker.observe([existing, newConn], promptVisible: true, now: t1), [newConn])

        let t2 = t1.addingTimeInterval(0.3)
        XCTAssertTrue(tracker.observe([existing, newConn], promptVisible: false, now: t2).isEmpty)
        XCTAssertEqual(tracker.baselineConnections, [existing, newConn])

        // No prompt afterwards: the connection promoted at dismissal is not reported.
        let t3 = t2.addingTimeInterval(0.3)
        XCTAssertTrue(tracker.observe([existing, newConn], promptVisible: false, now: t3).isEmpty)
        XCTAssertFalse(tracker.observe([existing, newConn], promptVisible: true, now: t3).contains(newConn))
    }

    func testSettledConnectionPromotedWithoutPromptAfterInterval() {
        let tracker = ConnectionTracker(settleInterval: 1.5)
        let t0 = Date(timeIntervalSince1970: 1000)
        _ = tracker.observe([existing], promptVisible: false, now: t0)

        let t1 = t0.addingTimeInterval(0.3)
        _ = tracker.observe([existing, newConn], promptVisible: false, now: t1)
        let t2 = t1.addingTimeInterval(0.5)
        _ = tracker.observe([existing, newConn], promptVisible: false, now: t2)
        XCTAssertFalse(tracker.baselineConnections.contains(newConn))
        XCTAssertTrue(tracker.pendingConnections.contains(newConn))

        let t3 = t1.addingTimeInterval(1.6)
        _ = tracker.observe([existing, newConn], promptVisible: false, now: t3)
        XCTAssertTrue(tracker.baselineConnections.contains(newConn))
        XCTAssertTrue(tracker.pendingConnections.isEmpty)
    }

    func testClosedConnectionsRemovedFromBaseline() {
        let tracker = ConnectionTracker(settleInterval: 1.5)
        let t0 = Date(timeIntervalSince1970: 1000)
        _ = tracker.observe([existing, newConn], promptVisible: false, now: t0)
        let t1 = t0.addingTimeInterval(0.3)
        _ = tracker.observe([existing], promptVisible: false, now: t1)
        XCTAssertEqual(tracker.baselineConnections, [existing])
    }

    func testSamePIDNewPortIsReportedAsNewConnection() {
        let tracker = ConnectionTracker(settleInterval: 1.5)
        let t0 = Date(timeIntervalSince1970: 1000)
        _ = tracker.observe([newConn], promptVisible: false, now: t0)
        let t1 = t0.addingTimeInterval(0.3)
        let reconnected = ClientConnection(pid: 43489, processName: "node", localPort: 59005)
        let reported = tracker.observe([newConn, reconnected], promptVisible: true, now: t1)
        XCTAssertEqual(reported, [reconnected])
    }

    func testConnectionArrivingAfterPromptDismissalIsNotAbsorbedIntoBaseline() {
        let tracker = ConnectionTracker(settleInterval: 1.5)
        let t0 = Date(timeIntervalSince1970: 1000)
        _ = tracker.observe([existing], promptVisible: false, now: t0)
        let t1 = t0.addingTimeInterval(0.3)
        XCTAssertEqual(tracker.observe([existing, newConn], promptVisible: true, now: t1), [newConn])

        // Prompt dismissed; the approved requester is gone, and a brand-new connection
        // (anotherConn) shows up in the very tick where the prompt is seen as gone.
        let t2 = t1.addingTimeInterval(0.3)
        XCTAssertTrue(tracker.observe([existing, anotherConn], promptVisible: false, now: t2).isEmpty)
        XCTAssertEqual(tracker.baselineConnections, [existing])
        XCTAssertTrue(tracker.pendingConnections.contains(anotherConn))

        // Its own prompt appears: it must be reported, not swallowed by the baseline.
        let t3 = t2.addingTimeInterval(0.3)
        XCTAssertEqual(tracker.observe([existing, anotherConn], promptVisible: true, now: t3), [anotherConn])
    }

    func testConnectionArrivingWhilePromptIsAlreadyVisibleGetsReportedOnNextPrompt() {
        let tracker = ConnectionTracker(settleInterval: 1.5)
        let t0 = Date(timeIntervalSince1970: 1000)
        _ = tracker.observe([existing], promptVisible: false, now: t0)
        let t1 = t0.addingTimeInterval(0.3)
        XCTAssertEqual(tracker.observe([existing, newConn], promptVisible: true, now: t1), [newConn])

        // A second client connects while the first prompt is still on screen. It is not part
        // of the decision made for that prompt.
        let t2 = t1.addingTimeInterval(0.3)
        XCTAssertEqual(
            tracker.observe([existing, newConn, anotherConn], promptVisible: true, now: t2),
            [newConn, anotherConn])

        // Prompt dismissed; the first requester closed, the late connection is still open.
        let t3 = t2.addingTimeInterval(0.3)
        XCTAssertTrue(tracker.observe([existing, anotherConn], promptVisible: false, now: t3).isEmpty)
        XCTAssertEqual(tracker.baselineConnections, [existing])
        XCTAssertTrue(tracker.pendingConnections.contains(anotherConn))

        // The late connection's own prompt must report it as a requester.
        let t4 = t3.addingTimeInterval(0.3)
        XCTAssertEqual(tracker.observe([existing, anotherConn], promptVisible: true, now: t4), [anotherConn])
    }

    func testResetForgetsPendingConnections() {
        let tracker = ConnectionTracker(settleInterval: 1.5)
        let t0 = Date(timeIntervalSince1970: 1000)
        _ = tracker.observe([existing], promptVisible: false, now: t0)
        _ = tracker.observe([existing, newConn], promptVisible: false, now: t0)
        XCTAssertEqual(tracker.pendingConnections, [newConn])

        tracker.reset(to: [existing, newConn])
        XCTAssertEqual(tracker.baselineConnections, [existing, newConn])
        XCTAssertTrue(tracker.pendingConnections.isEmpty)
        XCTAssertTrue(tracker.recentlyPromotedConnections.isEmpty)
        // The reset connection is now treated as known.
        let t1 = t0.addingTimeInterval(0.3)
        XCTAssertTrue(tracker.observe([existing, newConn], promptVisible: true, now: t1).isEmpty)
    }

    // MARK: - F5/F6 late prompts and promotions

    func testPromptAppearingAfterSettleIntervalAttributesRecentlyPromotedConnection() {
        let tracker = ConnectionTracker(settleInterval: 1.5, recentPromotionWindow: 5.0)
        let t0 = Date(timeIntervalSince1970: 1000)
        _ = tracker.observe([existing], promptVisible: false, now: t0)
        let t1 = t0.addingTimeInterval(0.3)
        _ = tracker.observe([existing, newConn], promptVisible: false, now: t1)
        // Settles and is promoted to the baseline at t1 + 1.6s, still with no prompt visible.
        let t2 = t1.addingTimeInterval(1.6)
        XCTAssertTrue(tracker.observe([existing, newConn], promptVisible: false, now: t2).isEmpty)
        XCTAssertTrue(tracker.baselineConnections.contains(newConn))
        XCTAssertEqual(tracker.recentlyPromotedConnections, [newConn])

        // Prompt only becomes visible 0.4s later → the recently promoted connection is attributed.
        let t3 = t2.addingTimeInterval(0.4)
        XCTAssertEqual(tracker.observe([existing, newConn], promptVisible: true, now: t3), [newConn])
        // Attribution consumes the promotion so the same connection is not attributed twice.
        let t4 = t3.addingTimeInterval(0.3)
        XCTAssertTrue(tracker.observe([existing, newConn], promptVisible: true, now: t4).isEmpty)
        XCTAssertTrue(tracker.recentlyPromotedConnections.isEmpty)
        // Dismissal promotes it (it was the attributed requester) and clears the session.
        XCTAssertTrue(tracker.observe([existing, newConn], promptVisible: false, now: t4.addingTimeInterval(0.3)).isEmpty)
        XCTAssertTrue(tracker.baselineConnections.contains(newConn))
    }

    func testRecentPromotionFallbackExpiresAfterWindow() {
        let tracker = ConnectionTracker(settleInterval: 1.5, recentPromotionWindow: 5.0)
        let t0 = Date(timeIntervalSince1970: 1000)
        _ = tracker.observe([existing], promptVisible: false, now: t0)
        let t1 = t0.addingTimeInterval(0.3)
        _ = tracker.observe([existing, newConn], promptVisible: false, now: t1)
        let t2 = t1.addingTimeInterval(1.6)
        _ = tracker.observe([existing, newConn], promptVisible: false, now: t2)
        XCTAssertTrue(tracker.baselineConnections.contains(newConn))

        // Prompt appears 5.5s after promotion → too late to be attributed to it.
        let late = t2.addingTimeInterval(5.5)
        XCTAssertTrue(tracker.observe([existing, newConn], promptVisible: true, now: late).isEmpty)
    }

    func testMarkPromptRequestersPromotesLateConnectionOnDismissal() {
        let tracker = ConnectionTracker(settleInterval: 1.5)
        let t0 = Date(timeIntervalSince1970: 1000)
        _ = tracker.observe([existing], promptVisible: false, now: t0)
        let t1 = t0.addingTimeInterval(0.3)
        // Prompt visible with no new connection.
        XCTAssertTrue(tracker.observe([existing], promptVisible: true, now: t1).isEmpty)
        // A late connection arrives while the prompt is still visible.
        let t2 = t1.addingTimeInterval(0.3)
        XCTAssertEqual(tracker.observe([existing, anotherConn], promptVisible: true, now: t2), [anotherConn])
        // Watcher attributes it to the visible prompt.
        tracker.markPromptRequesters([anotherConn])
        // Dismissal promotes it because it was an attributed requester.
        let t3 = t2.addingTimeInterval(0.3)
        XCTAssertTrue(tracker.observe([existing, anotherConn], promptVisible: false, now: t3).isEmpty)
        XCTAssertEqual(tracker.baselineConnections, [existing, anotherConn])
        // A later prompt for the same connection is no longer attributed as fresh.
        let t4 = t3.addingTimeInterval(0.3)
        XCTAssertTrue(tracker.observe([existing, anotherConn], promptVisible: true, now: t4).isEmpty)
    }

    func testAllProcessIDsIncludesOldestAndNewestProcessesWithoutTruncation() {
        let pids = LibprocConnectionLister.allProcessIDs()
        XCTAssertFalse(pids.isEmpty)
        // macOS `proc_listallpids` returns newest processes first and oldest (`launchd`, PID 1)
        // at the tail; verifying both catches buffer-size truncation (e.g. dividing the PID count
        // by `sizeof(pid_t)`).
        XCTAssertTrue(
            pids.contains(getpid()),
            "Expected current test process PID \(getpid()) in allProcessIDs()")
        XCTAssertTrue(
            pids.contains(1),
            "Expected launchd (PID 1) at the tail of allProcessIDs(); got \(pids.count) PIDs")
    }

    func testLibprocConnectionListerDetectsLiveLoopbackConnectionAndListenState() throws {
        // Bind an ephemeral loopback listening socket inside this test process.
        let serverFD = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(serverFD, 0)
        defer { Darwin.close(serverFD) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0

        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(serverFD, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(bindRes, 0)
        XCTAssertEqual(Darwin.listen(serverFD, 4), 0)

        var boundAddr = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRes = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.getsockname(serverFD, sa, &boundLen)
            }
        }
        XCTAssertEqual(nameRes, 0)
        let port = Int(UInt16(bigEndian: boundAddr.sin_port))
        XCTAssertGreaterThan(port, 0)

        // Check listening state with zero clients via Tier-1 fast path.
        let lister = LibprocConnectionLister(
            port: port,
            serverPIDsProvider: { [getpid()] }
        )
        XCTAssertTrue(lister.establishedClients().isEmpty)
        XCTAssertEqual(lister.isDebugPortListening(), true)
        XCTAssertEqual(lister.serverClientPresence(forChromePID: getpid()), .none)
        XCTAssertEqual(lister.serverClientPresence(forChromePID: getpid() + 99999), .unknown)

        // Connect a loopback client socket from this process and accept it.
        let clientFD = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(clientFD, 0)
        var clientClosed = false
        defer { if !clientClosed { Darwin.close(clientFD) } }
        let connRes = withUnsafePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(clientFD, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(connRes, 0)
        let acceptedFD = Darwin.accept(serverFD, nil, nil)
        XCTAssertGreaterThanOrEqual(acceptedFD, 0)
        var acceptedClosed = false
        defer { if !acceptedClosed { Darwin.close(acceptedFD) } }

        // Even though `lister` excludes `getpid()` from client PID resolution (so establishedClients
        // is empty), Chrome's own server socket table still reports `.active`!
        XCTAssertTrue(lister.establishedClients().isEmpty)
        XCTAssertEqual(lister.serverClientPresence(forChromePID: getpid()), .active)

        var clientAddr = sockaddr_in()
        var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &clientAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.getsockname(clientFD, sa, &clientLen)
            }
        }
        let clientPort = Int(UInt16(bigEndian: clientAddr.sin_port))

        // Direct client scan (without excluding our own PID since both ends live in the test process).
        let scanned = LibprocConnectionLister.scanClientSockets(port: UInt16(port))
        XCTAssertTrue(scanned.contains(where: { $0.pid == getpid() && $0.localPort == clientPort }))

        // Auto-discovery mode (port == nil) discovers the dynamic listening port and Chrome Dev target.
        let devProcess = ChromeProcessInfo(
            pid: getpid(),
            bundleIdentifier: ChromeChannel.dev.bundleIdentifier)
        let autoLister = LibprocConnectionLister(
            processesProvider: { [devProcess] },
            activePortProvider: { channel in channel == .dev ? UInt16(port) : nil }
        )
        _ = autoLister.establishedClients()
        XCTAssertEqual(autoLister.isDebugPortListening(), true)
        XCTAssertEqual(autoLister.serverClientPresence(forChromePID: getpid()), .active)
        XCTAssertEqual(
            autoLister.activeDebugTargets(),
            [
                DebugTarget(
                    chromePID: getpid(),
                    bundleIdentifier: ChromeChannel.dev.bundleIdentifier,
                    displayName: "Google Chrome Dev",
                    port: port)
            ])

        let tagged = LibprocConnectionLister.scanClientSockets(serverPorts: [UInt16(port): getpid()])
        XCTAssertTrue(
            tagged.contains(where: {
                $0.pid == getpid() && $0.localPort == clientPort && $0.remotePort == port && $0.serverPID == getpid()
            }))

        // Once the client disconnects (even if server hasn't closed its half yet -> CLOSE_WAIT),
        // serverClientPresence drops back to `.none`.
        Darwin.close(clientFD)
        clientClosed = true
        Darwin.close(acceptedFD)
        acceptedClosed = true
        _ = autoLister.establishedClients()
        XCTAssertEqual(autoLister.serverClientPresence(forChromePID: getpid()), .none)
    }

    func testSelectDebugPortsPrefersDevToolsActivePortAndFallsBackCleanly() {
        XCTAssertEqual(
            LibprocConnectionLister.selectDebugPorts(listeningPorts: [], activePortFromFile: 60157),
            [])
        XCTAssertEqual(
            LibprocConnectionLister.selectDebugPorts(listeningPorts: [60157, 12345], activePortFromFile: 60157),
            [60157])
        // Stale DevToolsActivePort not in live sockets falls back to single listening socket.
        XCTAssertEqual(
            LibprocConnectionLister.selectDebugPorts(listeningPorts: [9333], activePortFromFile: 60157),
            [9333])
        // Multiple sockets with stale/missing file prefers 9222 when present, else sorted ports.
        XCTAssertEqual(
            LibprocConnectionLister.selectDebugPorts(listeningPorts: [9222, 60157], activePortFromFile: nil),
            [9222])
        XCTAssertEqual(
            LibprocConnectionLister.selectDebugPorts(listeningPorts: [60157, 50000], activePortFromFile: nil),
            [50000, 60157])
    }

    func testConnectionTrackerScopesAttributionByServerPIDAcrossChannels() {
        let stablePID: pid_t = 79082
        let devPID: pid_t = 52600
        let stableExisting = ClientConnection(
            pid: 41572, processName: "node", localPort: 50001, remotePort: 9222, serverPID: stablePID)
        let stableNew = ClientConnection(
            pid: 38880, processName: "node", localPort: 50002, remotePort: 9222, serverPID: stablePID)
        let devNew = ClientConnection(
            pid: 52596, processName: "node", localPort: 60456, remotePort: 60157, serverPID: devPID)

        let tracker = ConnectionTracker(settleInterval: 1.5)
        let t0 = Date(timeIntervalSince1970: 1000)
        _ = tracker.observe([stableExisting], promptVisible: false, now: t0)

        // Both Chrome Stable and Chrome Dev receive new connections, and Chrome Dev shows its prompt first.
        let t1 = t0.addingTimeInterval(0.3)
        let devAttributed = tracker.observe(
            [stableExisting, stableNew, devNew],
            promptVisible: true,
            promptServerPID: devPID,
            now: t1)
        XCTAssertEqual(devAttributed, [devNew])

        // Immediately switch to Chrome Stable's prompt without an intervening prompt-free tick:
        // Chrome Dev's attributed requester is promoted and Chrome Stable gets only its own client.
        let t2 = t1.addingTimeInterval(0.3)
        let stableAttributed = tracker.observe(
            [stableExisting, stableNew, devNew],
            promptVisible: true,
            promptServerPID: stablePID,
            now: t2)
        XCTAssertEqual(stableAttributed, [stableNew])
        XCTAssertTrue(tracker.baselineConnections.contains(devNew))
        XCTAssertFalse(tracker.baselineConnections.contains(stableNew))

        // After Stable's prompt closes, both are promoted into baseline.
        let t3 = t2.addingTimeInterval(0.3)
        XCTAssertTrue(
            tracker.observe([stableExisting, stableNew, devNew], promptVisible: false, now: t3).isEmpty)
        XCTAssertEqual(tracker.baselineConnections, [stableExisting, stableNew, devNew])
    }

    // MARK: - Sleep, display-off, screen-lock, and unreliable AX scans

    func testSuspendedTimeDoesNotAdvanceSettleIntervalAcrossSleep() {
        let tracker = ConnectionTracker(settleInterval: 1.5, recentPromotionWindow: 5.0)
        let t0 = Date(timeIntervalSince1970: 1000)
        _ = tracker.observe([existing], promptVisible: false, now: t0)

        // New connection arrives 0.5s before sleep.
        let t1 = t0.addingTimeInterval(0.3)
        _ = tracker.observe([existing, newConn], promptVisible: false, now: t1)
        XCTAssertTrue(tracker.pendingConnections.contains(newConn))

        // Display/system sleeps at t1 + 0.5s for 60s.
        let tSleep = t1.addingTimeInterval(0.5)
        tracker.setSuspended(true, now: tSleep)
        XCTAssertTrue(tracker.isTimeSuspended)

        // Wakes 60s later; first prompt-free tick 0.3s after wake has only 0.8s of active time.
        let tWake = tSleep.addingTimeInterval(60.0)
        tracker.setSuspended(false, now: tWake)
        XCTAssertFalse(tracker.isTimeSuspended)
        XCTAssertTrue(tracker.observe([existing, newConn], promptVisible: false, now: tWake.addingTimeInterval(0.3)).isEmpty)
        XCTAssertFalse(tracker.baselineConnections.contains(newConn), "sleep duration must not count toward settleInterval")
        XCTAssertTrue(tracker.pendingConnections.contains(newConn))

        // Prompt appears 0.6s after wake (1.1s total active time) → attributed.
        let attributed = tracker.observe([existing, newConn], promptVisible: true, now: tWake.addingTimeInterval(0.6))
        XCTAssertEqual(attributed, [newConn])
    }

    func testSuspendedTimeDoesNotExpireRecentPromotionWindowAcrossSleep() {
        let tracker = ConnectionTracker(settleInterval: 1.5, recentPromotionWindow: 5.0)
        let t0 = Date(timeIntervalSince1970: 1000)
        _ = tracker.observe([existing], promptVisible: false, now: t0)

        let t1 = t0.addingTimeInterval(0.3)
        _ = tracker.observe([existing, newConn], promptVisible: false, now: t1)
        let tPromoted = t1.addingTimeInterval(1.6)
        _ = tracker.observe([existing, newConn], promptVisible: false, now: tPromoted)
        XCTAssertTrue(tracker.baselineConnections.contains(newConn))
        XCTAssertEqual(tracker.recentlyPromotedConnections, [newConn])

        // 1.0s after promotion, system sleeps for 120s.
        let tSleep = tPromoted.addingTimeInterval(1.0)
        tracker.setSuspended(true, now: tSleep)
        let tWake = tSleep.addingTimeInterval(120.0)
        tracker.setSuspended(false, now: tWake)

        // Prompt appears 1.5s after wake (2.5s active time since promotion <= 5.0s) → still attributed.
        let attributed = tracker.observe([existing, newConn], promptVisible: true, now: tWake.addingTimeInterval(1.5))
        XCTAssertEqual(attributed, [newConn])
    }

    func testUnreliablePromptObservationKeepsNewConnectionsPendingWithoutPromoting() {
        let tracker = ConnectionTracker(settleInterval: 1.5, recentPromotionWindow: 5.0)
        let t0 = Date(timeIntervalSince1970: 1000)
        _ = tracker.observe([existing], promptVisible: false, now: t0)

        // AX cannot inspect Chrome windows for 10 seconds while a new client connects.
        let t1 = t0.addingTimeInterval(0.3)
        XCTAssertTrue(
            tracker.observe([existing, newConn], promptVisible: false, canObservePrompts: false, now: t1).isEmpty)
        let t2 = t1.addingTimeInterval(10.0)
        XCTAssertTrue(
            tracker.observe([existing, newConn], promptVisible: false, canObservePrompts: false, now: t2).isEmpty)
        XCTAssertFalse(tracker.baselineConnections.contains(newConn))
        XCTAssertEqual(tracker.pendingConnections, [newConn])

        // AX recovers without a prompt yet: connection still gets the full settleInterval from recovery.
        let tRecover = t2.addingTimeInterval(0.3)
        XCTAssertTrue(
            tracker.observe([existing, newConn], promptVisible: false, canObservePrompts: true, now: tRecover).isEmpty)
        XCTAssertFalse(tracker.baselineConnections.contains(newConn))
        XCTAssertEqual(tracker.pendingConnections, [newConn])

        // Prompt appears 0.5s after recovery → attributed immediately.
        let attributed = tracker.observe(
            [existing, newConn], promptVisible: true, canObservePrompts: true, now: tRecover.addingTimeInterval(0.5))
        XCTAssertEqual(attributed, [newConn])
    }

    func testUnreliablePromptObservationDoesNotPrematurelyCloseActivePromptSession() {
        let tracker = ConnectionTracker(settleInterval: 1.5)
        let t0 = Date(timeIntervalSince1970: 1000)
        _ = tracker.observe([existing], promptVisible: false, now: t0)

        let t1 = t0.addingTimeInterval(0.3)
        XCTAssertEqual(tracker.observe([existing, newConn], promptVisible: true, now: t1), [newConn])

        // Transient AX error returns promptVisible=false with canObservePrompts=false:
        // must NOT treat the prompt as closed or promote newConn into baseline.
        let t2 = t1.addingTimeInterval(0.3)
        XCTAssertTrue(
            tracker.observe([existing, newConn], promptVisible: false, canObservePrompts: false, now: t2).isEmpty)
        XCTAssertFalse(tracker.baselineConnections.contains(newConn))

        // AX recovers and prompt is still visible → newConn is still non-baseline and attributable.
        let t3 = t2.addingTimeInterval(0.3)
        XCTAssertEqual(
            tracker.observe([existing, newConn], promptVisible: true, canObservePrompts: true, now: t3),
            [newConn])
    }
}
