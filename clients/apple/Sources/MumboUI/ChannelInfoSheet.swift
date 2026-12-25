import MumboCore
import SwiftUI

/// Modal sheet prompting for a channel password when a user-initiated join
/// returns `401`/`403` password challenge. Never persists or logs the password.
public struct ChannelPasswordPromptSheet: View {
    public let prompt: PendingChannelPasswordPrompt
    public let onSubmit: (String) async -> Bool
    public let onCancel: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var password: String = ""
    @State private var isSubmitting: Bool = false

    public init(
        prompt: PendingChannelPasswordPrompt,
        onSubmit: @escaping (String) async -> Bool,
        onCancel: @escaping () -> Void
    ) {
        self.prompt = prompt
        self.onSubmit = onSubmit
        self.onCancel = onCancel
    }

    public var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.orange.opacity(0.16))
                            .frame(width: 44, height: 44)
                        Image(systemName: "lock.fill")
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(.orange)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text(prompt.channel.name)
                            .font(.headline)
                            .lineLimit(1)
                        Text("This channel requires a password to join.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if let errorMessage = prompt.errorMessage, !errorMessage.isEmpty {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.red.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .accessibilityLabel(errorMessage)
                }

                SecureField("Channel password", text: $password)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        submit()
                    }
                    .accessibilityLabel("Channel password")

                Text("Passwords are sent directly for verification and are never saved locally or logged.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                Spacer(minLength: 0)
            }
            .padding(20)
            #if os(macOS)
            .frame(minWidth: 380, minHeight: 220)
            #endif
            .navigationTitle("Password Required")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        password = ""
                        InteractionFeedback.cancel()
                        onCancel()
                        dismiss()
                    }
                    .disabled(isSubmitting)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Join") {
                        submit()
                    }
                    .disabled(password.isEmpty || isSubmitting)
                }
            }
            .onDisappear {
                password = ""
            }
        }
    }

    private func submit() {
        guard !password.isEmpty, !isSubmitting else { return }
        let attempt = password
        password = ""
        isSubmitting = true
        Task {
            let success = await onSubmit(attempt)
            isSubmitting = false
            if success {
                InteractionFeedback.action()
                dismiss()
            }
        }
    }
}

/// Read-only Channel Info sheet displaying channel metadata and restricted-Markdown description
/// rendered natively with SwiftUI (zero `WKWebView`, zero raw HTML evaluation).
public struct ChannelInfoSheet: View {
    public let channel: MumboChannel
    public let channelPath: String
    public let participantCount: Int
    public let isActive: Bool
    public let isRoot: Bool
    public let isPinned: Bool
    public let isHidden: Bool
    public let onJoin: (() -> Void)?
    public let onEdit: (() -> Void)?
    public let onTogglePin: (() -> Void)?
    public let onToggleHide: (() -> Void)?

    @Environment(\.dismiss) private var dismiss

    public init(
        channel: MumboChannel,
        channelPath: String,
        participantCount: Int = 0,
        isActive: Bool = false,
        isRoot: Bool = false,
        isPinned: Bool = false,
        isHidden: Bool = false,
        onJoin: (() -> Void)? = nil,
        onEdit: (() -> Void)? = nil,
        onTogglePin: (() -> Void)? = nil,
        onToggleHide: (() -> Void)? = nil
    ) {
        self.channel = channel
        self.channelPath = channelPath
        self.participantCount = participantCount
        self.isActive = isActive
        self.isRoot = isRoot
        self.isPinned = isPinned
        self.isHidden = isHidden
        self.onJoin = onJoin
        self.onEdit = onEdit
        self.onTogglePin = onTogglePin
        self.onToggleHide = onToggleHide
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    headerCard
                    descriptionCard
                    metadataCard
                    actionRow
                }
                .padding(20)
            }
            .mumboScrollEdgeEffect(edges: [.top, .bottom], style: .soft)
            #if os(macOS)
            .frame(minWidth: 440, minHeight: 360)
            #endif
            .navigationTitle("Channel Info")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
    }

    private var headerCard: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill((isActive ? Color.green : Color.accentColor).opacity(0.16))
                    .frame(width: 44, height: 44)
                Image(systemName: "number")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(isActive ? Color.green : Color.accentColor)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(channel.name)
                        .font(.headline)
                        .lineLimit(2)
                    if isPinned {
                        Image(systemName: "pin.fill")
                            .font(.caption)
                            .foregroundStyle(Color.accentColor)
                            .accessibilityLabel("Pinned")
                    }
                    if isHidden {
                        Image(systemName: "eye.slash")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Hidden")
                    }
                }
                Text(channelPath)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            Spacer()

            lockBadgePill
        }
        .padding(14)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    @ViewBuilder
    private var lockBadgePill: some View {
        switch channel.lockState {
        case .open:
            Label("Open", systemImage: "lock.open")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.primary.opacity(0.07), in: Capsule())
        case .passwordProtected:
            Label("Password", systemImage: "lock.fill")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.orange)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.orange.opacity(0.14), in: Capsule())
        case .restricted:
            Label("Restricted", systemImage: "lock.slash.fill")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.red)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.red.opacity(0.14), in: Capsule())
        }
    }

    private var descriptionCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Description")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)

            if channel.description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text("No description provided.")
                    .font(.callout)
                    .foregroundStyle(.tertiary)
                    .italic()
            } else {
                RestrictedMarkdownView(markdown: channel.description)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var metadataCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Details")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)

            metadataRow("Room", value: channel.roomName, monospaced: true)
            metadataRow("Channel ID", value: channel.id, monospaced: true)
            metadataRow(
                "Occupancy",
                value: channel.maxUsers > 0 ? "\(participantCount) / \(channel.maxUsers)" : "\(participantCount) (unlimited)"
            )
            metadataRow("Position", value: "\(channel.position)")
            metadataRow("Type", value: channel.isTemporary ? "Temporary" : "Permanent")
            metadataRow("E2EE", value: channel.isE2EEEnabled ? channel.effectiveE2EEMode.rawValue : "Off")
            metadataRow(
                "Media",
                value: [
                    "Audio",
                    channel.isScreenShareAllowed ? "Screen Share" : nil,
                    channel.isVideoAllowed ? "Video" : nil
                ]
                .compactMap { $0 }
                .joined(separator: " · ")
            )
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func metadataRow(_ label: String, value: String, monospaced: Bool = false) -> some View {
        HStack {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(monospaced ? .caption.monospaced() : .caption.weight(.medium))
                .foregroundStyle(.primary)
                .textSelection(.enabled)
        }
    }

    private var actionRow: some View {
        HStack(spacing: 10) {
            if let onJoin {
                Button {
                    dismiss()
                    onJoin()
                } label: {
                    Label(isActive ? "Rejoin" : "Join", systemImage: "phone.connection")
                }
                .buttonStyle(.borderedProminent)
            }
            if let onEdit {
                Button {
                    dismiss()
                    onEdit()
                } label: {
                    Label("Edit", systemImage: "pencil")
                }
                .buttonStyle(.bordered)
            }
            Spacer()
            if let onTogglePin {
                Button(action: onTogglePin) {
                    Label(isPinned ? "Unpin" : "Pin", systemImage: isPinned ? "pin.slash" : "pin")
                }
                .buttonStyle(.bordered)
            }
            if let onToggleHide, !isRoot {
                Button(action: onToggleHide) {
                    Label(isHidden ? "Unhide" : "Hide", systemImage: isHidden ? "eye" : "eye.slash")
                }
                .buttonStyle(.bordered)
            }
        }
    }
}

/// Safe native SwiftUI renderer for `MumboRestrictedMarkdown` blocks.
/// Raw HTML tags remain escaped plain text and unsafe link schemes are stripped.
public struct RestrictedMarkdownView: View {
    public let markdown: String
    public let detectAutoLinks: Bool

    public init(markdown: String, detectAutoLinks: Bool = false) {
        self.markdown = markdown
        self.detectAutoLinks = detectAutoLinks
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(MumboRestrictedMarkdown.parse(markdown, detectAutoLinks: detectAutoLinks).enumerated()), id: \.offset) { _, block in
                switch block {
                case let .heading(level, runs):
                    Text(Self.attributedString(from: runs))
                        .font(headingFont(level: level))
                        .textSelection(.enabled)
                case let .bullet(runs):
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("•")
                            .foregroundStyle(.secondary)
                        Text(Self.attributedString(from: runs))
                            .font(.callout)
                            .textSelection(.enabled)
                    }
                case let .quote(runs):
                    HStack(spacing: 8) {
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(Color.accentColor.opacity(0.6))
                            .frame(width: 3)
                        Text(Self.attributedString(from: runs))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                case let .paragraph(runs):
                    Text(Self.attributedString(from: runs))
                        .font(.callout)
                        .textSelection(.enabled)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func headingFont(level: Int) -> Font {
        switch level {
        case 1: return .title3.weight(.semibold)
        case 2: return .headline
        default: return .subheadline.weight(.semibold)
        }
    }

    public static func attributedString(from runs: [MumboRestrictedMarkdown.InlineRun]) -> AttributedString {
        var result = AttributedString()
        for run in runs {
            switch run {
            case let .text(value):
                result.append(AttributedString(value))
            case let .bold(value):
                var part = AttributedString(value)
                part.inlinePresentationIntent = .stronglyEmphasized
                result.append(part)
            case let .italic(value):
                var part = AttributedString(value)
                part.inlinePresentationIntent = .emphasized
                result.append(part)
            case let .code(value):
                var part = AttributedString(value)
                part.inlinePresentationIntent = .code
                part.backgroundColor = Color.primary.opacity(0.08)
                result.append(part)
            case let .strikethrough(value):
                var part = AttributedString(value)
                part.strikethroughStyle = .single
                result.append(part)
            case let .link(label, url):
                var part = AttributedString(label)
                part.link = url
                result.append(part)
            }
        }
        return result
    }
}
