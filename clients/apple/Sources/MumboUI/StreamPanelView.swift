import Foundation
import MumboCore
import SwiftUI
import UniformTypeIdentifiers

/// Minimal room-scoped panel for LiveKit Text Streams (`mumbo.text.*`) and
/// Byte Streams (`mumbo.bytes.*`) with transfer progress and `#216`-aligned dedup keys.
public struct StreamPanelView: View {
    @ObservedObject var store: MumboSessionStore
    public let channel: MumboChannel
    @Environment(\.dismiss) private var dismiss

    @State private var selectedTextTopic: String = MumboRealtimeTopics.textChat
    @State private var textDraft: String = ""
    @State private var selectedByteTopic: String = MumboRealtimeTopics.bytesAttachment
    @State private var showingFileImporter: Bool = false
    @State private var isSending: Bool = false

    public init(store: MumboSessionStore, channel: MumboChannel) {
        self.store = store
        self.channel = channel
    }

    private var isJoined: Bool {
        if case .connected = store.connectionState {
            return store.activeChannelID == channel.id
        }
        return false
    }

    private var textEvents: [MumboTextMessage] {
        store.textStreamEvents(for: channel.id)
    }

    private var receivedByteStreams: [MumboByteStreamMessage] {
        store.byteStreams(for: channel.id)
    }

    public var body: some View {
        NavigationStack {
            List {
                Section("Text Streams (mumbo.text.*)") {
                    Picker("Topic", selection: $selectedTextTopic) {
                        Text("Chat").tag(MumboRealtimeTopics.textChat)
                        Text("Typing").tag(MumboRealtimeTopics.textTyping)
                        Text("Caption").tag(MumboRealtimeTopics.textCaption)
                    }
                    .pickerStyle(.segmented)

                    HStack(spacing: 8) {
                        TextField(
                            isJoined ? "Send stream text…" : "Join #\(channel.name) to send",
                            text: $textDraft
                        )
                        .textFieldStyle(.roundedBorder)
                        .disabled(!isJoined || isSending)
                        .onSubmit(sendText)

                        Button("Send", action: sendText)
                            .buttonStyle(.borderedProminent)
                            .disabled(!isJoined || isSending || textDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    if textEvents.isEmpty {
                        Text("No Text Stream events in #\(channel.name) yet.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(textEvents.suffix(20).reversed()) { event in
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(event.topic)
                                        .font(.caption2.monospaced().weight(.semibold))
                                        .foregroundStyle(Color.accentColor)
                                    Text(event.senderName)
                                        .font(.caption.weight(.medium))
                                    Spacer()
                                    Text(String(event.id.uuidString.prefix(8)).lowercased())
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.tertiary)
                                        .help("Deduplication key: \(MumboChatMessage.makeDeduplicationKey(channelID: event.channelID, messageID: event.id))")
                                }
                                Text(event.body)
                                    .font(.subheadline)
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }

                Section("Byte Streams (mumbo.bytes.*)") {
                    Picker("Topic", selection: $selectedByteTopic) {
                        Text("Attachment").tag(MumboRealtimeTopics.bytesAttachment)
                        Text("Preset JSON").tag(MumboRealtimeTopics.bytesPreset)
                    }
                    .pickerStyle(.segmented)

                    HStack(spacing: 10) {
                        Button {
                            showingFileImporter = true
                        } label: {
                            Label("Send File…", systemImage: "doc.badge.plus")
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!isJoined || isSending)

                        Button {
                            sendSamplePreset()
                        } label: {
                            Label("Send Sample Preset", systemImage: "slider.horizontal.3")
                        }
                        .buttonStyle(.bordered)
                        .disabled(!isJoined || isSending)
                    }

                    Text("Max payload: 10 MiB. Temporary room-scoped stream (persistent history lives in #216).")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                if !store.byteTransferProgress.isEmpty {
                    Section("Transfers") {
                        ForEach(store.byteTransferProgress) { transfer in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Label(
                                        transfer.name,
                                        systemImage: transfer.direction == .send ? "arrow.up.circle" : "arrow.down.circle"
                                    )
                                    .font(.subheadline.weight(.medium))
                                    Spacer()
                                    Text(ByteCountFormatter.string(fromByteCount: Int64(transfer.totalBytes), countStyle: .file))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                ProgressView(value: transfer.fraction)
                                    .progressViewStyle(.linear)
                                HStack {
                                    Text(transfer.topic)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.tertiary)
                                    Spacer()
                                    transferStateLabel(transfer.state)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }

                Section("Received Byte Payloads") {
                    if receivedByteStreams.isEmpty {
                        Text("No Byte Stream payloads received in #\(channel.name).")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(receivedByteStreams.suffix(20).reversed()) { payload in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(payload.name ?? "payload.bin")
                                        .font(.subheadline.weight(.medium))
                                    Text("\(payload.senderName) · \(payload.topic) · \(payload.mimeType)")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(ByteCountFormatter.string(fromByteCount: Int64(payload.data.count), countStyle: .file))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .mumboScrollEdgeEffect(edges: [.top, .bottom], style: .soft)
            .navigationTitle("Streams · #\(channel.name)")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
            .fileImporter(
                isPresented: $showingFileImporter,
                allowedContentTypes: [.data],
                allowsMultipleSelection: false
            ) { result in
                handleFileSelection(result)
            }
        }
        #if os(macOS)
        .frame(minWidth: 500, minHeight: 520)
        #endif
    }

    @ViewBuilder
    private func transferStateLabel(_ state: MumboByteTransferProgress.State) -> some View {
        switch state {
        case .inProgress:
            Text("Transferring…")
                .font(.caption2)
                .foregroundStyle(.orange)
        case .completed:
            Label("Done", systemImage: "checkmark.circle.fill")
                .font(.caption2)
                .foregroundStyle(.green)
        case let .failed(reason):
            Text(reason)
                .font(.caption2)
                .foregroundStyle(.red)
                .lineLimit(1)
        }
    }

    private func sendText() {
        let trimmed = textDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, isJoined, !isSending else { return }
        let topic = selectedTextTopic
        textDraft = ""
        isSending = true
        Task {
            let ok = await store.sendTextStream(trimmed, topic: topic)
            if !ok {
                textDraft = trimmed
            }
            isSending = false
        }
    }

    private func sendSamplePreset() {
        guard isJoined, !isSending else { return }
        let payload = Data(#"{"type":"mumbo_preset","version":1,"gain":1.0}"#.utf8)
        isSending = true
        Task {
            _ = await store.sendByteStream(
                payload,
                topic: MumboRealtimeTopics.bytesPreset,
                name: "preset.json",
                mimeType: "application/json"
            )
            isSending = false
        }
    }

    private func handleFileSelection(_ result: Result<[URL], Error>) {
        guard case let .success(urls) = result, let url = urls.first else {
            if case let .failure(error) = result {
                store.showToast("Could not open file: \(error.localizedDescription)", type: .error)
            }
            return
        }
        let topic = selectedByteTopic
        isSending = true
        Task {
            defer { isSending = false }
            let didAccess = url.startAccessingSecurityScopedResource()
            defer {
                if didAccess {
                    url.stopAccessingSecurityScopedResource()
                }
            }
            do {
                let values = try url.resourceValues(forKeys: [.fileSizeKey, .contentTypeKey])
                if let size = values.fileSize, size > MumboStreamLimits.maxByteStreamBytes {
                    store.showToast("File exceeds 10 MiB Byte Stream limit.", type: .error)
                    return
                }
                let data = try Data(contentsOf: url)
                let mimeType = values.contentType?.preferredMIMEType ?? "application/octet-stream"
                _ = await store.sendByteStream(
                    data,
                    topic: topic,
                    name: url.lastPathComponent,
                    mimeType: mimeType
                )
            } catch {
                store.showToast("Failed to read file: \(error.localizedDescription)", type: .error)
            }
        }
    }
}
