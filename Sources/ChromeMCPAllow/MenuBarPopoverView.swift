import AppKit
import ChromeMCPAllowCore
import SwiftUI

enum MenuBarTab: String, CaseIterable {
    case rules
    case activity
}

final class MenuBarPopoverModel: ObservableObject {
    @Published var selectedTab: MenuBarTab = .rules
    @Published var status: ChromeWatcher.Status = .stopped
    @Published var chromeHealth: ChromeHealth = .chromeNotRunning
    @Published var activeDebugTargets: [DebugTarget] = []
    @Published var policyLoadError: String?
    @Published var rules: [AllowRule] = []
    @Published var recentActivities: [WatcherActivity] = []
    @Published var launchAtLoginEnabled: Bool = false
    @Published var isRunningFromAppBundle: Bool = false
    @Published var recentlyRemovedRule: AllowRule?

    var onRemoveRule: ((AllowRule) -> Void)?
    var onUndoRemoveRule: ((AllowRule) -> Void)?
    var onClearActivity: (() -> Void)?
    var onToggleLaunchAtLogin: (() -> Void)?
    var onOpenPolicyFile: (() -> Void)?
    var onOpenLogFile: (() -> Void)?
    var onGrantAccessibility: (() -> Void)?
    var onQuit: (() -> Void)?

    private var undoClearWorkItem: DispatchWorkItem?

    func recordRemovedRule(_ rule: AllowRule) {
        undoClearWorkItem?.cancel()
        recentlyRemovedRule = rule
        let work = DispatchWorkItem { [weak self] in
            withAnimation(.easeOut(duration: 0.18)) {
                self?.recentlyRemovedRule = nil
            }
        }
        undoClearWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.0, execute: work)
    }

    func clearUndoBanner() {
        undoClearWorkItem?.cancel()
        undoClearWorkItem = nil
        recentlyRemovedRule = nil
    }
}

struct MenuBarPopoverView: View {
    @ObservedObject var model: MenuBarPopoverModel

    private static let ruleDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    private static let activityTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    var body: some View {
        VStack(spacing: 0) {
            headerBar

            if let errorText = model.policyLoadError {
                alertBanner(
                    message: "Policy file has an error",
                    tooltip: errorText,
                    buttonTitle: "Open",
                    action: { model.onOpenPolicyFile?() }
                )
            } else if model.status == .needsAccessibilityPermission {
                alertBanner(
                    message: "Accessibility permission required",
                    tooltip: "Grant Accessibility access in System Settings so Chrome MCP Allow can approve prompts.",
                    buttonTitle: "Grant…",
                    action: { model.onGrantAccessibility?() }
                )
            }

            tabPicker

            Divider()

            tabContent
        }
        .frame(width: 316)
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 7) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 7, height: 7)
                    .background(
                        Circle()
                            .fill(statusColor.opacity(0.22))
                            .frame(width: 13, height: 13)
                    )

                Text(primaryStatusLabel)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                if let portBadge = statusPortBadge {
                    Text(portBadge)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
            .help(statusTooltip)

            Spacer(minLength: 8)

            moreMenuButton
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 10)
    }

    private var moreMenuButton: some View {
        Menu {
            if model.isRunningFromAppBundle {
                Toggle(
                    "Launch at Login",
                    isOn: Binding(
                        get: { model.launchAtLoginEnabled },
                        set: { _ in model.onToggleLaunchAtLogin?() }
                    )
                )
                Divider()
            }

            Button("Open Policy File") {
                model.onOpenPolicyFile?()
            }

            Button("Open Log File") {
                model.onOpenLogFile?()
            }

            Divider()

            Button("Quit Chrome MCP Allow") {
                model.onQuit?()
            }
            .keyboardShortcut("q", modifiers: .command)
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("More options")
    }

    private func alertBanner(
        message: String,
        tooltip: String,
        buttonTitle: String,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11.5))
                .foregroundStyle(.orange)

            Text(message)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)

            Spacer(minLength: 4)

            Button(buttonTitle, action: action)
                .buttonStyle(.bordered)
                .controlSize(.mini)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.orange.opacity(0.12))
        )
        .padding(.horizontal, 12)
        .padding(.bottom, 10)
        .help(tooltip)
    }

    // MARK: - Segmented Tabs

    private var tabPicker: some View {
        Picker("", selection: $model.selectedTab) {
            Text("Allow Rules (\(model.rules.count))").tag(MenuBarTab.rules)
            Text("Activity (\(model.recentActivities.count))").tag(MenuBarTab.activity)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 12)
        .padding(.bottom, 10)
    }

    // MARK: - Body

    @ViewBuilder
    private var tabContent: some View {
        switch model.selectedTab {
        case .rules:
            rulesTabBody
        case .activity:
            activityTabBody
        }
    }

    private var rulesTabBody: some View {
        VStack(spacing: 0) {
            if model.rules.isEmpty {
                VStack(spacing: 4) {
                    Text("No allow rules yet")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text("Choose Always Allow on a prompt to save one.")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.horizontal, 20)
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(model.rules, id: \.key) { rule in
                            let sub = ruleSubtitle(rule)
                            AllowRuleRowView(
                                title: rule.title,
                                subtitle: sub.text,
                                isMonospacedSubtitle: sub.monospaced,
                                tooltip: ruleTooltip(rule),
                                onRemove: { model.onRemoveRule?(rule) }
                            )
                        }
                    }
                    .padding(8)
                }
            }

            if let removed = model.recentlyRemovedRule {
                HStack(spacing: 8) {
                    Text("Removed \(removed.title)")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    Button("Undo") {
                        model.onUndoRemoveRule?(removed)
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color(nsColor: .controlBackgroundColor))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 0.5)
                )
                .padding(.horizontal, 10)
                .padding(.bottom, 10)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .frame(height: 168)
    }

    private var activityTabBody: some View {
        VStack(spacing: 0) {
            if model.recentActivities.isEmpty {
                VStack(spacing: 4) {
                    Text("No recent activity")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text("Approved or dismissed Chrome prompts appear here.")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.horizontal, 20)
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(Array(model.recentActivities.enumerated()), id: \.offset) { _, activity in
                            ActivityRowView(
                                activity: activity,
                                timeText: Self.activityTimeFormatter.string(from: activity.timestamp)
                            )
                        }
                    }
                    .padding(8)
                }

                Divider()

                HStack {
                    Spacer()
                    Button("Clear History") {
                        model.onClearActivity?()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
            }
        }
        .frame(height: 168)
    }

    // MARK: - Formatting helpers

    private var statusColor: Color {
        if model.policyLoadError != nil || model.status == .needsAccessibilityPermission {
            return .orange
        }
        switch model.status {
        case .stopped, .paused:
            return .secondary
        case .needsAccessibilityPermission:
            return .orange
        case .watching:
            switch model.chromeHealth {
            case .watching:
                return .green
            case .debugPortInactive:
                return .orange
            case .chromeNotRunning:
                return .secondary
            }
        }
    }

    private var primaryStatusLabel: String {
        if model.policyLoadError != nil {
            return "Policy Error"
        }
        switch model.status {
        case .needsAccessibilityPermission:
            return "Accessibility Required"
        case .paused:
            return "Paused"
        case .stopped:
            return "Not Watching"
        case .watching:
            switch model.chromeHealth {
            case .chromeNotRunning:
                return "Waiting for Chrome"
            case .debugPortInactive:
                return "Debugging Inactive"
            case .watching:
                if model.activeDebugTargets.count == 1, let target = model.activeDebugTargets.first {
                    return target.displayName
                }
                if model.activeDebugTargets.count > 1 {
                    return "\(model.activeDebugTargets.count) Chrome Instances"
                }
                return "Watching Chrome"
            }
        }
    }

    private var statusPortBadge: String? {
        guard model.policyLoadError == nil,
            model.status == .watching,
            model.chromeHealth == .watching,
            model.activeDebugTargets.count == 1,
            let target = model.activeDebugTargets.first
        else { return nil }
        return ":\(target.port)"
    }

    private var statusTooltip: String {
        if let err = model.policyLoadError {
            return err
        }
        if model.status == .watching, model.chromeHealth == .watching, !model.activeDebugTargets.isEmpty {
            return model.activeDebugTargets
                .map { "\($0.displayName) (127.0.0.1:\($0.port))" }
                .joined(separator: "\n")
        }
        return primaryStatusLabel
    }

    private func ruleSubtitle(_ rule: AllowRule) -> (text: String, monospaced: Bool) {
        switch rule.kind {
        case .executablePath:
            return (RequestPanelController.abbreviateHomePath(rule.value), true)
        case .processTitle:
            if rule.title == rule.value {
                return ("Matches process title", false)
            }
            return (rule.value, true)
        case .chainSignature:
            return ("Chain · \(rule.value.prefix(12))…", true)
        }
    }

    private func ruleTooltip(_ rule: AllowRule) -> String {
        if let createdAt = rule.createdAt {
            let formatted = Self.ruleDateFormatter.string(from: createdAt)
            return "\(rule.value)\nAdded \(formatted)"
        }
        return rule.value
    }
}

private struct AllowRuleRowView: View {
    let title: String
    let subtitle: String
    let isMonospacedSubtitle: Bool
    let tooltip: String
    let onRemove: () -> Void

    @State private var isHovering = false
    @State private var isHoveringRemove = false

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Text(subtitle)
                    .font(.system(size: 11, design: isMonospacedSubtitle ? .monospaced : .default))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 6)

            if isHovering {
                Button(action: onRemove) {
                    Text("Remove")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(isHoveringRemove ? .white : .red)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(isHoveringRemove ? Color.red : Color.red.opacity(0.14))
                        )
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    isHoveringRemove = hovering
                }
                .accessibilityLabel("Remove \(title)")
                .transition(.opacity)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(isHovering ? Color.primary.opacity(0.06) : Color.clear)
        )
        .contentShape(Rectangle())
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.12)) {
                isHovering = hovering
                if !hovering {
                    isHoveringRemove = false
                }
            }
        }
        .help(tooltip)
    }
}

private struct ActivityRowView: View {
    let activity: WatcherActivity
    let timeText: String

    @State private var isHovering = false

    private var iconInfo: (name: String, color: Color, title: String) {
        switch activity.kind {
        case .autoAllowed:
            return ("checkmark.shield.fill", .green, "Auto-allowed \(activity.summary)")
        case .autoCancelledOrphan:
            return ("xmark.shield", .secondary, "Dismissed stale prompt")
        case .allowedOnce:
            return ("checkmark.circle", .accentColor, "Allowed once \(activity.summary)")
        case .alwaysAllowed:
            return ("checkmark.seal.fill", .green, "Always allowed \(activity.summary)")
        case .denied:
            return ("xmark.circle", .red, "Denied \(activity.summary)")
        }
    }

    var body: some View {
        let info = iconInfo
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: info.name)
                .font(.system(size: 12.5))
                .foregroundStyle(info.color)
                .frame(width: 16)

            Text(info.title)
                .font(.system(size: 12.5))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 6)

            Text(timeText)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(isHovering ? Color.primary.opacity(0.05) : Color.clear)
        )
        .onHover { hovering in
            isHovering = hovering
        }
        .help(activity.detail ?? info.title)
    }
}
