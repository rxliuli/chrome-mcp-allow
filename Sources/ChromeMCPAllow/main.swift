import AppKit
import ChromeMCPAllowCore
import Foundation

// Diagnostic CLI used by the E2E harness to derive the expected identity rule with the same
// production code path the watcher uses. Does not start the UI or touch policy/log files.
if CommandLine.arguments.count >= 2, CommandLine.arguments[1] == "--identity" {
    exit(IdentityDump.run(arguments: Array(CommandLine.arguments.dropFirst(2))))
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
