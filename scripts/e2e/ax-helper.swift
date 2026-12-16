import ApplicationServices
import AppKit
import Foundation

func attr(_ el: AXUIElement, _ name: String) -> AnyObject? {
    var value: AnyObject?
    return AXUIElementCopyAttributeValue(el, name as CFString, &value) == .success ? value : nil
}

func str(_ el: AXUIElement, _ name: String) -> String {
    (attr(el, name) as? String) ?? ""
}

func children(_ el: AXUIElement) -> [AXUIElement] {
    (attr(el, kAXChildrenAttribute) as? [AXUIElement]) ?? []
}

func sheets(_ el: AXUIElement) -> [AXUIElement] {
    (attr(el, "AXSheets") as? [AXUIElement]) ?? []
}

func windows(_ el: AXUIElement) -> [AXUIElement] {
    (attr(el, kAXWindowsAttribute) as? [AXUIElement]) ?? []
}

func normalize(_ text: String) -> String {
    var scalars = String.UnicodeScalarView()
    for scalar in text.lowercased().unicodeScalars {
        if CharacterSet.whitespacesAndNewlines.contains(scalar) { continue }
        if CharacterSet.punctuationCharacters.contains(scalar) { continue }
        if CharacterSet.symbols.contains(scalar) { continue }
        scalars.append(scalar)
    }
    return String(scalars)
}

// Mirrors ChromeMCPAllowCore.PromptLocator's localized matching so the helper also works
// with a non-English Chrome UI. Only AXSheet direct children / AXSheets are inspected.
let titleNeedles = [
    "allowremotedebugging", "remotedebugging", "允许远程调试", "允許遠端偵錯", "允許遠端除錯",
    "リモートデバッグ", "원격디버깅", "débogageàdistance", "debugàdistance", "depuraciónremota",
    "depuraçãoremota", "debugremoto", "foutopsporingopafstand",
]
let allowTitles: Set<String> = [
    "allow", "允许", "允許", "許可", "허용", "zulassen", "autoriser", "permitir", "consenti",
    "toestaan", "разрешить",
]
let cancelTitles: Set<String> = [
    "cancel", "取消", "キャンセル", "취소", "abbrechen", "annuler", "cancelar", "annulla",
    "annuleren", "отмена",
]

/// Returns the Chrome AXSheet for the remote-debugging prompt and the Allow/Cancel buttons
/// inside that sheet. Only the window's AXSheets attribute and direct AXSheet children are
/// inspected (never web content), and ghost copies of the alert outside the sheet are ignored.
func findChromeSheet(
    in window: AXUIElement
) -> (sheet: AXUIElement, allow: AXUIElement?, cancel: AXUIElement?)? {
    var candidates: [AXUIElement] = sheets(window)
    for child in children(window) where str(child, kAXRoleAttribute) == "AXSheet" {
        candidates.append(child)
    }
    for sheet in candidates {
        var buttons: [AXUIElement] = []
        var hasDialogGroup = false
        var visited = 0
        func walk(_ element: AXUIElement, _ d: Int) {
            if d > 16 || visited >= 512 { return }
            visited += 1
            let role = str(element, kAXRoleAttribute)
            if role == "AXButton" {
                buttons.append(element)
                return
            }
            if str(element, kAXSubroleAttribute) == "AXApplicationAlertDialog" { hasDialogGroup = true }
            if role == "AXWebArea" { return }
            for child in children(element) { walk(child, d + 1) }
        }
        walk(sheet, 0)

        let title = str(sheet, kAXTitleAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedTitle = normalize(title)
        let titleMatched = titleNeedles.contains { normalizedTitle.contains($0) }
        var allow = buttons.first {
            allowTitles.contains(normalize(str($0, kAXTitleAttribute).trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        var cancel = buttons.first {
            cancelTitles.contains(normalize(str($0, kAXTitleAttribute).trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        guard titleMatched || (hasDialogGroup && buttons.count == 3) else { continue }
        if allow == nil || cancel == nil, buttons.count == 3 {
            if cancel == nil { cancel = buttons[1] }
            if allow == nil { allow = buttons[2] }
        }
        if allow != nil || cancel != nil { return (sheet, allow, cancel) }
    }
    return nil
}

func runningChromeApps() -> [NSRunningApplication] {
    let bundleIDs = [
        "com.google.Chrome",
        "com.google.Chrome.beta",
        "com.google.Chrome.dev",
        "com.google.Chrome.canary",
    ]
    return bundleIDs.flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0) }
}

func findChromePrompt() -> (sheet: AXUIElement, allow: AXUIElement?, cancel: AXUIElement?)? {
    for app in runningChromeApps() {
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        for window in windows(appElement) {
            if let found = findChromeSheet(in: window) { return found }
        }
    }
    return nil
}

// MARK: - Application alert buttons (ChromeMCPAllow NSAlert)

func findButton(in el: AXUIElement, title: String, depth: Int = 0) -> AXUIElement? {
    if depth > 16 { return nil }
    if str(el, kAXRoleAttribute) == "AXButton" {
        let buttonTitle = str(el, kAXTitleAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
        if buttonTitle == title { return el }
    }
    for child in children(el) {
        if let found = findButton(in: child, title: title, depth: depth + 1) { return found }
    }
    return nil
}

func appRootElements(pid: pid_t) -> [AXUIElement] {
    let appElement = AXUIElementCreateApplication(pid)
    var roots: [AXUIElement] = []
    roots.append(contentsOf: windows(appElement))
    roots.append(contentsOf: children(appElement))
    return roots
}

func findButtonInApp(pid: pid_t, title: String) -> AXUIElement? {
    for root in appRootElements(pid: pid) {
        if let found = findButton(in: root, title: title) { return found }
    }
    return nil
}

let alertButtonTitles = ["Allow Once", "Always Allow", "Deny"]

func presentAlertButtons(pid: pid_t) -> [String] {
    var present: [String] = []
    let roots = appRootElements(pid: pid)
    for root in roots {
        for title in alertButtonTitles where !present.contains(title) {
            if findButton(in: root, title: title) != nil {
                present.append(title)
            }
        }
    }
    return alertButtonTitles.filter { present.contains($0) }
}

// MARK: - CLI

let arguments = Array(CommandLine.arguments.dropFirst())
guard let command = arguments.first else {
    print("usage: ax-helper <trust|prompt-status|press-sheet|alert-status|press-alert> ...")
    exit(2)
}

switch command {
case "trust":
    let trusted = AXIsProcessTrusted()
    print(trusted ? "trusted" : "untrusted")
    exit(trusted ? 0 : 1)

case "prompt-status":
    print(findChromePrompt() != nil ? "prompt" : "none")
    exit(0)

case "press-sheet":
    guard arguments.count >= 2, arguments[1] == "Allow" || arguments[1] == "Cancel" else {
        print("usage: press-sheet <Allow|Cancel>")
        exit(2)
    }
    guard let prompt = findChromePrompt() else {
        print("not-found")
        exit(2)
    }
    let button = arguments[1] == "Allow" ? prompt.allow : prompt.cancel
    guard let button else {
        print("not-found")
        exit(2)
    }
    let error = AXUIElementPerformAction(button, kAXPressAction as CFString)
    print("pressed \(arguments[1]) err=\(error.rawValue)")
    exit(error == .success ? 0 : 1)

case "alert-status":
    guard arguments.count >= 2, let pid = pid_t(arguments[1]) else {
        print("usage: alert-status <pid>")
        exit(2)
    }
    let titles = presentAlertButtons(pid: pid)
    if titles.isEmpty {
        print("none")
        exit(0)
    }
    print("alert:" + titles.joined(separator: ","))
    exit(0)

case "press-alert":
    guard arguments.count >= 3, let pid = pid_t(arguments[1]) else {
        print("usage: press-alert <pid> <title>")
        exit(2)
    }
    guard let button = findButtonInApp(pid: pid, title: arguments[2]) else {
        print("not-found")
        exit(2)
    }
    let error = AXUIElementPerformAction(button, kAXPressAction as CFString)
    print("pressed \(arguments[2]) err=\(error.rawValue)")
    exit(error == .success ? 0 : 1)

default:
    print("unknown command: \(command)")
    exit(2)
}
