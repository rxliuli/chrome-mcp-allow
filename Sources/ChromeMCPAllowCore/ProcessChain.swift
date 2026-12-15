import Darwin
import Foundation

/// One process in an ancestry chain, resolved from kernel process info.
public struct ProcessNode: Codable, Equatable, Hashable {
    public let pid: pid_t
    public let ppid: pid_t
    /// Canonical executable path from `proc_pidpath` (symlinks resolved by the kernel).
    /// For a `#!/usr/bin/env node` script this is the `node` binary.
    public let executablePath: String
    /// Process title reported by `argv[0]` (`KERN_PROCARGS2`). Node-based tools overwrite
    /// this via `process.title`, which is how `pi` and `chrome-devtools-mcp` are told apart
    /// from a plain `node` process.
    public let processTitle: String

    public init(pid: pid_t, ppid: pid_t, executablePath: String, processTitle: String) {
        self.pid = pid
        self.ppid = ppid
        self.executablePath = executablePath
        self.processTitle = processTitle
    }
}

public protocol ProcessChainProviding {
    /// Ancestry chain starting with `pid`, walking parents up to (and including) launchd.
    func chain(for pid: pid_t) -> [ProcessNode]
}

/// Reads process ancestry from the kernel: `sysctl` (`KERN_PROC_PID`, `KERN_PROCARGS2`)
/// and `proc_pidpath`. No subprocesses are spawned.
public struct SystemProcessChainProvider: ProcessChainProviding {
    public let maxDepth: Int

    public init(maxDepth: Int = 32) {
        self.maxDepth = maxDepth
    }

    public func chain(for pid: pid_t) -> [ProcessNode] {
        var result: [ProcessNode] = []
        var seen = Set<pid_t>()
        var current = pid
        while current > 0, !seen.contains(current), result.count < maxDepth {
            seen.insert(current)
            guard let parent = Self.parentPID(of: current) else { break }
            let executable = Self.executablePath(of: current) ?? ""
            // `KERN_PROCARGS2` can fail for another user's process (or one that just exited).
            // Falling back to the executable basename is deliberately conservative: a runtime
            // whose process.title was overwritten (e.g. `pi` on node) is then treated as generic
            // `node` rather than as its title, so we never trust a title we could not read.
            let title = Self.processTitle(of: current)
                ?? (executable.isEmpty ? "" : (executable as NSString).lastPathComponent)
            result.append(
                ProcessNode(pid: current, ppid: parent, executablePath: executable, processTitle: title))
            if current == 1 || parent <= 0 || parent == current {
                break
            }
            current = parent
        }
        return result
    }

    // MARK: - Kernel queries

    static func parentPID(of pid: pid_t) -> pid_t? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        let result = sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0)
        guard result == 0, size > 0 else { return nil }
        return info.kp_eproc.e_ppid
    }

    static func executablePath(of pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4096)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(cString: buffer)
    }

    static func processTitle(of pid: pid_t) -> String? {
        guard let args = processArguments(of: pid), !args.isEmpty else { return nil }
        return args[0]
    }

    /// Parses `KERN_PROCARGS2`: `argc`, executable path, NUL padding, then `argc` argv strings.
    static func processArguments(of pid: pid_t) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else {
            return nil
        }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else {
            return nil
        }
        // `loadUnaligned` avoids requiring the buffer's base address to be 4-byte aligned.
        let argc: Int32 = buffer.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        guard argc > 0 else { return [] }
        var index = MemoryLayout<Int32>.size
        // Skip the executable path (NUL-terminated) and the alignment NULs after it.
        while index < size, buffer[index] != 0 { index += 1 }
        while index < size, buffer[index] == 0 { index += 1 }
        var arguments: [String] = []
        var parsed: Int32 = 0
        while index < size, parsed < argc {
            let start = index
            while index < size, buffer[index] != 0 { index += 1 }
            let slice = buffer[start..<min(index, size)]
            arguments.append(String(decoding: slice, as: UTF8.self))
            if index < size { index += 1 }
            parsed += 1
        }
        return arguments
    }
}
