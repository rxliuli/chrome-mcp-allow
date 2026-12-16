import AppKit
import ChromeMCPAllowCore
import Foundation

/// Non-blocking floating confirmation panel for unknown Chrome remote-debugging connections.
///
/// Design goals:
/// - Does NOT run `NSAlert.runModal()`, so the menu bar remains interactive while open.
/// - Clear visual hierarchy following macOS HIG: accent-colored primary action (`Always Allow`),
///   neutral secondary action (`Allow Once`), and neutral `Deny` on the far left (bound to Escape).
/// - Does NOT bind Return to either Allow button so accidental keystrokes while typing cannot
///   unintentionally approve a connection.
/// - Clearly highlights the initiating app, previews the exact rule "Always Allow" would save,
///   and shows the full ancestor chain inside a rounded, scrollable, selectable monospace card.
/// - Keeps exact standard `NSButton` titles (`Allow Once`, `Always Allow`, `Deny`) so
///   Accessibility automation and E2E tests interact with it reliably.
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
        NSApp.activate(ignoringOtherApps: true)
        built.makeKeyAndOrderFront(nil)
    }

    func dismissFromWatcher() {
        finish(with: nil)
    }

    // MARK: - NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        // Closing the panel via the close button is treated as Deny.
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
        button.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: "Copied")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak button] in
            button?.title = "Copy Details"
            button?.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: "Copy Details")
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
        let width: CGFloat = 540
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: width, height: 420),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.title = "Chrome MCP Allow"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
        panel.standardWindowButton(.zoomButton)?.isHidden = true
        panel.isMovableByWindowBackground = true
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
        titleLabel.font = .systemFont(ofSize: 15, weight: .bold)
        titleLabel.textColor = .labelColor

        let subtitleLabel = NSTextField(wrappingLabelWithString: Self.subtitle(for: request))
        subtitleLabel.font = .systemFont(ofSize: 12)
        subtitleLabel.textColor = .secondaryLabelColor

        let headerTextStack = NSStackView(views: [titleLabel, subtitleLabel])
        headerTextStack.orientation = .vertical
        headerTextStack.alignment = .leading
        headerTextStack.spacing = 4

        let headerStack = NSStackView(views: [iconView, headerTextStack])
        headerStack.orientation = .horizontal
        headerStack.alignment = .top
        headerStack.spacing = 14

        // 2. Summary card: Initiator + Rule preview (two-column aligned)
        let summaryBox = makeCardBox(fillColor: .controlBackgroundColor, padding: NSSize(width: 14, height: 11))
        let (initiatorText, rulePreviewText) = Self.summaryLines(for: request)

        let summaryStack = NSStackView(views: [
            makeAlignedRow(label: "Initiator", value: initiatorText, boldValue: true),
            makeAlignedRow(label: "Always Allow saves", value: rulePreviewText, boldValue: false),
        ])
        summaryStack.orientation = .vertical
        summaryStack.alignment = .leading
        summaryStack.spacing = 7
        summaryStack.translatesAutoresizingMaskIntoConstraints = false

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
        chainHeaderLabel.font = .systemFont(ofSize: 11.5, weight: .semibold)
        chainHeaderLabel.textColor = .secondaryLabelColor

        let copyBtn = NSButton(title: "Copy Details", target: self, action: #selector(copyDetailsClicked))
        copyBtn.bezelStyle = .accessoryBarAction
        copyBtn.controlSize = .small
        copyBtn.font = .systemFont(ofSize: 11, weight: .medium)
        copyBtn.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: "Copy Details")
        copyBtn.imagePosition = .imageLeading
        copyBtn.contentTintColor = .secondaryLabelColor
        self.copyButton = copyBtn

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let chainHeaderStack = NSStackView(views: [chainHeaderLabel, spacer, copyBtn])
        chainHeaderStack.orientation = .horizontal
        chainHeaderStack.alignment = .centerY

        // 4. Rounded scrollable selectable monospace ancestor chain card
        let chainCard = makeCardBox(fillColor: .textBackgroundColor, padding: NSSize(width: 2, height: 2))

        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        scrollView.autohidesScrollers = true
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        let textView = NSTextView()
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 10, height: 9)
        textView.textStorage?.setAttributedString(Self.attributedChainText(for: request))
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        scrollView.documentView = textView

        let chainContent = NSView()
        chainContent.addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: chainContent.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: chainContent.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: chainContent.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: chainContent.bottomAnchor),
        ])
        chainCard.contentView = chainContent

        // 5. Action buttons (exact titles preserved for Accessibility & E2E compatibility)
        let denyButton = NSButton(title: "Deny", target: self, action: #selector(denyClicked))
        denyButton.bezelStyle = .rounded
        denyButton.controlSize = .large
        denyButton.keyEquivalent = "\u{1b}"  // Escape safely dismisses/denies.

        let allowOnceButton = NSButton(title: "Allow Once", target: self, action: #selector(allowOnceClicked))
        allowOnceButton.bezelStyle = .rounded
        allowOnceButton.controlSize = .large

        let alwaysAllowButton = NSButton(title: "Always Allow", target: self, action: #selector(alwaysAllowClicked))
        alwaysAllowButton.bezelStyle = .rounded
        alwaysAllowButton.controlSize = .large
        alwaysAllowButton.bezelColor = .controlAccentColor
        alwaysAllowButton.attributedTitle = NSAttributedString(
            string: "Always Allow",
            attributes: [
                .font: NSFont.systemFont(ofSize: 13, weight: .medium),
                .foregroundColor: NSColor.white,
            ]
        )

        let buttonSpacer = NSView()
        buttonSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let buttonStack = NSStackView(views: [denyButton, buttonSpacer, allowOnceButton, alwaysAllowButton])
        buttonStack.orientation = .horizontal
        buttonStack.alignment = .centerY
        buttonStack.spacing = 10

        // Combine all sections into main vertical stack
        let mainStack = NSStackView(views: [
            headerStack,
            summaryBox,
            chainHeaderStack,
            chainCard,
            buttonStack,
        ])
        mainStack.orientation = .vertical
        mainStack.alignment = .leading
        mainStack.spacing = 12
        mainStack.setCustomSpacing(16, after: chainCard)
        mainStack.setCustomSpacing(6, after: chainHeaderStack)
        mainStack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(mainStack)

        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 48),
            iconView.heightAnchor.constraint(equalToConstant: 48),

            mainStack.topAnchor.constraint(equalTo: root.topAnchor, constant: 34),
            mainStack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 22),
            mainStack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -22),
            mainStack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -18),

            headerStack.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            summaryBox.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            chainHeaderStack.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            chainCard.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            chainCard.heightAnchor.constraint(equalToConstant: 158),
            buttonStack.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
        ])

        panel.layoutIfNeeded()
        let fittingHeight = mainStack.fittingSize.height + 52
        panel.setContentSize(NSSize(width: width, height: max(400, fittingHeight)))
        return panel
    }

    private func makeCardBox(fillColor: NSColor, padding: NSSize) -> NSBox {
        let box = NSBox()
        box.boxType = .custom
        box.cornerRadius = 9
        box.borderWidth = 1
        box.borderColor = .separatorColor
        box.fillColor = fillColor
        box.contentViewMargins = padding
        return box
    }

    private func makeAlignedRow(label: String, value: String, boldValue: Bool) -> NSStackView {
        let keyLabel = NSTextField(labelWithString: "\(label)")
        keyLabel.font = .systemFont(ofSize: 12, weight: .medium)
        keyLabel.textColor = .secondaryLabelColor
        keyLabel.translatesAutoresizingMaskIntoConstraints = false
        keyLabel.widthAnchor.constraint(equalToConstant: 122).isActive = true

        let valueLabel = NSTextField(wrappingLabelWithString: value)
        valueLabel.font =
            boldValue
            ? .systemFont(ofSize: 12.5, weight: .semibold)
            : .monospacedSystemFont(ofSize: 11.5, weight: .medium)
        valueLabel.textColor = .labelColor
        valueLabel.isSelectable = true

        let row = NSStackView(views: [keyLabel, valueLabel])
        row.orientation = .horizontal
        row.alignment = .firstBaseline
        row.spacing = 8
        return row
    }

    // MARK: - Formatting helpers

    private static func headline(for request: UnknownRequest) -> String {
        let browserName = request.prompt.chromeDisplayName
        let unknown = request.requesters.filter { $0.matchedRule == nil }
        let targets = unknown.isEmpty ? request.requesters : unknown
        if targets.count == 1, let first = targets.first {
            if let initiator = first.identity.initiatorValue {
                let shortName = initiator.hasPrefix("/") ? (initiator as NSString).lastPathComponent : initiator
                return "Allow “\(shortName)” to debug \(browserName)?"
            }
            return "Allow unknown process (PID \(first.pid)) to debug \(browserName)?"
        }
        return "Allow \(targets.count) processes to debug \(browserName)?"
    }

    private static func subtitle(for request: UnknownRequest) -> String {
        let browserName = request.prompt.chromeDisplayName
        if let port = request.debugPort {
            return "A local process connected to \(browserName) remote debugging (127.0.0.1:\(port)). Allow only if you recognize the initiating app."
        }
        return "A local process connected to \(browserName) remote debugging. Allow only if you recognize the initiating app."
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

    private static func attributedChainText(for request: UnknownRequest) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let monoRegular = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        let monoBold = NSFont.monospacedSystemFont(ofSize: 11, weight: .semibold)
        let headerFont = NSFont.systemFont(ofSize: 11, weight: .semibold)

        let itemParagraph = NSMutableParagraphStyle()
        itemParagraph.lineSpacing = 2.5
        itemParagraph.paragraphSpacing = 3
        itemParagraph.headIndent = 14

        let headerParagraph = NSMutableParagraphStyle()
        headerParagraph.paragraphSpacing = 4

        for (idx, requester) in request.requesters.enumerated() {
            if idx > 0 {
                result.append(NSAttributedString(string: "\n"))
            }
            let headerText: String
            if let rule = requester.matchedRule {
                headerText = "PID \(requester.pid) · matches saved rule \(rule.key)\n"
            } else {
                headerText = "PID \(requester.pid) · no matching allow rule\n"
            }
            result.append(
                NSAttributedString(
                    string: headerText,
                    attributes: [
                        .font: headerFont,
                        .foregroundColor: NSColor.secondaryLabelColor,
                        .paragraphStyle: headerParagraph,
                    ]
                )
            )
            for node in requester.chain {
                let name = ProcessIdentity.displayName(of: node)
                let titleSuffix: String
                if node.processTitle.isEmpty || node.processTitle.hasPrefix("/") || node.processTitle == name {
                    titleSuffix = ""
                } else {
                    titleSuffix = " (\(node.processTitle))"
                }
                let exe = node.executablePath.isEmpty ? "(unknown executable)" : abbreviateHomePath(node.executablePath)
                let isInitiator = requester.identity.initiator?.pid == node.pid

                result.append(
                    NSAttributedString(
                        string: isInitiator ? "▸ " : "• ",
                        attributes: [
                            .font: monoBold,
                            .foregroundColor: isInitiator ? NSColor.controlAccentColor : NSColor.tertiaryLabelColor,
                            .paragraphStyle: itemParagraph,
                        ]
                    )
                )
                result.append(
                    NSAttributedString(
                        string: "\(name)\(titleSuffix)",
                        attributes: [
                            .font: isInitiator ? monoBold : monoRegular,
                            .foregroundColor: isInitiator ? NSColor.controlAccentColor : NSColor.labelColor,
                            .paragraphStyle: itemParagraph,
                        ]
                    )
                )
                result.append(
                    NSAttributedString(
                        string: "  \(exe) [\(node.pid)]\n",
                        attributes: [
                            .font: monoRegular,
                            .foregroundColor: NSColor.secondaryLabelColor,
                            .paragraphStyle: itemParagraph,
                        ]
                    )
                )
            }
        }
        return result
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
        let targetLine: String
        if let port = request.debugPort {
            targetLine = "\(request.prompt.chromeDisplayName) (127.0.0.1:\(port))"
        } else {
            targetLine = request.prompt.chromeDisplayName
        }
        return """
        \(headline(for: request))
        Browser: \(targetLine)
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
