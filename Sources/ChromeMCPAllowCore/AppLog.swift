import Darwin
import Foundation

/// Append-only decision log with size-based rotation and persistent file handle reuse.
/// Default path `~/Library/Logs/ChromeMCPAllow.log`, overridable with `CHROME_MCP_ALLOW_LOG`.
public final class AppLog {
    public let fileURL: URL
    public let maxFileSize: UInt64
    private let lock = NSLock()
    private let formatter: ISO8601DateFormatter
    private let echoToStandardError: Bool
    private var fileHandle: FileHandle?
    private var openInode: UInt64?

    public init(
        fileURL: URL = AppLog.defaultLogURL(),
        echoToStandardError: Bool = false,
        maxFileSize: UInt64 = 5 * 1024 * 1024
    ) {
        self.fileURL = fileURL
        self.echoToStandardError = echoToStandardError
        self.maxFileSize = maxFileSize
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        self.formatter = formatter
    }

    deinit {
        lock.lock()
        try? fileHandle?.close()
        fileHandle = nil
        lock.unlock()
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
        lock.lock()
        defer { lock.unlock() }

        let line = "[\(formatter.string(from: Date()))] \(message)\n"
        let payload = Data(line.utf8)
        if echoToStandardError {
            FileHandle.standardError.write(payload)
        }
        guard let handle = ensureOpenHandleLocked(incomingBytes: UInt64(payload.count)) else {
            return
        }
        do {
            try handle.seekToEnd()
            try handle.write(contentsOf: payload)
        } catch {
            closeHandleLocked()
        }
    }

    /// Ensures the log file exists on disk so users can open it from the menu bar even before
    /// any events have been appended.
    public func ensureFileExists() {
        lock.lock()
        defer { lock.unlock() }
        _ = ensureOpenHandleLocked(incomingBytes: 0)
    }

    // MARK: - Internals (lock held)

    private func ensureOpenHandleLocked(incomingBytes: UInt64) -> FileHandle? {
        let path = fileURL.path
        var st = stat()
        let exists = stat(path, &st) == 0

        if exists, maxFileSize > 0, UInt64(max(0, st.st_size)) + incomingBytes > maxFileSize {
            rotateLocked()
            return openNewHandleLocked()
        }

        if let handle = fileHandle {
            if exists, openInode == st.st_ino {
                return handle
            }
            // File was removed or replaced externally: reopen cleanly.
            closeHandleLocked()
        }
        return openNewHandleLocked()
    }

    private func openNewHandleLocked() -> FileHandle? {
        let fm = FileManager.default
        if !fm.fileExists(atPath: fileURL.path) {
            try? fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            fm.createFile(atPath: fileURL.path, contents: nil)
        }
        guard let handle = try? FileHandle(forWritingTo: fileURL) else { return nil }
        var st = stat()
        openInode = stat(fileURL.path, &st) == 0 ? st.st_ino : nil
        fileHandle = handle
        return handle
    }

    private func rotateLocked() {
        closeHandleLocked()
        let fm = FileManager.default
        let backupURL = URL(fileURLWithPath: fileURL.path + ".1")
        try? fm.removeItem(at: backupURL)
        try? fm.moveItem(at: fileURL, to: backupURL)
    }

    private func closeHandleLocked() {
        try? fileHandle?.close()
        fileHandle = nil
        openInode = nil
    }
}
