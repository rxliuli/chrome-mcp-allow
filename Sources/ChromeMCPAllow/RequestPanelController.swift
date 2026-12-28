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
/// - Pre-selects the auto-detected initiator while allowing the user to click any eligible process
///   in the ancestor chain to override which process rule `Always Allow` persists.
/// - Keeps exact standard `NSButton` titles (`Allow Once`, `Always Allow`, `Deny`) so
///   Accessibility automation and E2E tests interact with it reliably.
final class RequestPanelController: NSObject, NSWindowDelegate {
    private static let panelWidth: CGFloat = 540

    private var panel: NSPanel?
    private var completion: ((DecisionResponse?) -> Void)?
    private var selectionState: RequestSelectionState?

    private var mainStack: NSStackView?
    private var titleLabel: NSTextField?
    private var initiatorValueLabel: NSTextField?
    private var rulePreviewValueLabel: NSTextField?
    private var broadWarningView: BroadRuleWarningView?
    private var copyButton: NSButton?
    private var alwaysAllowButton: NSButton?
    private var rowViews: [ProcessChainRowView] = []

    var isPresenting: Bool { panel != nil }

    func present(for request: UnknownRequest, completion: @escaping (DecisionResponse?) -> Void) {
        guard panel == nil else {
            completion(nil)
            return
        }
        self.completion = completion
        let state = RequestSelectionState(request: request)
        self.selectionState = state

        let built = buildPanel(for: state)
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

    func windowDidBecomeKey(_ notification: Notification) {
        updateAlwaysAllowTitleColor(isKey: true)
    }

    func windowDidResignKey(_ notification: Notification) {
        updateAlwaysAllowTitleColor(isKey: false)
    }

    private func updateAlwaysAllowTitleColor(isKey: Bool) {
        guard let button = alwaysAllowButton else { return }
        button.attributedTitle = NSAttributedString(
            string: "Always Allow",
            attributes: [
                .font: NSFont.systemFont(ofSize: 13, weight: .medium),
                .foregroundColor: isKey ? NSColor.white : NSColor.labelColor,
            ]
        )
    }

    // MARK: - Actions

    @objc private func allowOnceClicked() {
        finish(with: .allowOnce)
    }

    @objc private func alwaysAllowClicked() {
        let rules = selectionState?.selectedRules()
        finish(with: .alwaysAllow(rules: rules))
    }

    @objc private func denyClicked() {
        finish(with: .deny)
    }

    @objc private func copyDetailsClicked() {
        guard let selectionState else { return }
        let details = selectionState.plainTextDetails(abbreviatePath: Self.abbreviateHomePath)
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(details, forType: .string)
        guard let button = copyButton else { return }
        button.title = "Copied"
        button.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: "Copied")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak button] in
            button?.title = "Copy Details"
            button?.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: "Copy Details")
        }
    }

    private func handleRowSelected(requesterIndex: Int, nodeIndex: Int) {
        guard var state = selectionState else { return }
        guard state.select(requesterIndex: requesterIndex, nodeIndex: nodeIndex) else { return }
        selectionState = state
        applySelectionState(state, resizePanel: true)
    }

    private func finish(with response: DecisionResponse?) {
        guard let completion else { return }
        self.completion = nil
        let activePanel = panel
        panel = nil
        selectionState = nil
        mainStack = nil
        titleLabel = nil
        initiatorValueLabel = nil
        rulePreviewValueLabel = nil
        broadWarningView = nil
        copyButton = nil
        alwaysAllowButton = nil
        rowViews.removeAll()
        activePanel?.delegate = nil
        activePanel?.orderOut(nil)
        completion(response)
    }

    // MARK: - View construction

    func buildPanel(for state: RequestSelectionState) -> NSPanel {
        let width = Self.panelWidth
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: width, height: 460),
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

        let titleLabel = NSTextField(wrappingLabelWithString: state.headline())
        titleLabel.font = .systemFont(ofSize: 15, weight: .bold)
        titleLabel.textColor = .labelColor
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        self.titleLabel = titleLabel

        let subtitleLabel = NSTextField(wrappingLabelWithString: state.subtitle())
        subtitleLabel.font = .systemFont(ofSize: 12)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let headerTextStack = NSStackView(views: [titleLabel, subtitleLabel])
        headerTextStack.orientation = .vertical
        headerTextStack.alignment = .leading
        headerTextStack.spacing = 4

        let headerStack = NSStackView(views: [iconView, headerTextStack])
        headerStack.orientation = .horizontal
        headerStack.alignment = .top
        headerStack.spacing = 14

        // 2. Summary card: Initiator + Always Allow saves + optional inline broad-rule warning
        let summaryBox = makeCardBox(fillColor: .controlBackgroundColor, padding: NSSize(width: 14, height: 11))
        let (initiatorText, rulePreviewText) = state.summaryLines(abbreviatePath: Self.abbreviateHomePath)

        let (initiatorRow, initiatorValue) = makeAlignedRow(
            label: "Initiator", value: initiatorText, boldValue: true)
        self.initiatorValueLabel = initiatorValue

        let (ruleRow, ruleValue) = makeAlignedRow(
            label: "Always Allow saves", value: rulePreviewText, boldValue: false)
        self.rulePreviewValueLabel = ruleValue

        let warningView = BroadRuleWarningView()
        warningView.isHidden = true
        self.broadWarningView = warningView

        let summaryStack = NSStackView(views: [initiatorRow, ruleRow, warningView])
        summaryStack.orientation = .vertical
        summaryStack.alignment = .leading
        summaryStack.spacing = 7
        summaryStack.setCustomSpacing(9, after: ruleRow)
        summaryStack.translatesAutoresizingMaskIntoConstraints = false

        let summaryContent = NSView()
        summaryContent.addSubview(summaryStack)
        NSLayoutConstraint.activate([
            summaryStack.topAnchor.constraint(equalTo: summaryContent.topAnchor),
            summaryStack.leadingAnchor.constraint(equalTo: summaryContent.leadingAnchor),
            summaryStack.trailingAnchor.constraint(equalTo: summaryContent.trailingAnchor),
            summaryStack.bottomAnchor.constraint(equalTo: summaryContent.bottomAnchor),
            initiatorRow.widthAnchor.constraint(equalTo: summaryStack.widthAnchor),
            ruleRow.widthAnchor.constraint(equalTo: summaryStack.widthAnchor),
            warningView.widthAnchor.constraint(equalTo: summaryStack.widthAnchor),
        ])
        summaryBox.contentView = summaryContent

        // 3. Chain header + hint + Copy button
        let chainHeaderLabel = NSTextField(labelWithString: "Process Ancestor Chain")
        chainHeaderLabel.font = .systemFont(ofSize: 11.5, weight: .semibold)
        chainHeaderLabel.textColor = .secondaryLabelColor

        let chainHintLabel = NSTextField(labelWithString: "Click a process to choose rule")
        chainHintLabel.font = .systemFont(ofSize: 11)
        chainHintLabel.textColor = .tertiaryLabelColor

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
        let chainHeaderStack = NSStackView(views: [chainHeaderLabel, chainHintLabel, spacer, copyBtn])
        chainHeaderStack.orientation = .horizontal
        chainHeaderStack.alignment = .centerY
        chainHeaderStack.spacing = 8

        // 4. Rounded scrollable interactive ancestor chain list
        let chainCard = makeCardBox(fillColor: .textBackgroundColor, padding: NSSize(width: 2, height: 2))

        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        scrollView.autohidesScrollers = true
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        let docView = FlippedDocumentView()
        docView.translatesAutoresizingMaskIntoConstraints = false

        let listStack = NSStackView()
        listStack.orientation = .vertical
        listStack.alignment = .leading
        listStack.spacing = 3
        listStack.translatesAutoresizingMaskIntoConstraints = false
        docView.addSubview(listStack)

        rowViews.removeAll()
        for (reqIdx, requester) in state.request.requesters.enumerated() {
            if reqIdx > 0 {
                let divider = NSBox()
                divider.boxType = .separator
                listStack.addArrangedSubview(divider)
                divider.widthAnchor.constraint(equalTo: listStack.widthAnchor).isActive = true
            }

            let headerText: String
            if let rule = requester.matchedRule {
                headerText = "PID \(requester.pid) · matches saved rule \(rule.key)"
            } else {
                headerText = "PID \(requester.pid) · no matching allow rule"
            }
            let sectionHeader = NSTextField(labelWithString: headerText)
            sectionHeader.font = .systemFont(ofSize: 11, weight: .semibold)
            sectionHeader.textColor = .secondaryLabelColor
            sectionHeader.lineBreakMode = .byTruncatingMiddle

            let headerContainer = NSView()
            headerContainer.translatesAutoresizingMaskIntoConstraints = false
            sectionHeader.translatesAutoresizingMaskIntoConstraints = false
            headerContainer.addSubview(sectionHeader)
            NSLayoutConstraint.activate([
                sectionHeader.topAnchor.constraint(equalTo: headerContainer.topAnchor, constant: reqIdx > 0 ? 4 : 2),
                sectionHeader.bottomAnchor.constraint(equalTo: headerContainer.bottomAnchor, constant: -2),
                sectionHeader.leadingAnchor.constraint(equalTo: headerContainer.leadingAnchor, constant: 6),
                sectionHeader.trailingAnchor.constraint(equalTo: headerContainer.trailingAnchor, constant: -6),
            ])
            listStack.addArrangedSubview(headerContainer)
            headerContainer.widthAnchor.constraint(equalTo: listStack.widthAnchor).isActive = true

            for (nodeIdx, node) in requester.chain.enumerated() {
                let selectable = state.canSelect(requesterIndex: reqIdx, nodeIndex: nodeIdx)
                let isLaunchd = ProcessIdentity.isLaunchd(node)
                let isGeneric = !isLaunchd && ProcessIdentity.isGenericProcess(node)
                let isDefault = state.defaultNodeIndex(forRequesterAt: reqIdx) == nodeIdx
                let isSelected = state.selectedNodeIndex(forRequesterAt: reqIdx) == nodeIdx

                let rowView = ProcessChainRowView(
                    requesterIndex: reqIdx,
                    nodeIndex: nodeIdx,
                    node: node,
                    abbreviatedPath: node.executablePath.isEmpty
                        ? "(unknown executable)" : Self.abbreviateHomePath(node.executablePath),
                    isSelectable: selectable,
                    isLaunchd: isLaunchd,
                    isGeneric: isGeneric,
                    isDefault: isDefault,
                    isSelected: isSelected
                ) { [weak self] rIdx, nIdx in
                    self?.handleRowSelected(requesterIndex: rIdx, nodeIndex: nIdx)
                }
                rowViews.append(rowView)
                listStack.addArrangedSubview(rowView)
                rowView.widthAnchor.constraint(equalTo: listStack.widthAnchor).isActive = true
            }
        }

        scrollView.documentView = docView

        let chainContent = NSView()
        chainContent.addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: chainContent.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: chainContent.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: chainContent.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: chainContent.bottomAnchor),

            docView.topAnchor.constraint(equalTo: scrollView.contentView.topAnchor),
            docView.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor),
            docView.trailingAnchor.constraint(equalTo: scrollView.contentView.trailingAnchor),

            listStack.topAnchor.constraint(equalTo: docView.topAnchor, constant: 6),
            listStack.bottomAnchor.constraint(equalTo: docView.bottomAnchor, constant: -6),
            listStack.leadingAnchor.constraint(equalTo: docView.leadingAnchor, constant: 6),
            listStack.trailingAnchor.constraint(equalTo: docView.trailingAnchor, constant: -6),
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
        self.alwaysAllowButton = alwaysAllowButton
        updateAlwaysAllowTitleColor(isKey: panel.isKeyWindow)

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
        self.mainStack = mainStack
        root.addSubview(mainStack)

        let chainHeightConstraint = chainCard.heightAnchor.constraint(equalToConstant: 180)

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
            chainHeightConstraint,
            buttonStack.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
        ])

        self.panel = panel
        applySelectionState(state, resizePanel: false)
        panel.layoutIfNeeded()
        docView.layoutSubtreeIfNeeded()
        // Size chain card from actual laid-out content so typical 4–5 node chains (including
        // wrapped paths and launchd) fit without half-clipping, while longer chains scroll cleanly.
        let contentHeight = ceil(docView.fittingSize.height + 8)
        chainHeightConstraint.constant = min(max(contentHeight, 150), 276)
        panel.layoutIfNeeded()
        updatePanelHeight(keepTopEdge: false)

        // Ensure the list starts at top, or reveals the pre-selected row if it is below the fold.
        docView.layoutSubtreeIfNeeded()
        docView.scroll(.zero)
        if let firstSelected = rowViews.first(where: { $0.isSelected }) {
            firstSelected.scrollToVisible(firstSelected.bounds)
        }
        return panel
    }

    private func applySelectionState(_ state: RequestSelectionState, resizePanel: Bool) {
        titleLabel?.stringValue = state.headline()
        let (initiatorText, rulePreviewText) = state.summaryLines(abbreviatePath: Self.abbreviateHomePath)
        initiatorValueLabel?.stringValue = initiatorText
        rulePreviewValueLabel?.stringValue = rulePreviewText

        if let warning = state.broadRuleWarning() {
            broadWarningView?.message = warning
            broadWarningView?.isHidden = false
        } else {
            broadWarningView?.isHidden = true
        }

        for row in rowViews {
            let selected = state.selectedNodeIndex(forRequesterAt: row.requesterIndex) == row.nodeIndex
            row.setSelected(selected)
        }

        if resizePanel {
            updatePanelHeight(keepTopEdge: true)
        }
    }

    private func updatePanelHeight(keepTopEdge: Bool) {
        guard let panel, let mainStack else { return }
        panel.contentView?.layoutSubtreeIfNeeded()
        let targetHeight = max(400, ceil(mainStack.fittingSize.height + 52))
        let currentHeight = panel.contentLayoutRect.height
        guard abs(targetHeight - currentHeight) > 0.5 else { return }
        if keepTopEdge {
            let oldFrame = panel.frame
            let newFrameSize = panel.frameRect(
                forContentRect: NSRect(x: 0, y: 0, width: Self.panelWidth, height: targetHeight)
            ).size
            let newFrame = NSRect(
                x: oldFrame.origin.x,
                y: oldFrame.maxY - newFrameSize.height,
                width: newFrameSize.width,
                height: newFrameSize.height
            )
            panel.setFrame(newFrame, display: true, animate: false)
        } else {
            panel.setContentSize(NSSize(width: Self.panelWidth, height: targetHeight))
        }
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

    private func makeAlignedRow(
        label: String,
        value: String,
        boldValue: Bool
    ) -> (row: NSStackView, valueLabel: NSTextField) {
        let keyLabel = NSTextField(labelWithString: label)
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
        valueLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let row = NSStackView(views: [keyLabel, valueLabel])
        row.orientation = .horizontal
        row.alignment = .firstBaseline
        row.spacing = 8
        return (row, valueLabel)
    }

    static func abbreviateHomePath(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        guard !home.isEmpty, path.hasPrefix(home + "/") else { return path }
        return "~" + path.dropFirst(home.count)
    }
}

// MARK: - Supporting Views

private final class FlippedDocumentView: NSView {
    override var isFlipped: Bool { true }
}

private final class BroadRuleWarningView: NSView {
    private let iconView = NSImageView()
    private let messageLabel = NSTextField(wrappingLabelWithString: "")

    var message: String {
        get { messageLabel.stringValue }
        set { messageLabel.stringValue = newValue }
    }

    override var wantsUpdateLayer: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.borderWidth = 1

        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.image = NSImage(
            systemSymbolName: "exclamationmark.triangle.fill",
            accessibilityDescription: "Broad rule warning"
        )
        iconView.contentTintColor = .systemOrange
        iconView.imageScaling = .scaleProportionallyDown

        messageLabel.translatesAutoresizingMaskIntoConstraints = false
        messageLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        messageLabel.textColor = .labelColor
        messageLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        addSubview(iconView)
        addSubview(messageLabel)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 9),
            iconView.topAnchor.constraint(equalTo: topAnchor, constant: 7),
            iconView.widthAnchor.constraint(equalToConstant: 14),
            iconView.heightAnchor.constraint(equalToConstant: 14),

            messageLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 7),
            messageLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -9),
            messageLabel.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            messageLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(0.11).cgColor
            layer?.borderColor = NSColor.systemOrange.withAlphaComponent(0.32).cgColor
        }
    }
}

private final class ProcessChainRowView: NSView {
    let requesterIndex: Int
    let nodeIndex: Int
    let isSelectable: Bool
    let isLaunchd: Bool
    let isGeneric: Bool
    let isDefault: Bool
    private(set) var isSelected: Bool

    private let displayName: String
    private let abbreviatedPath: String
    private let pid: pid_t
    private let onSelect: (Int, Int) -> Void

    private let indicatorView = NSImageView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let badgeLabel = NSTextField(labelWithString: "")
    private let pidLabel = NSTextField(labelWithString: "")
    private let pathLabel = NSTextField(wrappingLabelWithString: "")

    private var isHovered = false
    private var trackingArea: NSTrackingArea?

    override var wantsUpdateLayer: Bool { true }

    init(
        requesterIndex: Int,
        nodeIndex: Int,
        node: ProcessNode,
        abbreviatedPath: String,
        isSelectable: Bool,
        isLaunchd: Bool,
        isGeneric: Bool,
        isDefault: Bool,
        isSelected: Bool,
        onSelect: @escaping (Int, Int) -> Void
    ) {
        self.requesterIndex = requesterIndex
        self.nodeIndex = nodeIndex
        self.isSelectable = isSelectable
        self.isLaunchd = isLaunchd
        self.isGeneric = isGeneric
        self.isDefault = isDefault
        self.isSelected = isSelected
        self.abbreviatedPath = abbreviatedPath
        self.pid = node.pid
        self.onSelect = onSelect

        let baseName = ProcessIdentity.displayName(of: node)
        if node.processTitle.isEmpty || node.processTitle.hasPrefix("/") || node.processTitle == baseName {
            self.displayName = baseName
        } else {
            self.displayName = "\(baseName) (\(node.processTitle))"
        }

        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.borderWidth = 1

        if isLaunchd {
            toolTip = "launchd (PID 1) is shown for context only and cannot be saved as an allow rule."
        } else if !isSelectable {
            toolTip = "This process cannot be selected as an allow rule."
        } else if isGeneric {
            toolTip = "Generic runtime, shell, or terminal — selecting this creates a broad rule."
        }

        setupViews()
        refreshAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupViews() {
        indicatorView.translatesAutoresizingMaskIntoConstraints = false
        indicatorView.imageScaling = .scaleProportionallyDown

        nameLabel.stringValue = displayName
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        badgeLabel.font = .systemFont(ofSize: 10, weight: .medium)
        badgeLabel.setContentHuggingPriority(.required, for: .horizontal)
        badgeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        if isLaunchd {
            badgeLabel.stringValue = "system"
        } else if isDefault {
            badgeLabel.stringValue = "default"
        } else if isGeneric {
            badgeLabel.stringValue = "generic"
        } else {
            badgeLabel.isHidden = true
        }

        pidLabel.stringValue = "[\(pid)]"
        pidLabel.font = .monospacedSystemFont(ofSize: 10.5, weight: .regular)
        pidLabel.textColor = .tertiaryLabelColor
        pidLabel.setContentHuggingPriority(.required, for: .horizontal)
        pidLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        let topSpacer = NSView()
        topSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let topRow = NSStackView(views: [nameLabel, topSpacer, badgeLabel, pidLabel])
        topRow.orientation = .horizontal
        topRow.alignment = .firstBaseline
        topRow.spacing = 6

        pathLabel.stringValue = abbreviatedPath
        pathLabel.font = .monospacedSystemFont(ofSize: 10.5, weight: .regular)
        pathLabel.lineBreakMode = .byCharWrapping
        pathLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let textStack = NSStackView(views: [topRow, pathLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 2
        textStack.translatesAutoresizingMaskIntoConstraints = false

        addSubview(indicatorView)
        addSubview(textStack)

        NSLayoutConstraint.activate([
            indicatorView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            indicatorView.topAnchor.constraint(equalTo: topAnchor, constant: 7),
            indicatorView.widthAnchor.constraint(equalToConstant: 14),
            indicatorView.heightAnchor.constraint(equalToConstant: 14),

            textStack.leadingAnchor.constraint(equalTo: indicatorView.trailingAnchor, constant: 7),
            textStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            textStack.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            textStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -5),

            topRow.widthAnchor.constraint(equalTo: textStack.widthAnchor),
            pathLabel.widthAnchor.constraint(equalTo: textStack.widthAnchor),
        ])
    }

    func setSelected(_ selected: Bool) {
        guard isSelected != selected else { return }
        isSelected = selected
        refreshAppearance()
    }

    private func refreshAppearance() {
        let symbolName: String
        let symbolColor: NSColor
        if !isSelectable {
            symbolName = "minus.circle"
            symbolColor = .quaternaryLabelColor
        } else if isSelected {
            symbolName = "checkmark.circle.fill"
            symbolColor = isGeneric ? .systemOrange : .controlAccentColor
        } else {
            symbolName = "circle"
            symbolColor = .tertiaryLabelColor
        }
        indicatorView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)
        indicatorView.contentTintColor = symbolColor

        if !isSelectable {
            nameLabel.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
            nameLabel.textColor = .tertiaryLabelColor
            pathLabel.textColor = .tertiaryLabelColor
            badgeLabel.textColor = .tertiaryLabelColor
        } else if isSelected {
            nameLabel.font = .monospacedSystemFont(ofSize: 11.5, weight: .semibold)
            nameLabel.textColor = isGeneric ? .systemOrange : .controlAccentColor
            pathLabel.textColor = .secondaryLabelColor
            badgeLabel.textColor = isGeneric ? .systemOrange : .controlAccentColor
        } else {
            nameLabel.font = .monospacedSystemFont(ofSize: 11.5, weight: .medium)
            nameLabel.textColor = .labelColor
            pathLabel.textColor = .secondaryLabelColor
            badgeLabel.textColor = isDefault ? .secondaryLabelColor : .tertiaryLabelColor
        }

        needsDisplay = true
    }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if isSelected && isSelectable {
                let tint: NSColor = isGeneric ? .systemOrange : .controlAccentColor
                layer?.backgroundColor = tint.withAlphaComponent(0.13).cgColor
                layer?.borderColor = tint.withAlphaComponent(0.32).cgColor
            } else if isHovered && isSelectable {
                layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.055).cgColor
                layer?.borderColor = NSColor.clear.cgColor
            } else {
                layer?.backgroundColor = NSColor.clear.cgColor
                layer?.borderColor = NSColor.clear.cgColor
            }
        }
    }

    // MARK: - Pointer & click interaction

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        guard isSelectable else { return }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard isSelectable else { return }
        isHovered = true
        needsDisplay = true
        NSCursor.pointingHand.set()
    }

    override func mouseExited(with event: NSEvent) {
        guard isHovered else { return }
        isHovered = false
        needsDisplay = true
        NSCursor.arrow.set()
    }

    override func mouseUp(with event: NSEvent) {
        guard isSelectable else { return }
        let location = convert(event.locationInWindow, from: nil)
        guard bounds.contains(location) else { return }
        onSelect(requesterIndex, nodeIndex)
    }

    // MARK: - Accessibility

    override func isAccessibilityElement() -> Bool { true }

    override func accessibilityRole() -> NSAccessibility.Role? { .radioButton }

    override func accessibilityLabel() -> String? {
        "\(displayName), \(abbreviatedPath), PID \(pid)"
    }

    override func accessibilityValue() -> Any? {
        isSelected ? 1 : 0
    }

    override func isAccessibilityEnabled() -> Bool {
        isSelectable
    }

    override func accessibilityPerformPress() -> Bool {
        guard isSelectable else { return false }
        onSelect(requesterIndex, nodeIndex)
        return true
    }
}
