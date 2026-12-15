import Darwin
import Foundation

/// Watches the parent directory of `policy.json` so external edits (including atomic saves via
/// temp-file rename) trigger a debounced reload automatically.
final class PolicyFileWatcher {
    private let policyURL: URL
    private let onChange: () -> Void
    private let queue = DispatchQueue(label: "com.rxliuli.chrome-mcp-allow.policy-watcher")
    private var directoryFD: Int32 = -1
    private var source: DispatchSourceFileSystemObject?
    private var debounceWork: DispatchWorkItem?
    private var lastSignature: FileSignature?

    private struct FileSignature: Equatable {
        let exists: Bool
        let size: off_t
        let mtimeSec: Int
        let mtimeNsec: Int
        let inode: UInt64
    }

    init(policyURL: URL, onChange: @escaping () -> Void) {
        self.policyURL = policyURL
        self.onChange = onChange
    }

    deinit {
        stop()
    }

    func start() {
        stop()
        let directory = policyURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fd = open(directory.path, O_EVTONLY)
        guard fd >= 0 else { return }
        directoryFD = fd
        lastSignature = currentSignature()

        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .delete, .extend, .attrib],
            queue: queue
        )
        src.setEventHandler { [weak self] in
            self?.scheduleCheck()
        }
        src.setCancelHandler { [fd] in
            close(fd)
        }
        source = src
        src.resume()
    }

    func stop() {
        debounceWork?.cancel()
        debounceWork = nil
        if let src = source {
            src.cancel()
            source = nil
            directoryFD = -1
        } else if directoryFD >= 0 {
            close(directoryFD)
            directoryFD = -1
        }
    }

    /// Snapshots the current on-disk file signature after an internal save so our own writes do
    /// not trigger a redundant reload.
    func noteInternalChange() {
        queue.async { [weak self] in
            guard let self else { return }
            self.lastSignature = self.currentSignature()
        }
    }

    private func scheduleCheck() {
        debounceWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let sig = self.currentSignature()
            guard sig != self.lastSignature else { return }
            self.lastSignature = sig
            DispatchQueue.main.async { [weak self] in
                self?.onChange()
            }
        }
        debounceWork = work
        queue.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    private func currentSignature() -> FileSignature {
        var st = stat()
        guard stat(policyURL.path, &st) == 0 else {
            return FileSignature(exists: false, size: 0, mtimeSec: 0, mtimeNsec: 0, inode: 0)
        }
        return FileSignature(
            exists: true,
            size: st.st_size,
            mtimeSec: st.st_mtimespec.tv_sec,
            mtimeNsec: st.st_mtimespec.tv_nsec,
            inode: st.st_ino
        )
    }
}
