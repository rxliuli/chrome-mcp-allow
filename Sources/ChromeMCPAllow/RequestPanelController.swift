import AppKit
import ChromeMCPAllowCore
import Foundation

/// Non-blocking floating confirmation panel for unknown Chrome remote-debugging connections.
///
/// Design goals:
/// - Does NOT run `NSAlert.runModal()`, so the menu bar remains interactive while open.
/// - Orders front without aggressively stealing keyboard focus from whatever app the user is
///   typing in, eliminating accidental Enter-to-allow confirmations.
/// - Clearly highlights the initiating app, previews the exact rule "Always Allow" would save,
///   and shows the full ancestor chain inside a scrollable, selectable monospace box.
/// - Keeps standard `NSButton` titles (`Allow Once`, `Always Allow`, `Deny`) so Accessibility
///   automation and E2E tests interact with it reliably.
final class RequestPanelController: NSObject, NSWindowDelegate {
    private var panel: NSPanel?
    private var completion: ((Decision?) -> Void)?
    private var copyButton: NSButton?
    private var detailsForCopy: String = ""

    var isPresenting: Bool { panel != nil }

    func present(for request: UnknownRequest, completion: @escaping (Decision?) -> Void) {
        guard panel == nil else {
            completion(nil)
            return
        }
        self.completion = completion
        self.detailsForCopy = Self.plainTextDetails(for: request)

        let built = buildPanel(for: request)
        self.panel = built
        built.center()
        // Position slightly above screen center for better visual ergonomics.
        if let screen = built.screen ?? NSScreen.main {
            var frame = built.frame
            frame.origin.y = screen.visibleFrame.midY - frame.height * 0.35
            built.setFrame(frame, display: false)
        }
        built.orderFrontRegardless()
    }

    func dismissFromWatcher() {
        finish(with: nil)
    }

    // MARK: - NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        // Closing the panel via the red close button is treated as Deny.
        finish(with: .deny)
    }

    // MARK: - Actions

    @objc private func allowOnceClicked() {
        finish(with: .allowOnce)
    }

    @objc private func alwaysAllowClicked() {
        finish(with: .alwaysAllow)
    }

    @objc private func denyClicked() {
        finish(with: .deny)
    }

    @objc private func copyDetailsClicked() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(detailsForCopy, forType: .string)
        guard let button = copyButton else { return }
        button.title = "Copied"
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak button] in
            button?.title = "Copy Details"
        }
    }

    private func finish(with decision: Decision?) {
        guard let completion else { return }
        self.completion = nil
        let activePanel = panel
        panel = nil
        copyButton = nil
        activePanel?.delegate = nil
        activePanel?.orderOut(nil)
        completion(decision)
    }

    // MARK: - View construction

    private func buildPanel(for request: UnknownRequest) -> NSPanel {
        let width: CGFloat = 520
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: width, height: 390),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        panel.title = "Chrome MCP Allow"
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.delegate = self

        let root = NSView()
        root.translatesAutoresizingMaskIntoConstraints = false
        panel.contentView = root

        // 1. Header: icon + title + subtitle
        let iconView = NSImageView()
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.image = NSApp.applicationIconImage
            ?? NSImage(systemSymbolName: "checkmark.shield", accessibilityDescription: "Chrome MCP Allow")
        iconView.imageScaling = .scaleProportionallyUpOrDown

        let titleLabel = NSTextField(wrappingLabelWithString: Self.headline(for: request))
        titleLabel.font = .boldSystemFont(ofSize: 15)
        titleLabel.textColor = .labelColor

        let subtitleLabel = NSTextField(
            wrappingLabelWithString:
                "A local process connected to Google Chrome remote debugging (127.0.0.1:9222). Allow only if you recognize the initiating app."
        )
        subtitleLabel.font = .systemFont(ofSize: 12)
        subtitleLabel.textColor = .secondaryLabelColor

        let headerTextStack = NSStackView(views: [titleLabel, subtitleLabel])
        headerTextStack.orientation = .vertical
        headerTextStack.alignment = .leading
        headerTextStack.spacing = 4

        let headerStack = NSStackView(views: [iconView, headerTextStack])
        headerStack.orientation = .horizontal
        headerStack.alignment = .top
        headerStack.spacing = 12

        // 2. Summary box: Initiator + Rule preview
        let summaryBox = NSBox()
        summaryBox.boxType = .custom
        summaryBox.cornerRadius = 8
        summaryBox.borderWidth = 1
        summaryBox.borderColor = .separatorColor
        summaryBox.fillColor = .controlBackgroundColor
        summaryBox.contentViewMargins = NSSize(width: 12, height: 10)

        let summaryStack = NSStackView()
        summaryStack.orientation = .vertical
        summaryStack.alignment = .leading
        summaryStack.spacing = 6
        summaryStack.translatesAutoresizingMaskIntoConstraints = false

        let (initiatorText, rulePreviewText) = Self.summaryLines(for: request)
        summaryStack.addArrangedSubview(makeKeyValueRow(label: "Initiator", value: initiatorText, boldValue: true))
        summaryStack.addArrangedSubview(makeKeyValueRow(label: "Always Allow saves", value: rulePreviewText, boldValue: false))

        let summaryContent = NSView()
        summaryContent.addSubview(summaryStack)
        NSLayoutConstraint.activate([
            summaryStack.topAnchor.constraint(equalTo: summaryContent.topAnchor),
            summaryStack.leadingAnchor.constraint(equalTo: summaryContent.leadingAnchor),
            summaryStack.trailingAnchor.constraint(equalTo: summaryContent.trailingAnchor),
            summaryStack.bottomAnchor.constraint(equalTo: summaryContent.bottomAnchor),
        ])
        summaryBox.contentView = summaryContent

        // 3. Chain header + Copy button
        let chainHeaderLabel = NSTextField(labelWithString: "Process Ancestor Chain")
        chainHeaderLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        chainHeaderLabel.textColor = .secondaryLabelColor

        let copyBtn = NSButton(title: "Copy Details", target: self, action: #selector(copyDetailsClicked))
        copyBtn.bezelStyle = .inline
        copyBtn.controlSize = .small
        copyBtn.font = .systemFont(ofSize: 11)
        self.copyButton = copyBtn

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let chainHeaderStack = NSStackView(views: [chainHeaderLabel, spacer, copyBtn])
        chainHeaderStack.orientation = .horizontal
        chainHeaderStack.alignment = .centerY

        // 4. Scrollable selectable monospace ancestor chain
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.borderType = .bezelBorder
        scrollView.autohidesScrollers = true
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        let textView = NSTextView()
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = true
        textView.backgroundColor = .textBackgroundColor
        textView.textContainerInset = NSSize(width: 6, height: 6)
        textView.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        textView.textColor = .labelColor
        textView.string = Self.chainText(for: request)
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        scrollView.documentView = textView

        // 5. Action buttons (exact titles preserved for Accessibility & E2E compatibility)
        let denyButton = NSButton(title: "Deny", target: self, action: #selector(denyClicked))
        denyButton.bezelStyle = .rounded
        denyButton.keyEquivalent = "\u{1b}"  // Escape safely dismisses/denies.

        let alwaysAllowButton = NSButton(title: "Always Allow", target: self, action: #selector(alwaysAllowClicked))
        alwaysAllowButton.bezelStyle = .rounded

        let allowOnceButton = NSButton(title: "Allow Once", target: self, action: #selector(allowOnceClicked))
        allowOnceButton.bezelStyle = .rounded
        allowOnceButton.contentTintColor = .controlAccentColor

        let buttonSpacer = NSView()
        buttonSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let buttonStack = NSStackView(views: [denyButton, buttonSpacer, alwaysAllowButton, allowOnceButton])
        buttonStack.orientation = .horizontal
        buttonStack.alignment = .centerY
        buttonStack.spacing = 8

        // Combine all sections into main vertical stack
        let mainStack = NSStackView(views: [
            headerStack,
            summaryBox,
            chainHeaderStack,
            scrollView,
            buttonStack,
        ])
        mainStack.orientation = .vertical
        mainStack.alignment = .leading
        mainStack.spacing = 12
        mainStack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(mainStack)

        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 44),
            iconView.heightAnchor.constraint(equalToConstant: 44),

            mainStack.topAnchor.constraint(equalTo: root.topAnchor, constant: 18),
            mainStack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            mainStack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            mainStack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),

            headerStack.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            summaryBox.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            chainHeaderStack.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            scrollView.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            scrollView.heightAnchor.constraint(equalToConstant: 140),
            buttonStack.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
        ])

        panel.layoutIfNeeded()
        let fittingHeight = mainStack.fittingSize.height + 34
        panel.setContentSize(NSSize(width: width, height: max(360, fittingHeight)))
        return panel
    }

    private func makeKeyValueRow(label: String, value: String, boldValue: Bool) -> NSStackView {
        let keyLabel = NSTextField(labelWithString: "\(label):")
        keyLabel.font = .systemFont(ofSize: 12, weight: .medium)
        keyLabel.textColor = .secondaryLabelColor
        keyLabel.setContentHuggingPriority(.required, for: .horizontal)
        keyLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        let valueLabel = NSTextField(wrappingLabelWithString: value)
        valueLabel.font = boldValue ? .systemFont(ofSize: 12, weight: .semibold) : .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        valueLabel.textColor = .labelColor
        valueLabel.isSelectable = true

        let row = NSStackView(views: [keyLabel, valueLabel])
        row.orientation = .horizontal
        row.alignment = .firstBaseline
        row.spacing = 6
        return row
    }

    // MARK: - Formatting helpers

    private static func headline(for request: UnknownRequest) -> String {
        let unknown = request.requesters.filter { $0.matchedRule == nil }
        let targets = unknown.isEmpty ? request.requesters : unknown
        if targets.count == 1, let first = targets.first {
            if let initiator = first.identity.initiatorValue {
                let shortName = initiator.hasPrefix("/") ? (initiator as NSString).lastPathComponent : initiator
                return "Allow “\(shortName)” to debug Google Chrome?"
            }
            return "Allow unknown process (PID \(first.pid)) to debug Google Chrome?"
        }
        return "Allow \(targets.count) processes to debug Google Chrome?"
    }

    private static func summaryLines(for request: UnknownRequest) -> (initiator: String, rulePreview: String) {
        let unknown = request.requesters.filter { $0.matchedRule == nil }
        let targets = unknown.isEmpty ? request.requesters : unknown
        let initiators = targets.map { requester -> String in
            if let value = requester.identity.initiatorValue {
                return abbreviateHomePath(value)
            }
            return "None identified (runtime-only chain)"
        }
        let rules = targets.compactMap { requester -> String? in
            guard let rule = ProcessIdentity.defaultRule(for: requester.chain) else { return nil }
            switch rule.kind {
            case .executablePath:
                return "executablePath · \(abbreviateHomePath(rule.value))"
            case .processTitle:
                return "processTitle · \(rule.value)"
            case .chainSignature:
                return "chainSignature · \(rule.value.prefix(16))…"
            }
        }
        return (
            initiators.joined(separator: ", "),
            rules.isEmpty ? "None (unresolvable chain)" : rules.joined(separator: "; ")
        )
    }

    private static func chainText(for request: UnknownRequest) -> String {
        var lines: [String] = []
        for (idx, requester) in request.requesters.enumerated() {
            if idx > 0 { lines.append("") }
            if let rule = requester.matchedRule {
                lines.append("PID \(requester.pid) — matches saved rule \(rule.key)")
            } else {
                lines.append("PID \(requester.pid) — no matching allow rule")
            }
            for node in requester.chain {
                let name = ProcessIdentity.displayName(of: node)
                let titleSuffix: String
                if node.processTitle.isEmpty || node.processTitle.hasPrefix("/") || node.processTitle == name {
                    titleSuffix = ""
                } else {
                    titleSuffix = " (\(node.processTitle))"
                }
                let exe = node.executablePath.isEmpty ? "(unknown executable)" : abbreviateHomePath(node.executablePath)
                lines.append("  • \(name)\(titleSuffix) — \(exe) [pid \(node.pid)]")
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func plainTextDetails(for request: UnknownRequest) -> String {
        let (initiator, rulePreview) = summaryLines(for: request)
        return """
        \(headline(for: request))
        Initiator: \(initiator)
        Always Allow saves: \(rulePreview)

        \(chainText(for: request))
        """
    }

    static func abbreviateHomePath(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        guard !home.isEmpty, path.hasPrefix(home + "/") else { return path }
        return "~" + path.dropFirst(home.count)
    }
}
