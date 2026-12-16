import AppKit
import Foundation

/// Supported Google Chrome release channels on macOS.
public enum ChromeChannel: String, CaseIterable, Equatable, Hashable, Sendable {
    case stable
    case beta
    case dev
    case canary

    public var bundleIdentifier: String {
        switch self {
        case .stable: return "com.google.Chrome"
        case .beta: return "com.google.Chrome.beta"
        case .dev: return "com.google.Chrome.dev"
        case .canary: return "com.google.Chrome.canary"
        }
    }

    public var displayName: String {
        switch self {
        case .stable: return "Google Chrome"
        case .beta: return "Google Chrome Beta"
        case .dev: return "Google Chrome Dev"
        case .canary: return "Google Chrome Canary"
        }
    }

    public var defaultAppPath: String {
        "/Applications/\(displayName).app"
    }

    public var userDataDirectoryRelativePath: String {
        switch self {
        case .stable: return "Library/Application Support/Google/Chrome"
        case .beta: return "Library/Application Support/Google/Chrome Beta"
        case .dev: return "Library/Application Support/Google/Chrome Dev"
        case .canary: return "Library/Application Support/Google/Chrome Canary"
        }
    }

    public init?(bundleIdentifier: String?) {
        guard let bundleIdentifier else { return nil }
        guard let matched = Self.allCases.first(where: { $0.bundleIdentifier == bundleIdentifier }) else {
            return nil
        }
        self = matched
    }

    public static let allBundleIdentifiers: Set<String> = Set(allCases.map(\.bundleIdentifier))

    public static func isSupported(bundleIdentifier: String?) -> Bool {
        guard let bundleIdentifier else { return false }
        return allBundleIdentifiers.contains(bundleIdentifier)
    }

    public static func displayName(forBundleIdentifier bundleIdentifier: String?, fallback: String? = nil) -> String {
        if let channel = ChromeChannel(bundleIdentifier: bundleIdentifier) {
            return channel.displayName
        }
        if let fallback, !fallback.isEmpty {
            return fallback
        }
        return ChromeChannel.stable.displayName
    }

    /// All currently running Google Chrome applications across every supported release channel,
    /// ordered deterministically by channel (`stable`, `beta`, `dev`, `canary`).
    public static func runningApplications() -> [NSRunningApplication] {
        var result: [NSRunningApplication] = []
        var seen = Set<pid_t>()
        for channel in allCases {
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: channel.bundleIdentifier) {
                if seen.insert(app.processIdentifier).inserted {
                    result.append(app)
                }
            }
        }
        return result
    }
}

/// Lightweight metadata for a running Chrome browser main process.
public struct ChromeProcessInfo: Equatable, Hashable, Sendable {
    public let pid: pid_t
    public let bundleIdentifier: String
    public let displayName: String
    public let channel: ChromeChannel?
    public let bundleURL: URL?

    public init(
        pid: pid_t,
        bundleIdentifier: String = ChromeChannel.stable.bundleIdentifier,
        displayName: String? = nil,
        channel: ChromeChannel? = nil,
        bundleURL: URL? = nil
    ) {
        let resolvedChannel = channel ?? ChromeChannel(bundleIdentifier: bundleIdentifier)
        self.pid = pid
        self.bundleIdentifier = bundleIdentifier
        self.displayName = displayName ?? resolvedChannel?.displayName ?? ChromeChannel.stable.displayName
        self.channel = resolvedChannel
        self.bundleURL = bundleURL
    }

    public init(application: NSRunningApplication) {
        let bundleID = application.bundleIdentifier ?? ChromeChannel.stable.bundleIdentifier
        let resolvedChannel = ChromeChannel(bundleIdentifier: bundleID)
        self.pid = application.processIdentifier
        self.bundleIdentifier = bundleID
        self.displayName = resolvedChannel?.displayName ?? application.localizedName ?? ChromeChannel.stable.displayName
        self.channel = resolvedChannel
        self.bundleURL = application.bundleURL
    }
}

/// An active Chrome remote-debugging loopback listener discovered at runtime.
public struct DebugTarget: Equatable, Hashable, Sendable {
    public let chromePID: pid_t
    public let bundleIdentifier: String
    public let displayName: String
    public let port: Int

    public init(chromePID: pid_t, bundleIdentifier: String, displayName: String, port: Int) {
        self.chromePID = chromePID
        self.bundleIdentifier = bundleIdentifier
        self.displayName = displayName
        self.port = port
    }
}

/// Reads Chrome's `DevToolsActivePort` file to discover the active remote-debugging TCP port.
public enum DevToolsActivePortReader {
    /// Parses the port number from the first non-empty line of a `DevToolsActivePort` file.
    public static func readPort(from fileURL: URL) -> UInt16? {
        guard let content = try? String(contentsOf: fileURL, encoding: .utf8) else { return nil }
        return parsePort(from: content)
    }

    public static func parsePort(from content: String) -> UInt16? {
        for line in content.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            guard let port = UInt16(trimmed), port > 0 else { return nil }
            return port
        }
        return nil
    }

    public static func activePortURL(
        for channel: ChromeChannel,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        homeDirectory
            .appendingPathComponent(channel.userDataDirectoryRelativePath, isDirectory: true)
            .appendingPathComponent("DevToolsActivePort")
    }

    public static func readPort(
        for channel: ChromeChannel,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> UInt16? {
        readPort(from: activePortURL(for: channel, homeDirectory: homeDirectory))
    }
}
