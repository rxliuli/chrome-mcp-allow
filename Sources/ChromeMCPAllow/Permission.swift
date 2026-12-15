import AppKit
import ApplicationServices

enum Permission {
    static var hasAccessibility: Bool {
        AXIsProcessTrusted()
    }

    /// Shows the system Accessibility prompt.
    static func requestAccessibility() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
        _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
    }

    /// Prompts and opens System Settings directly to Privacy & Security → Accessibility.
    static func openAccessibilitySettings() {
        requestAccessibility()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
}
