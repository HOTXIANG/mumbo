import MumboCore
import SwiftUI

/// Mumbo Welcome & Server Selection screen migrated from NeoMumble's `WelcomeView.swift`.
/// Strictly obeys the Audio Lifecycle Rule: never activates microphone capture or joins a room here.
public struct WelcomeView: View {
    @ObservedObject var store: MumboSessionStore

    @State private var quickURLString: String = MumboServerBookmark.localDevDefault.baseURLString
    @State private var quickIdentity: String = MumboServerBookmark.localDevDefault.identity
    @State private var quickDisplayName: String = MumboServerBookmark.localDevDefault.displayName
    @State private var isPinging: Bool = false
    @State private var quickLatencyMs: Int?
    @State private var pingFailed: Bool = false

    @State private var showingAddBookmark = false
    @State private var editingBookmark: MumboServerBookmark?

    @Environment(\.colorScheme) private var colorScheme

    public init(store: MumboSessionStore) {
        self.store = store
    }

    public var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                headerSection
                quickConnectCard
                bookmarksSection
            }
            .padding(24)
            .frame(maxWidth: 720)
            .frame(maxWidth: .infinity)
        }
        .background(Color.secondarySystemBackground)
        .sheet(isPresented: $showingAddBookmark) {
            ServerBookmarkEditorView { bookmark in
                store.addBookmark(bookmark)
            }
        }
        .sheet(item: $editingBookmark) { bookmark in
            ServerBookmarkEditorView(bookmark: bookmark) { updated in
                store.updateBookmark(updated)
            }
        }
    }

    private var headerSection: some View {
        VStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(Color.accentColor.opacity(colorScheme == .dark ? 0.24 : 0.14))
                    .frame(width: 88, height: 88)
                    .shadow(color: Color.accentColor.opacity(0.28), radius: 14, x: 0, y: 4)

                Image(systemName: "waveform.circle.fill")
                    .font(.system(size: 54))
                    .foregroundStyle(Color.accentColor)
            }

            Text("Mumbo")
                .font(.system(.largeTitle, design: .rounded, weight: .bold))

            Text("Native voice chat powered by LiveKit")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .padding(.top, 8)
    }

    private var quickConnectCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("Quick Connect", systemImage: "bolt.horizontal.fill")
                    .font(.headline)
                Spacer()
                latencyBadge
            }

            VStack(spacing: 10) {
                HStack(spacing: 8) {
                    TextField("http://127.0.0.1:8080", text: $quickURLString)
                        #if os(macOS)
                        .textFieldStyle(.roundedBorder)
                        #else
                        .textFieldStyle(.roundedBorder)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()

                    Button {
                        checkLatency()
                    } label: {
                        if isPinging {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Label("Ping", systemImage: "network")
                        }
                    }
                    .disabled(isPinging || URL(string: quickURLString.trimmingCharacters(in: .whitespacesAndNewlines)) == nil)
                }

                HStack(spacing: 10) {
                    TextField("Username / Identity", text: $quickIdentity)
                        .textFieldStyle(.roundedBorder)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()

                    TextField("Display Name", text: $quickDisplayName)
                        .textFieldStyle(.roundedBorder)
                }
            }

            HStack {
                Button {
                    saveQuickConnectAsBookmark()
                } label: {
                    Label("Save Bookmark", systemImage: "star")
                }
                .disabled(quickURLString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                Spacer()

                Button {
                    connectQuick()
                } label: {
                    if store.isLoading {
                        ProgressView()
                            .controlSize(.small)
                            .padding(.horizontal, 8)
                    } else {
                        Label("Connect", systemImage: "arrow.right.circle.fill")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(store.isLoading || quickIdentity.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(18)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    @ViewBuilder
    private var latencyBadge: some View {
        if let ms = quickLatencyMs {
            Label("\(ms) ms", systemImage: "checkmark.circle.fill")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.green)
        } else if pingFailed {
            Label("Unreachable", systemImage: "xmark.circle.fill")
                .font(.caption)
                .foregroundStyle(.red)
        }
    }

    private var bookmarksSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Saved Servers", systemImage: "star.fill")
                    .font(.headline)
                    .foregroundStyle(.primary)
                Spacer()
                Button {
                    showingAddBookmark = true
                } label: {
                    Label("Add Server", systemImage: "plus")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            if store.bookmarks.isEmpty {
                Text("No saved servers yet. Add a bookmark or use Quick Connect above.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 20)
            } else {
                VStack(spacing: 8) {
                    ForEach(store.bookmarks) { bookmark in
                        bookmarkRow(bookmark)
                    }
                }
            }
        }
        .padding(18)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private func bookmarkRow(_ bookmark: MumboServerBookmark) -> some View {
        HStack(spacing: 12) {
            Button {
                InteractionFeedback.action()
                Task { await store.connect(to: bookmark) }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "server.rack")
                        .font(.title3)
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 28)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(bookmark.name)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        Text(bookmark.baseURLString)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Label("\(bookmark.displayName) (@\(bookmark.identity))", systemImage: "person.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(store.isLoading)

            Button {
                editingBookmark = bookmark
            } label: {
                Image(systemName: "pencil")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .help("Edit bookmark")

            Button(role: .destructive) {
                InteractionFeedback.cancel()
                store.deleteBookmark(id: bookmark.id)
            } label: {
                Image(systemName: "trash")
                    .foregroundStyle(.red.opacity(0.85))
            }
            .buttonStyle(.borderless)
            .help("Delete bookmark")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color.systemGray5, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .contextMenu {
            Button {
                Task { await store.connect(to: bookmark) }
            } label: {
                Label("Connect", systemImage: "arrow.right.circle")
            }
            Button {
                editingBookmark = bookmark
            } label: {
                Label("Edit", systemImage: "pencil")
            }
            Divider()
            Button(role: .destructive) {
                store.deleteBookmark(id: bookmark.id)
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
    }

    private func checkLatency() {
        let trimmed = quickURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed) else {
            pingFailed = true
            quickLatencyMs = nil
            return
        }
        isPinging = true
        pingFailed = false
        Task {
            let latency = await store.pingServer(baseURL: url)
            isPinging = false
            quickLatencyMs = latency
            pingFailed = (latency == nil)
        }
    }

    private func connectQuick() {
        let bookmark = makeQuickBookmark()
        InteractionFeedback.action()
        Task { await store.connect(to: bookmark) }
    }

    private func saveQuickConnectAsBookmark() {
        let bookmark = makeQuickBookmark()
        store.addBookmark(bookmark)
        store.showToast("Saved bookmark \"\(bookmark.name)\"", type: .success)
    }

    private func makeQuickBookmark() -> MumboServerBookmark {
        let trimmedURL = quickURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedIdentity = quickIdentity.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedDisplay = quickDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = URL(string: trimmedURL)?.host ?? "Mumbo Server"
        return MumboServerBookmark(
            name: name,
            baseURLString: trimmedURL,
            identity: trimmedIdentity,
            displayName: trimmedDisplay.isEmpty ? trimmedIdentity : trimmedDisplay
        )
    }
}
