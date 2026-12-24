import MumboCore
import SwiftUI

/// Live per-channel text chat over LiveKit Data Channels.
public struct MessagesView: View {
    public let channel: MumboChannel
    public let messages: [MumboChatMessage]
    public let isJoined: Bool
    public let localIdentity: String?
    public let socialPreferences: [String: ParticipantSocialPreference]
    public let onSendMessage: (String) async -> Bool

    @State private var draftText: String = ""
    @State private var isSending: Bool = false

    public init(
        channel: MumboChannel,
        messages: [MumboChatMessage],
        isJoined: Bool,
        localIdentity: String?,
        socialPreferences: [String: ParticipantSocialPreference] = [:],
        onSendMessage: @escaping (String) async -> Bool
    ) {
        self.channel = channel
        self.messages = messages
        self.isJoined = isJoined
        self.localIdentity = localIdentity
        self.socialPreferences = socialPreferences
        self.onSendMessage = onSendMessage
    }

    private var visibleMessages: [MumboChatMessage] {
        messages.filter { message in
            if message.senderID == localIdentity {
                return true
            }
            return !(socialPreferences[message.senderID]?.isIgnored ?? false)
        }
    }

    public var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    if visibleMessages.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "bubble.left.and.bubble.right")
                                .font(.title2)
                                .foregroundStyle(.tertiary)
                            Text(isJoined
                                ? "No messages in #\(channel.name) yet."
                                : "Join #\(channel.name) to chat with participants in this room.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 48)
                        .padding(.horizontal, 24)
                    } else {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            ForEach(visibleMessages) { message in
                                messageBubble(message)
                                    .id(message.id)
                            }
                        }
                        .padding(16)
                    }
                }
                .onChange(of: visibleMessages.count) { _, _ in
                    if let lastID = visibleMessages.last?.id {
                        withAnimation(.easeOut(duration: 0.2)) {
                            proxy.scrollTo(lastID, anchor: .bottom)
                        }
                    }
                }
            }

            Divider()

            HStack(spacing: 10) {
                TextField(
                    isJoined ? "Message #\(channel.name)" : "Join channel to send messages…",
                    text: $draftText
                )
                .textFieldStyle(.roundedBorder)
                .disabled(!isJoined || isSending)
                .onSubmit {
                    submit()
                }

                Button {
                    submit()
                } label: {
                    Image(systemName: "paperplane.fill")
                }
                .buttonStyle(.borderedProminent)
                .disabled(!isJoined || isSending || draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(12)
            .background(.ultraThinMaterial)
        }
    }

    private func messageBubble(_ message: MumboChatMessage) -> some View {
        let isMine = (message.senderID == localIdentity)
        let social = isMine ? nil : socialPreferences[message.senderID]
        let isFriend = social?.isFriend ?? false
        let customNote = social?.note

        return HStack {
            if isMine { Spacer(minLength: 48) }

            VStack(alignment: isMine ? .trailing : .leading, spacing: 3) {
                HStack(spacing: 6) {
                    if isFriend {
                        Image(systemName: "heart.fill")
                            .font(.system(size: 9))
                            .foregroundStyle(.pink)
                            .accessibilityLabel("Friend")
                    }
                    Text(message.senderName)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(isMine ? Color.cyan : (isFriend ? Color.pink : .secondary))
                    if let customNote {
                        HStack(spacing: 3) {
                            Image(systemName: "note.text")
                                .font(.system(size: 8))
                            Text(customNote)
                                .lineLimit(1)
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.primary.opacity(0.08), in: Capsule())
                        .accessibilityLabel("Note: \(customNote)")
                    }
                    Text(message.sentAt, style: .time)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }

                Text(message.body)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(
                        isMine
                            ? Color.accentColor.opacity(0.20)
                            : (isFriend ? Color.pink.opacity(0.12) : Color.systemGray5),
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(isFriend ? Color.pink.opacity(0.28) : .clear, lineWidth: 1)
                    )
            }

            if !isMine { Spacer(minLength: 48) }
        }
    }

    private func submit() {
        let text = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, isJoined, !isSending else { return }
        isSending = true
        draftText = ""
        Task {
            let sent = await onSendMessage(text)
            if !sent {
                draftText = text
            }
            isSending = false
        }
    }
}
