import MumboCore
import SwiftUI

/// NeoMumble-styled Favourite Server list with live `/healthz` latency badges and CRUD sheets.
public struct FavouriteServerListView: View {
    @ObservedObject var store: MumboSessionStore
    @Environment(\.dismiss) private var dismiss

    @State private var latenciesByID: [UUID: Int] = [:]
    @State private var failedIDs: Set<UUID> = []
    @State private var showingAddSheet = false
    @State private var editingBookmark: MumboServerBookmark?

    public init(store: MumboSessionStore) {
        self.store = store
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: 12) {
                    if store.bookmarks.isEmpty {
                        ContentUnavailableView(
                            "No Favourite Servers",
                            systemImage: "star.slash",
                            description: Text("Add a Mumbo server to connect quickly with one click.")
                        )
                        .padding(.top, 40)
                    } else {
                        ForEach(store.bookmarks) { bookmark in
                            FavouriteServerRowView(
                                bookmark: bookmark,
                                latencyMs: latenciesByID[bookmark.id],
                                pingFailed: failedIDs.contains(bookmark.id),
                                onConnect: {
                                    InteractionFeedback.action()
                                    dismiss()
                                    Task { await store.connect(to: bookmark) }
                                },
                                onEdit: {
                                    editingBookmark = bookmark
                                },
                                onDelete: {
                                    InteractionFeedback.cancel()
                                    store.deleteBookmark(id: bookmark.id)
                                }
                            )
                        }
                    }
                }
                .padding(16)
            }
            .background(Color.secondarySystemBackground)
            .navigationTitle("Favourite Servers")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") {
                        dismiss()
                    }
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    Button {
                        Task { await pingAll() }
                    } label: {
                        Label("Refresh Ping", systemImage: "network")
                    }
                    Button {
                        showingAddSheet = true
                    } label: {
                        Label("Add Server", systemImage: "plus")
                    }
                }
            }
            .task {
                await pingAll()
            }
            .sheet(isPresented: $showingAddSheet) {
                ServerBookmarkEditorView { bookmark in
                    store.addBookmark(bookmark)
                    Task { await pingBookmark(bookmark) }
                }
            }
            .sheet(item: $editingBookmark) { bookmark in
                ServerBookmarkEditorView(bookmark: bookmark) { updated in
                    store.updateBookmark(updated)
                    Task { await pingBookmark(updated) }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 420)
        #endif
    }

    private func pingAll() async {
        for bookmark in store.bookmarks {
            await pingBookmark(bookmark)
        }
    }

    private func pingBookmark(_ bookmark: MumboServerBookmark) async {
        let trimmed = bookmark.baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed) else {
            failedIDs.insert(bookmark.id)
            latenciesByID.removeValue(forKey: bookmark.id)
            return
        }
        if let ms = await store.pingLatency(baseURL: url) {
            latenciesByID[bookmark.id] = ms
            failedIDs.remove(bookmark.id)
        } else {
            latenciesByID.removeValue(forKey: bookmark.id)
            failedIDs.insert(bookmark.id)
        }
    }
}

public struct FavouriteServerRowView: View {
    public let bookmark: MumboServerBookmark
    public let latencyMs: Int?
    public let pingFailed: Bool
    public let onConnect: () -> Void
    public let onEdit: () -> Void
    public let onDelete: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    #if os(macOS)
    private let rowHStackSpacing: CGFloat = 10
    private let rowVStackSpacing: CGFloat = 3
    private let rowHorizontalPadding: CGFloat = 16
    private let rowVerticalPadding: CGFloat = 10
    private let rowCornerRadius: CGFloat = 18
    private let titleFontSize: CGFloat = 14
    private let hostFontSize: CGFloat = 12
    private let usernameFontSize: CGFloat = 11
    private let pingFontSize: CGFloat = 12
    #else
    private let rowHStackSpacing: CGFloat = 16
    private let rowVStackSpacing: CGFloat = 4
    private let rowHorizontalPadding: CGFloat = 20
    private let rowVerticalPadding: CGFloat = 16
    private let rowCornerRadius: CGFloat = 24
    private let titleFontSize: CGFloat = 17
    private let hostFontSize: CGFloat = 14
    private let usernameFontSize: CGFloat = 12
    private let pingFontSize: CGFloat = 14
    #endif

    public init(
        bookmark: MumboServerBookmark,
        latencyMs: Int? = nil,
        pingFailed: Bool = false,
        onConnect: @escaping () -> Void,
        onEdit: @escaping () -> Void,
        onDelete: @escaping () -> Void
    ) {
        self.bookmark = bookmark
        self.latencyMs = latencyMs
        self.pingFailed = pingFailed
        self.onConnect = onConnect
        self.onEdit = onEdit
        self.onDelete = onDelete
    }

    private var pingColor: Color {
        if pingFailed { return .red }
        guard let latencyMs else { return .secondary }
        if latencyMs < 80 { return .green }
        if latencyMs < 180 { return .orange }
        return .red
    }

    private var pingLabel: String {
        if pingFailed { return "Offline" }
        guard let latencyMs else { return "…" }
        return "\(latencyMs) ms"
    }

    public var body: some View {
        HStack(spacing: rowHStackSpacing) {
            Button(action: onConnect) {
                HStack(spacing: rowHStackSpacing) {
                    VStack(alignment: .leading, spacing: rowVStackSpacing) {
                        Text(bookmark.name)
                            .font(.system(size: titleFontSize, weight: .semibold))
                            .foregroundStyle(.primary)

                        Text(bookmark.baseURLString)
                            .font(.system(size: hostFontSize, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)

                        HStack(spacing: 4) {
                            Image(systemName: "person.fill")
                            Text("\(bookmark.displayName) (@\(bookmark.identity))")
                        }
                        .font(.system(size: usernameFontSize))
                        .foregroundStyle(.secondary)
                    }

                    Spacer()

                    HStack(spacing: 4) {
                        Text(pingLabel)
                            .font(.system(size: pingFontSize, weight: .bold).monospacedDigit())
                            .foregroundStyle(pingColor)
                        Image(systemName: "network")
                            .font(.system(size: 12))
                            .foregroundStyle(pingColor)
                    }
                    .fixedSize(horizontal: true, vertical: false)

                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.indigo)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button(action: onEdit) {
                Image(systemName: "pencil")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .help("Edit server")

            Button(role: .destructive, action: onDelete) {
                Image(systemName: "trash")
                    .foregroundStyle(.red.opacity(0.85))
            }
            .buttonStyle(.borderless)
            .help("Delete server")
        }
        .padding(.horizontal, rowHorizontalPadding)
        .padding(.vertical, rowVerticalPadding)
        .modifier(
            ClearGlassModifier(
                cornerRadius: rowCornerRadius,
                lightTintColor: .white,
                lightTintOpacity: colorScheme == .light ? 0.18 : 0.12,
                lightFallbackOverlayOpacity: colorScheme == .light ? 0.0 : 0.05,
                lightShadowOpacity: 0.14,
                lightShadowRadius: 8,
                lightShadowYOffset: 3
            )
        )
        .contextMenu {
            Button(action: onConnect) {
                Label("Connect", systemImage: "arrow.right.circle")
            }
            Button(action: onEdit) {
                Label("Edit", systemImage: "pencil")
            }
            Divider()
            Button(role: .destructive, action: onDelete) {
                Label("Delete", systemImage: "trash")
            }
        }
    }
}
