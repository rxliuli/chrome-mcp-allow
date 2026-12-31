import ApplicationServices
import Foundation

/// Minimal accessibility node so Chrome's prompt tree can be traversed both live and with
/// synthetic trees in unit tests.
public protocol AXTreeNode {
    var role: String { get }
    var subrole: String { get }
    var title: String { get }
    var children: [any AXTreeNode] { get }
    /// Attached sheets (`AXSheets` attribute). Empty when the element does not expose one.
    var sheets: [any AXTreeNode] { get }
    /// Attached sheets along with any Accessibility IPC error encountered while querying them.
    func readSheets() -> (nodes: [any AXTreeNode], error: AXError?)
    /// Child nodes along with any Accessibility IPC error encountered while querying them.
    func readChildren() -> (nodes: [any AXTreeNode], error: AXError?)
    /// Performs `AXPress` on the element. Returns the accessibility error code
    /// (`.success` == 0 when the action was accepted).
    func performPress() -> AXError
}

public extension AXTreeNode {
    func readSheets() -> (nodes: [any AXTreeNode], error: AXError?) {
        (sheets, nil)
    }

    func readChildren() -> (nodes: [any AXTreeNode], error: AXError?) {
        (children, nil)
    }
}

/// Live accessibility element backed by `AXUIElement`.
public struct SystemAXNode: AXTreeNode {
    public let element: AXUIElement

    public init(_ element: AXUIElement) {
        self.element = element
    }

    public var role: String {
        (SystemAXNode.attribute(element, kAXRoleAttribute) as? String) ?? ""
    }

    public var subrole: String {
        (SystemAXNode.attribute(element, kAXSubroleAttribute) as? String) ?? ""
    }

    public var title: String {
        (SystemAXNode.attribute(element, kAXTitleAttribute) as? String) ?? ""
    }

    public var children: [any AXTreeNode] {
        readChildren().nodes
    }

    public var sheets: [any AXTreeNode] {
        readSheets().nodes
    }

    public func readSheets() -> (nodes: [any AXTreeNode], error: AXError?) {
        let result = SystemAXNode.attributeResult(element, "AXSheets")
        if let error = result.error {
            return error == .attributeUnsupported ? ([], nil) : ([], error)
        }
        let elements = (result.value as? [AXUIElement]) ?? []
        return (elements.map { SystemAXNode($0) }, nil)
    }

    public func readChildren() -> (nodes: [any AXTreeNode], error: AXError?) {
        let result = SystemAXNode.attributeResult(element, kAXChildrenAttribute)
        if let error = result.error {
            return error == .attributeUnsupported ? ([], nil) : ([], error)
        }
        let elements = (result.value as? [AXUIElement]) ?? []
        return (elements.map { SystemAXNode($0) }, nil)
    }

    public func performPress() -> AXError {
        AXUIElementPerformAction(element, kAXPressAction as CFString)
    }

    /// Copies an Accessibility attribute, preserving any non-empty IPC error so callers can
    /// distinguish an unreliable scan (e.g. `.cannotComplete`, `.apiDisabled`) from a clean
    /// empty result (`.success` / `.noValue`).
    public static func attributeResult(_ element: AXUIElement, _ name: String) -> (value: AnyObject?, error: AXError?) {
        var value: AnyObject?
        let error = AXUIElementCopyAttributeValue(element, name as CFString, &value)
        if error == .success {
            return (value, nil)
        }
        if error == .noValue {
            return (nil, nil)
        }
        return (nil, error)
    }

    public static func attribute(_ element: AXUIElement, _ name: String) -> AnyObject? {
        let result = attributeResult(element, name)
        return result.error == nil ? result.value : nil
    }
}

/// How the prompt was recognized and its buttons identified (logged as `match=`).
public enum PromptMatchKind: String, Equatable {
    /// Structure + localized strings resolved from Chrome's installed locale.pak.
    case pak
    /// Structure/title matched, but button labels came from the order fallback or English
    /// fallback (no locale.pak data matched).
    case title
    /// Recognized purely by the alert-dialog structure and fixed button order (unknown locale
    /// or unavailable locale data).
    case structure
}

/// The remote-debugging prompt sheet and the buttons found inside it.
public struct LocatedPrompt {
    public let sheet: (any AXTreeNode)?
    public let sheetTitle: String
    public let allowButton: (any AXTreeNode)?
    public let cancelButton: (any AXTreeNode)?
    public let matchKind: PromptMatchKind
    public let locale: String
    public let allowButtonTitle: String?
    public let cancelButtonTitle: String?
}

/// Result of one prompt scan, including diagnostics about the sheets Chrome exposed.
public struct PromptScanResult {
    public let prompt: LocatedPrompt?
    /// Titles of every AXSheet seen on Chrome's windows during this scan (for diagnostics).
    public let observedSheetTitles: [String]
    /// True when the button search inside a sheet hit its node budget.
    public let truncated: Bool
    /// First Accessibility IPC error encountered while querying Chrome windows/sheets, if any.
    /// `nil` indicates a clean scan where `prompt == nil` reliably means no prompt is visible.
    public let scanError: AXError?

    public var isReliable: Bool { scanError == nil }

    public init(
        prompt: LocatedPrompt?,
        observedSheetTitles: [String],
        truncated: Bool,
        scanError: AXError? = nil
    ) {
        self.prompt = prompt
        self.observedSheetTitles = observedSheetTitles
        self.truncated = truncated
        self.scanError = scanError
    }
}

/// Locates Chrome's remote-debugging prompt inside the Accessibility tree.
///
/// Detection is **structure-first**: Chrome's prompt is an `AXSheet` containing an
/// `AXApplicationAlertDialog` group with a heading, static texts and three `AXPress` buttons
/// laid out in the fixed AX order `[Turn off in settings, Cancel, Allow]` (verified live for
/// en, zh-Hans, ja, de, fr and RTL ar). The scan never walks the whole window: it only
/// inspects each window's `AXSheets` attribute and direct `AXSheet` children, then scans inside
/// that small sheet subtree (a 17-node subtree on Chrome 159).
///
/// Localization comes from `PromptLocalizationProviding` (installed Chrome `locale.pak`): the
/// observed sheet title self-calibrates the active Chrome locale, localized Allow/Cancel button
/// labels are matched against the buttons, and the fixed button order is the fallback when the
/// locale pack is unavailable or the label is unfamiliar. Ghost copies of the alert outside the
/// sheet and web-content siblings are ignored.
public enum PromptLocator {
    public static let sheetRole = "AXSheet"
    public static let alertDialogSubrole = "AXApplicationAlertDialog"
    public static let defaultMaxSheetNodes = 512

    /// Lowercases and strips whitespace, punctuation and symbols/controls so titles compare
    /// across full-width/half-width punctuation, NBSP and hyphenation differences.
    public static func normalize(_ text: String) -> String {
        let lowered = text.lowercased()
        var scalars = String.UnicodeScalarView()
        for scalar in lowered.unicodeScalars {
            if CharacterSet.whitespacesAndNewlines.contains(scalar) { continue }
            if CharacterSet.punctuationCharacters.contains(scalar) { continue }
            if CharacterSet.symbols.contains(scalar) { continue }
            if CharacterSet.controlCharacters.contains(scalar) { continue }
            scalars.append(scalar)
        }
        return String(scalars)
    }

    /// Compares two localized titles: trimmed exact match first, then normalized comparison.
    public static func titlesEqual(_ lhs: String, _ rhs: String) -> Bool {
        let a = lhs.trimmingCharacters(in: .whitespacesAndNewlines)
        let b = rhs.trimmingCharacters(in: .whitespacesAndNewlines)
        if a == b { return true }
        let na = normalize(a)
        let nb = normalize(b)
        return !na.isEmpty && na == nb
    }

    public static func scan(
        in roots: [any AXTreeNode],
        maxSheetNodes: Int = defaultMaxSheetNodes,
        localization: any PromptLocalizationProviding = EnglishPromptLocalization()
    ) -> PromptScanResult {
        var observedTitles: [String] = []
        var observedSet = Set<String>()
        var truncated = false

        func noteTitle(_ title: String) {
            if observedSet.insert(title).inserted {
                observedTitles.append(title)
            }
        }

        func inspect(sheet: any AXTreeNode) -> PromptScanResult? {
            let title = sheet.title.trimmingCharacters(in: .whitespacesAndNewlines)
            noteTitle(title)

            var collector = ButtonCollector(budget: maxSheetNodes)
            collector.walk(sheet)
            if collector.truncated { truncated = true }
            let buttons = collector.buttons

            // Primary: alert-dialog structure with heading/static text and the three AXPress buttons.
            let structural =
                collector.hasAlertDialogGroup && buttons.count == 3
                && (collector.hasHeading || collector.staticTextCount >= 1)

            // Only scan all installed locale.pak files when the sheet actually resembles a
            // remote-debugging alert (avoids loading ~50 paks for unrelated Print/Save sheets).
            let allowFullLocaleScan = structural || buttons.count == 3
            let localizationResult = localization.localization(
                forObservedTitle: title, allowFullScan: allowFullLocaleScan)
            let strings = localizationResult.strings
            let titleMatched = localizationResult.titleMatched

            guard structural || titleMatched else { return nil }

            let allowCandidates = [strings.allow, LocalizedPromptStrings.english.allow]
            let cancelCandidates = [strings.cancel, LocalizedPromptStrings.english.cancel]
            var allowButton = buttons.first { button in
                allowCandidates.contains { titlesEqual(button.title, $0) }
            }
            var cancelButton = buttons.first { button in
                cancelCandidates.contains { titlesEqual(button.title, $0) }
            }
            let allowByLocalizedStrings = allowButton != nil
            let cancelByLocalizedStrings = cancelButton != nil

            if allowButton == nil || cancelButton == nil, buttons.count == 3 {
                // Localized labels unknown or locale data unavailable: Chrome lays the
                // buttons out in a fixed AX order in every tested locale (including RTL):
                // [Turn off in settings, Cancel, Allow].
                if cancelButton == nil { cancelButton = buttons[1] }
                if allowButton == nil { allowButton = buttons[2] }
            }
            guard allowButton != nil || cancelButton != nil else { return nil }

            let matchKind: PromptMatchKind
            if localizationResult.source == "pak",
                allowByLocalizedStrings || cancelByLocalizedStrings || titleMatched
            {
                matchKind = .pak
            } else if titleMatched {
                matchKind = .title
            } else {
                matchKind = .structure
            }

            return PromptScanResult(
                prompt: LocatedPrompt(
                    sheet: sheet,
                    sheetTitle: title,
                    allowButton: allowButton?.node,
                    cancelButton: cancelButton?.node,
                    matchKind: matchKind,
                    locale: strings.locale,
                    allowButtonTitle: allowButton?.title,
                    cancelButtonTitle: cancelButton?.title),
                observedSheetTitles: observedTitles,
                truncated: truncated)
        }

        var firstScanError: AXError?
        for root in roots {
            // Check AXSheets first: when the sheet is found there, skip enumerating root.children
            // altogether (avoids per-child cross-process AX IPC on every window).
            let sheetsResult = root.readSheets()
            if firstScanError == nil, let err = sheetsResult.error {
                firstScanError = err
            }
            for sheet in sheetsResult.nodes {
                if let match = inspect(sheet: sheet) { return match }
            }
            let childrenResult = root.readChildren()
            if firstScanError == nil, let err = childrenResult.error {
                firstScanError = err
            }
            for child in childrenResult.nodes where child.role == sheetRole {
                if let match = inspect(sheet: child) { return match }
            }
        }
        return PromptScanResult(
            prompt: nil,
            observedSheetTitles: observedTitles,
            truncated: truncated,
            scanError: firstScanError)
    }

    public static func locatePrompt(
        in roots: [any AXTreeNode],
        maxSheetNodes: Int = defaultMaxSheetNodes,
        localization: any PromptLocalizationProviding = EnglishPromptLocalization()
    ) -> LocatedPrompt? {
        scan(in: roots, maxSheetNodes: maxSheetNodes, localization: localization).prompt
    }
}

/// Collects buttons and dialog structure markers inside one sheet subtree with a node budget.
private struct ButtonCollector {
    struct Button {
        let node: any AXTreeNode
        let title: String
    }

    let budget: Int
    var buttons: [Button] = []
    var hasAlertDialogGroup = false
    var hasHeading = false
    var staticTextCount = 0
    var truncated = false
    private var visited = 0

    init(budget: Int) {
        self.budget = budget
    }

    mutating func walk(_ node: any AXTreeNode) {
        if visited >= budget {
            truncated = true
            return
        }
        visited += 1
        let role = node.role
        let subrole = node.subrole
        if role == "AXButton" {
            let title = node.title.trimmingCharacters(in: .whitespacesAndNewlines)
            buttons.append(Button(node: node, title: title))
            return
        }
        if role == "AXHeading" {
            hasHeading = true
            return
        }
        if role == "AXStaticText" {
            staticTextCount += 1
            return
        }
        if role == PromptLocator.alertDialogSubrole || subrole == PromptLocator.alertDialogSubrole {
            hasAlertDialogGroup = true
        }
        // Never descend into web content, even if a page somehow sits inside a sheet.
        if role == "AXWebArea" { return }
        for child in node.children {
            if visited >= budget {
                truncated = true
                return
            }
            walk(child)
        }
    }
}
