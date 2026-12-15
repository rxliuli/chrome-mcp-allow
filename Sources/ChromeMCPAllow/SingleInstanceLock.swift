import CryptoKit
import Darwin
import Foundation

/// Per-policy-file non-blocking advisory lock so launching the app twice for the same policy
/// doesn't produce duplicate menu bar icons fighting over the same Chrome prompt, while E2E
/// runs with isolated `CHROME_MCP_ALLOW_POLICY` paths can coexist safely.
final class SingleInstanceLock {
    private var fd: Int32 = -1
    let lockURL: URL

    init(policyURL: URL) {
        let canonical = policyURL.standardizedFileURL.path
        let digest = SHA256.hash(data: Data(canonical.utf8))
        let hex = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        self.lockURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("com.rxliuli.chrome-mcp-allow.\(hex).lock")
    }

    deinit {
        release()
    }

    /// Attempts to acquire an exclusive lock without blocking. Returns `false` if another live
    /// instance already holds the lock for the same policy path.
    func acquire() -> Bool {
        let handle = open(lockURL.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard handle >= 0 else { return true }  // Fail open if temp dir is somehow unwritable.
        if flock(handle, LOCK_EX | LOCK_NB) != 0 {
            close(handle)
            return false
        }
        // Record our PID for diagnostics.
        _ = ftruncate(handle, 0)
        let pidString = "\(getpid())\n"
        _ = pidString.withCString { ptr in
            write(handle, ptr, strlen(ptr))
        }
        fd = handle
        return true
    }

    func release() {
        guard fd >= 0 else { return }
        _ = flock(fd, LOCK_UN)
        close(fd)
        fd = -1
    }
}
