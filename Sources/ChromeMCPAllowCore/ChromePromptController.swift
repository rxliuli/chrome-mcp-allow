import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Snapshot of a visible Chrome remote-debugging prompt, including a generation that
/// identifies this particular prompt occurrence.
public struct PromptSnapshot: Equatable {
    public let chromePID: pid_t
    public let title: String
    public let hasAllowButton: Bool
    public let hasCancelButton: Bool
    /// Monotonically increasing id for the visible sheet. Incremented whenever a different
    /// sheet element appears (or after the previous prompt disappeared), so decisions and
    /// retries can never be applied to a newer prompt.
    public let generation: UInt64
    public let matchKind: PromptMatchKind
    /// Chrome UI locale that localized the prompt (e.g. `zh_CN`, `ja`, `en`).
    public let locale: String
    /// Localized title of the Allow / Cancel buttons actually matched inside the sheet.
    public let allowButtonTitle: String?
    public let cancelButtonTitle: String?

    public init(
        chromePID: pid_t,
        title: String,
        hasAllowButton: Bool,
        hasCancelButton: Bool,
        generation: UInt64 = 1,
        matchKind: PromptMatchKind = .title,
        locale: String = "en",
        allowButtonTitle: String? = nil,
        cancelButtonTitle: String? = nil
    ) {
        self.chromePID = chromePID
        self.title = title
        self.hasAllowButton = hasAllowButton
        self.hasCancelButton = hasCancelButton
        self.generation = generation
        self.matchKind = matchKind
        self.locale = locale
        self.allowButtonTitle = allowButtonTitle
        self.cancelButtonTitle = cancelButtonTitle
    }
}

public enum PromptAction: String {
    case allow
    case cancel
}

public enum PromptPressResult: Equatable {
    case pressed
    /// No prompt is visible.
    case notFound
    /// A different prompt than the expected one is visible; nothing was pressed.
    case changed(generation: UInt64)
    case actionFailed(Int32)

    public var description: String {
        switch self {
        case .pressed: return "pressed"
        case .notFound: return "not_found"
        case .changed(let generation): return "changed generation=\(generation)"
        case .actionFailed(let code): return "failed err=\(code)"
        }
    }
}

public enum PromptFallbackResult: String, Equatable {
    /// The sheet's own Cancel button dismissed the prompt.
    case dismissedByAxCancel = "dismissed_by_ax_cancel"
    /// Chrome was frontmost and received a synthesized Escape.
    case dismissedByEscape = "dismissed_by_escape"
    /// Neither AX Cancel nor Escape removed the prompt.
    case notDismissed = "not_dismissed"
    /// Chrome could not be made frontmost, so no global Escape was posted.
    case skippedNotFrontmost = "skipped_not_frontmost"
    /// A different prompt (or none) is visible; the fallback did nothing.
    case stalePrompt = "stale_prompt"
}

public protocol ChromePromptControlling {
    /// True when a Google Chrome process is running (no AX or subprocess work).
    func isChromeRunning() -> Bool
    /// The currently visible Chrome remote-debugging prompt, if any.
    func currentPrompt() -> PromptSnapshot?
    /// Presses Allow or Cancel inside the prompt's AXSheet only if the visible prompt is the
    /// expected one. Returns `.changed` when a different prompt is visible.
    func press(_ action: PromptAction, expecting expected: PromptSnapshot) -> PromptPressResult
    /// Last-resort dismissal for a prompt whose AXPress had no effect: retries the sheet's own
    /// Cancel through AX, and only posts a global Escape if Chrome is actually frontmost.
    @discardableResult
    func dismissWithFallback(expecting expected: PromptSnapshot) -> PromptFallbackResult
    /// AXSheet titles observed during the last prompt scan (diagnostics).
    var lastObservedSheetTitles: [String] { get }
    /// True when the last scan hit the per-sheet node budget.
    var lastSheetScanTruncated: Bool { get }
}

/// Drives Google Chrome's native "Allow remote debugging?" dialog through macOS Accessibility.
public final class ChromeAccessibilityController: ChromePromptControlling {
    public static let chromeBundleIdentifier = "com.google.Chrome"

    private let localization: any PromptLocalizationProviding
    private let stateLock = NSLock()
    private var generation: UInt64 = 0
    private var activeSheet: AXUIElement?
    private var activeChromePID: pid_t = 0
    private var observedSheetTitles: [String] = []
    private var sheetScanTruncated = false

    public init(localization: any PromptLocalizationProviding = ChromeLocalizationCatalog.shared) {
        self.localization = localization
    }

    public static func runningChromeApplications() -> [NSRunningApplication] {
        NSRunningApplication.runningApplications(withBundleIdentifier: chromeBundleIdentifier)
    }

    /// Only posts a global keystroke when the frontmost app really is Google Chrome.
    public static func shouldPostEscape(frontmostBundleIdentifier: String?) -> Bool {
        frontmostBundleIdentifier == chromeBundleIdentifier
    }

    public func isChromeRunning() -> Bool {
        !Self.runningChromeApplications().isEmpty
    }

    public var lastObservedSheetTitles: [String] {
        withStateLock { observedSheetTitles }
    }

    public var lastSheetScanTruncated: Bool {
        withStateLock { sheetScanTruncated }
    }

    private struct Resolved {
        let snapshot: PromptSnapshot
        let located: LocatedPrompt
    }

    public func currentPrompt() -> PromptSnapshot? {
        resolveCurrentPrompt()?.snapshot
    }

    public func press(_ action: PromptAction, expecting expected: PromptSnapshot) -> PromptPressResult {
        guard let resolved = resolveCurrentPrompt() else { return .notFound }
        guard resolved.snapshot == expected else {
            return .changed(generation: resolved.snapshot.generation)
        }
        let button = action == .allow ? resolved.located.allowButton : resolved.located.cancelButton
        guard let button else { return .notFound }
        let error = button.performPress()
        return error == .success ? .pressed : .actionFailed(error.rawValue)
    }

    /// First retries the sheet's own Cancel button through AX (no focus stealing). If that
    /// does not dismiss the same prompt, activates Chrome and posts Escape only when Chrome is
    /// actually the frontmost application, so the keystroke can never land in another app.
    @discardableResult
    public func dismissWithFallback(expecting expected: PromptSnapshot) -> PromptFallbackResult {
        guard let initial = resolveCurrentPrompt() else { return .stalePrompt }
        guard initial.snapshot == expected else { return .stalePrompt }

        if let cancel = initial.located.cancelButton {
            _ = cancel.performPress()
            Thread.sleep(forTimeInterval: 0.2)
            guard let afterCancel = currentPrompt() else { return .dismissedByAxCancel }
            guard afterCancel == expected else { return .stalePrompt }
        }

        guard
            let app =
                Self.runningChromeApplications().first(where: { $0.processIdentifier == expected.chromePID })
                ?? Self.runningChromeApplications().first
        else { return .notDismissed }

        _ = Self.runOnMain(timeout: 1.0) {
            app.activate(options: [.activateAllWindows])
        }
        Thread.sleep(forTimeInterval: 0.15)

        let frontmostBundleID: String? = Self.runOnMain(timeout: 1.0) {
            NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        } ?? nil
        guard Self.shouldPostEscape(frontmostBundleIdentifier: frontmostBundleID) else {
            return .skippedNotFrontmost
        }
        guard let beforeEscape = currentPrompt(), beforeEscape == expected else {
            return .stalePrompt
        }
        postEscape()
        return .dismissedByEscape
    }

    // MARK: - Internals

    private func resolveCurrentPrompt() -> Resolved? {
        let apps = Self.runningChromeApplications()
        var titles: [String] = []
        var titlesSeen = Set<String>()
        var truncated = false
        var found: (pid_t, LocatedPrompt)?

        for app in apps {
            if let catalog = localization as? ChromeLocalizationCatalog {
                catalog.refreshIfNeeded(forChromePID: app.processIdentifier)
            }
            let scan = Self.scanChrome(pid: app.processIdentifier, localization: localization)
            for title in scan.observedSheetTitles where titlesSeen.insert(title).inserted {
                titles.append(title)
            }
            if scan.truncated { truncated = true }
            if found == nil, let prompt = scan.prompt {
                found = (app.processIdentifier, prompt)
            }
        }

        stateLock.lock()
        defer { stateLock.unlock() }
        observedSheetTitles = titles
        sheetScanTruncated = truncated

        guard let (pid, located) = found else {
            activeSheet = nil
            activeChromePID = 0
            return nil
        }

        let sheetElement = (located.sheet as? SystemAXNode)?.element
        let sameSheet: Bool
        if let activeSheet, let sheetElement, activeChromePID == pid {
            sameSheet = CFEqual(activeSheet, sheetElement)
        } else {
            sameSheet = false
        }
        if !sameSheet {
            generation &+= 1
            activeSheet = sheetElement
            activeChromePID = pid
        }
        let snapshot = PromptSnapshot(
            chromePID: pid,
            title: located.sheetTitle,
            hasAllowButton: located.allowButton != nil,
            hasCancelButton: located.cancelButton != nil,
            generation: generation,
            matchKind: located.matchKind,
            locale: located.locale,
            allowButtonTitle: located.allowButtonTitle,
            cancelButtonTitle: located.cancelButtonTitle)
        return Resolved(snapshot: snapshot, located: located)
    }

    private func postEscape() {
        guard let source = CGEventSource(stateID: .hidSystemState) else { return }
        let escapeKeyCode: CGKeyCode = 53
        if let down = CGEvent(keyboardEventSource: source, virtualKey: escapeKeyCode, keyDown: true) {
            down.post(tap: .cghidEventTap)
        }
        usleep(30_000)
        if let up = CGEvent(keyboardEventSource: source, virtualKey: escapeKeyCode, keyDown: false) {
            up.post(tap: .cghidEventTap)
        }
    }

    static func scanChrome(
        pid: pid_t,
        localization: any PromptLocalizationProviding = EnglishPromptLocalization()
    ) -> PromptScanResult {
        let appElement = AXUIElementCreateApplication(pid)
        let windows = (SystemAXNode.attribute(appElement, kAXWindowsAttribute) as? [AXUIElement]) ?? []
        let roots: [any AXTreeNode] = windows.map { SystemAXNode($0) }
        return PromptLocator.scan(in: roots, localization: localization)
    }

    private func withStateLock<T>(_ body: () -> T) -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return body()
    }

    private static func runOnMain<T>(timeout: TimeInterval, _ work: @escaping () -> T) -> T? {
        if Thread.isMainThread {
            return work()
        }
        let semaphore = DispatchSemaphore(value: 0)
        var result: T?
        DispatchQueue.main.async {
            result = work()
            semaphore.signal()
        }
        let waitResult = semaphore.wait(timeout: .now() + timeout)
        return waitResult == .success ? result : nil
    }
}

/// Lightweight main-thread `AXObserver` that listens for Chrome's `kAXSheetCreatedNotification`
/// so the watcher wakes up immediately (~20 ms) when a prompt sheet appears instead of waiting
/// for the next polling interval. Must be controlled from the main thread.
public final class ChromeSheetObserver {
    private var observer: AXObserver?
    private var observedPID: pid_t = 0
    private let onSheetCreated: () -> Void

    public init(onSheetCreated: @escaping () -> Void) {
        self.onSheetCreated = onSheetCreated
    }

    deinit {
        detach()
    }

    /// Attaches to the given Chrome PID if not already attached. Safe to call repeatedly.
    public func attach(to pid: pid_t) {
        guard pid > 0 else {
            detach()
            return
        }
        if observedPID == pid, observer != nil { return }
        detach()

        var created: AXObserver?
        let callback: AXObserverCallback = { _, _, _, refcon in
            guard let refcon else { return }
            let box = Unmanaged<ChromeSheetObserver>.fromOpaque(refcon).takeUnretainedValue()
            box.onSheetCreated()
        }
        guard AXObserverCreate(pid, callback, &created) == .success, let obs = created else {
            return
        }
        let appElement = AXUIElementCreateApplication(pid)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let err = AXObserverAddNotification(obs, appElement, kAXSheetCreatedNotification as CFString, refcon)
        guard err == .success || err == .notificationAlreadyRegistered else {
            return
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        observer = obs
        observedPID = pid
    }

    public func detach() {
        guard let obs = observer else {
            observedPID = 0
            return
        }
        if observedPID > 0 {
            let appElement = AXUIElementCreateApplication(observedPID)
            AXObserverRemoveNotification(obs, appElement, kAXSheetCreatedNotification as CFString)
        }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        observer = nil
        observedPID = 0
    }
}
