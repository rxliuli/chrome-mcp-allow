import Foundation

/// Append-only decision log. Default path `~/Library/Logs/ChromeMCPAllow.log`,
/// overridable with `CHROME_MCP_ALLOW_LOG`.
public final class AppLog {
    public let fileURL: URL
    private let lock = NSLock()
    private let formatter: ISO8601DateFormatter
    private let echoToStandardError: Bool

    public init(
        fileURL: URL = AppLog.defaultLogURL(),
        echoToStandardError: Bool = false
    ) {
        self.fileURL = fileURL
        self.echoToStandardError = echoToStandardError
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        self.formatter = formatter
    }

    public static func defaultLogURL(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let raw = environment["CHROME_MCP_ALLOW_LOG"], !raw.isEmpty {
            return URL(fileURLWithPath: (raw as NSString).expandingTildeInPath)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/ChromeMCPAllow.log")
    }

    public func log(_ message: String) {
        let line = "[\(formatter.string(from: Date()))] \(message)\n"
        lock.lock()
        defer { lock.unlock() }
        if echoToStandardError {
            FileHandle.standardError.write(Data(line.utf8))
        }
        let url = fileURL
        let manager = FileManager.default
        if !manager.fileExists(atPath: url.path) {
            try? manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            manager.createFile(atPath: url.path, contents: nil)
        }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(line.utf8))
        }
    }
}
