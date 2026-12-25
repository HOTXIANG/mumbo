import MumboCore
import SwiftUI
import UniformTypeIdentifiers

private struct MumboBookmarkJSONDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    var data: Data

    init(data: Data = Data()) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        self.data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

/// Page-scoped probe coordinator for `FavouriteServerListView`.
/// Holds all in-flight status probe tasks at the page level (never inside
/// `LazyVStack` rows), cancels superseded requests on endpoint change or
/// disappearance, and isolates late responses with monotonic `probeGeneration`.
@MainActor
public final class FavouriteServerProbeViewModel: ObservableObject {
    public typealias ProbeHandler = @Sendable (URL) async throws -> MumboStatusProbeResult

    @Published public private(set) var resultsByID: [UUID: MumboStatusProbeResult] = [:]
    @Published public private(set) var failedIDs: Set<UUID> = []
    @Published public private(set) var probingIDs: Set<UUID> = []

    private var tasksByID: [UUID: Task<Void, Never>] = [:]
    private var endpointByID: [UUID: String] = [:]
    private var generationByID: [UUID: UInt64] = [:]
    private let probeHandler: ProbeHandler

    public init(
        probeHandler: @escaping ProbeHandler = { url in
            try await MumboAPIClient(baseURL: url).probeStatus()
        }
    ) {
        self.probeHandler = probeHandler
    }

    public func currentGeneration(for bookmarkID: UUID) -> UInt64 {
        generationByID[bookmarkID] ?? 0
    }

    public func activeTaskCount() -> Int {
        tasksByID.count
    }

    public func probeAll(bookmarks: [MumboServerBookmark]) {
        let validIDs = Set(bookmarks.map(\.id))
        pruneRemovedBookmarks(keeping: validIDs)
        for bookmark in bookmarks {
            probeBookmark(bookmark)
        }
    }

    /// Cancels probes for deleted bookmarks and re-probes any bookmark whose endpoint changed.
    public func syncBookmarks(_ bookmarks: [MumboServerBookmark]) {
        let validIDs = Set(bookmarks.map(\.id))
        pruneRemovedBookmarks(keeping: validIDs)
        for bookmark in bookmarks {
            let normalized = Self.normalizeEndpoint(bookmark.baseURLString)
            if let previous = endpointByID[bookmark.id], previous != normalized {
                probeBookmark(bookmark)
            }
        }
    }

    public func probeBookmark(_ bookmark: MumboServerBookmark) {
        let id = bookmark.id
        let normalized = Self.normalizeEndpoint(bookmark.baseURLString)
        let endpointChanged = endpointByID[id] != normalized

        // Always cancel any prior task for this bookmark and advance its generation.
        tasksByID[id]?.cancel()
        tasksByID.removeValue(forKey: id)
        let nextGeneration = (generationByID[id] ?? 0) &+ 1
        generationByID[id] = nextGeneration
        endpointByID[id] = normalized

        if endpointChanged {
            resultsByID.removeValue(forKey: id)
            failedIDs.remove(id)
        }

        guard let url = URL(string: normalized),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil else {
            probingIDs.remove(id)
            resultsByID.removeValue(forKey: id)
            failedIDs.insert(id)
            return
        }

        probingIDs.insert(id)
        let handler = self.probeHandler
        let task = Task { [weak self] in
            do {
                let result = try await handler(url)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard let self else { return }
                    guard self.generationByID[id] == nextGeneration,
                          self.endpointByID[id] == normalized else {
                        return
                    }
                    self.tasksByID.removeValue(forKey: id)
                    self.probingIDs.remove(id)
                    self.resultsByID[id] = result
                    self.failedIDs.remove(id)
                }
            } catch is CancellationError {
                await MainActor.run {
                    guard let self, self.generationByID[id] == nextGeneration else { return }
                    self.tasksByID.removeValue(forKey: id)
                    self.probingIDs.remove(id)
                }
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard let self else { return }
                    guard self.generationByID[id] == nextGeneration,
                          self.endpointByID[id] == normalized else {
                        return
                    }
                    self.tasksByID.removeValue(forKey: id)
                    self.probingIDs.remove(id)
                    self.resultsByID.removeValue(forKey: id)
                    self.failedIDs.insert(id)
                }
            }
        }
        tasksByID[id] = task
    }

    public func cancelAll() {
        for (id, task) in tasksByID {
            task.cancel()
            generationByID[id] = (generationByID[id] ?? 0) &+ 1
        }
        tasksByID.removeAll()
        probingIDs.removeAll()
    }

    private func pruneRemovedBookmarks(keeping validIDs: Set<UUID>) {
        let removedIDs = Set(endpointByID.keys)
            .union(tasksByID.keys)
            .union(resultsByID.keys)
            .union(failedIDs)
            .subtracting(validIDs)
        for id in removedIDs {
            tasksByID[id]?.cancel()
            tasksByID.removeValue(forKey: id)
            generationByID[id] = (generationByID[id] ?? 0) &+ 1
            endpointByID.removeValue(forKey: id)
            resultsByID.removeValue(forKey: id)
            failedIDs.remove(id)
            probingIDs.remove(id)
        }
    }

    private static func normalizeEndpoint(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// NeoMumble-styled Favourite Server list with lifecycle-isolated `/api/v1/status`
/// latency/user probes and CRUD sheets.
public struct FavouriteServerListView: View {
    @ObservedObject var store: MumboSessionStore
    @Environment(\.dismiss) private var dismiss

    @StateObject private var probeModel = FavouriteServerProbeViewModel()
    @State private var showingAddSheet = false
    @State private var editingBookmark: MumboServerBookmark?
    @State private var bookmarkPendingDelete: MumboServerBookmark?
    @State private var exportDocument: MumboBookmarkJSONDocument?
    @State private var showingExporter = false
    @State private var showingImporter = false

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
                            let probe = probeModel.resultsByID[bookmark.id]
                            FavouriteServerRowView(
                                bookmark: bookmark,
                                latencyMs: probe?.rttMs,
                                pingFailed: probeModel.failedIDs.contains(bookmark.id),
                                publicStatus: probe?.status,
                                isReusedConnection: probe?.isReusedConnection,
                                handshakeMs: probe?.handshakeMs,
                                onConnect: {
                                    InteractionFeedback.action()
                                    probeModel.cancelAll()
                                    dismiss()
                                    Task { await store.connect(to: bookmark) }
                                },
                                onEdit: {
                                    editingBookmark = bookmark
                                },
                                onDelete: {
                                    bookmarkPendingDelete = bookmark
                                }
                            )
                        }
                    }
                }
                .padding(16)
            }
            .mumboScrollEdgeEffect(edges: [.top, .bottom], style: .soft, hasContent: !store.bookmarks.isEmpty)
            .background(Color.secondarySystemBackground)
            .navigationTitle("Favourite Servers")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") {
                        probeModel.cancelAll()
                        dismiss()
                    }
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    Button {
                        showingImporter = true
                    } label: {
                        Label("Import JSON", systemImage: "square.and.arrow.down")
                    }
                    .help("Import bookmarks from JSON")
                    Button {
                        do {
                            exportDocument = MumboBookmarkJSONDocument(data: try store.exportBookmarksJSON())
                            showingExporter = true
                        } catch {
                            store.showToast("Export failed: \(error.localizedDescription)", type: .error)
                        }
                    } label: {
                        Label("Export JSON", systemImage: "square.and.arrow.up")
                    }
                    .help("Export bookmarks to secret-free JSON")
                    .disabled(store.bookmarks.isEmpty)
                    Button {
                        probeModel.probeAll(bookmarks: store.bookmarks)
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
            .fileExporter(
                isPresented: $showingExporter,
                document: exportDocument,
                contentType: .json,
                defaultFilename: "mumbo-bookmarks.json"
            ) { result in
                exportDocument = nil
                switch result {
                case .success:
                    store.showToast("Bookmarks exported", type: .success)
                case let .failure(error):
                    store.showToast("Export failed: \(error.localizedDescription)", type: .error)
                }
            }
            .fileImporter(
                isPresented: $showingImporter,
                allowedContentTypes: [.json],
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case let .success(urls):
                    guard let url = urls.first else { return }
                    let accessing = url.startAccessingSecurityScopedResource()
                    defer {
                        if accessing {
                            url.stopAccessingSecurityScopedResource()
                        }
                    }
                    do {
                        let data = try Data(contentsOf: url)
                        let count = try store.importBookmarksJSON(data, mergeStrategy: .merge)
                        probeModel.probeAll(bookmarks: store.bookmarks)
                        store.showToast("Imported \(count) bookmark\(count == 1 ? "" : "s")", type: .success)
                    } catch {
                        store.showToast("Import failed: \(error.localizedDescription)", type: .error)
                    }
                case let .failure(error):
                    store.showToast("Import failed: \(error.localizedDescription)", type: .error)
                }
            }
            .alert(
                "Delete Server?",
                isPresented: Binding(
                    get: { bookmarkPendingDelete != nil },
                    set: { if !$0 { bookmarkPendingDelete = nil } }
                ),
                presenting: bookmarkPendingDelete
            ) { bookmark in
                Button("Delete", role: .destructive) {
                    bookmarkPendingDelete = nil
                    InteractionFeedback.cancel()
                    store.deleteBookmark(id: bookmark.id)
                    probeModel.syncBookmarks(store.bookmarks)
                }
                Button("Cancel", role: .cancel) {
                    bookmarkPendingDelete = nil
                }
            } message: { bookmark in
                Text("Remove \"\(bookmark.name)\" from Favourite Servers?")
            }
            .task {
                probeModel.probeAll(bookmarks: store.bookmarks)
            }
            .onChange(of: store.bookmarks) { _, updated in
                probeModel.syncBookmarks(updated)
            }
            .onDisappear {
                probeModel.cancelAll()
            }
            .sheet(isPresented: $showingAddSheet) {
                ServerBookmarkEditorView { bookmark in
                    store.addBookmark(bookmark)
                    probeModel.probeBookmark(bookmark)
                }
            }
            .sheet(item: $editingBookmark) { bookmark in
                ServerBookmarkEditorView(bookmark: bookmark) { updated in
                    store.updateBookmark(updated)
                    probeModel.probeBookmark(updated)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 420)
        #endif
    }
}

public struct FavouriteServerRowView: View {
    public let bookmark: MumboServerBookmark
    public let latencyMs: Int?
    public let pingFailed: Bool
    public let publicStatus: MumboPublicStatus?
    public let isReusedConnection: Bool?
    public let handshakeMs: Int?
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
    private let usersFontSize: CGFloat = 11
    #else
    private let rowHStackSpacing: CGFloat = 16
    private let rowVStackSpacing: CGFloat = 4
    private let rowHorizontalPadding: CGFloat = 20
    private let rowVerticalPadding: CGFloat = 16
    private let rowCornerRadius: CGFloat = 27
    private let titleFontSize: CGFloat = 17
    private let hostFontSize: CGFloat = 14
    private let usernameFontSize: CGFloat = 12
    private let pingFontSize: CGFloat = 14
    private let usersFontSize: CGFloat = 13
    #endif

    public init(
        bookmark: MumboServerBookmark,
        latencyMs: Int? = nil,
        pingFailed: Bool = false,
        publicStatus: MumboPublicStatus? = nil,
        isReusedConnection: Bool? = nil,
        handshakeMs: Int? = nil,
        onConnect: @escaping () -> Void,
        onEdit: @escaping () -> Void,
        onDelete: @escaping () -> Void
    ) {
        self.bookmark = bookmark
        self.latencyMs = latencyMs
        self.pingFailed = pingFailed
        self.publicStatus = publicStatus
        self.isReusedConnection = isReusedConnection
        self.handshakeMs = handshakeMs
        self.onConnect = onConnect
        self.onEdit = onEdit
        self.onDelete = onDelete
    }

    public static func latencyColor(latencyMs: Int?, pingFailed: Bool) -> Color {
        if pingFailed { return .red }
        guard let latencyMs else { return .secondary }
        switch MumboLatencyTier.classify(latencyMs: latencyMs) {
        case .good:
            return .green
        case .fair:
            return .yellow
        case .poor, .unreachable:
            return .red
        }
    }

    private var pingColor: Color {
        Self.latencyColor(latencyMs: latencyMs, pingFailed: pingFailed)
    }

    private var pingLabel: String {
        if pingFailed { return "Offline" }
        guard let latencyMs else { return "…" }
        return "\(latencyMs) ms"
    }

    private var connectionHint: String? {
        guard !pingFailed, latencyMs != nil, let isReusedConnection else { return nil }
        if isReusedConnection {
            return "reused"
        }
        if let handshakeMs {
            return "init (\(handshakeMs)ms hs)"
        }
        return "init"
    }

    private var usersLabel: String? {
        guard let activeUsers = publicStatus?.activeUsers else { return nil }
        let maxUsers = publicStatus?.maxUsers ?? 0
        if maxUsers > 0 {
            return "\(activeUsers)/\(maxUsers)"
        }
        return "\(activeUsers)"
    }

    private var usersColor: Color {
        publicStatus?.isFull == true ? .red : .secondary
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

                    VStack(alignment: .trailing, spacing: 2) {
                        HStack(spacing: 4) {
                            Text(pingLabel)
                                .font(.system(size: pingFontSize, weight: .bold).monospacedDigit())
                                .foregroundStyle(pingColor)
                            Image(systemName: "network")
                                .font(.system(size: 12))
                                .foregroundStyle(pingColor)
                        }
                        .fixedSize(horizontal: true, vertical: false)

                        HStack(spacing: 6) {
                            if let connectionHint {
                                Text(connectionHint)
                                    .font(.system(size: 10).monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .help(isReusedConnection == true
                                        ? "Measured on a reused HTTP keep-alive connection"
                                        : "First probe includes TCP/TLS handshake overhead")
                            }
                            if let usersLabel {
                                HStack(spacing: 2) {
                                    Image(systemName: "person.2.fill")
                                        .font(.system(size: 9))
                                    Text(usersLabel)
                                        .font(.system(size: usersFontSize, weight: publicStatus?.isFull == true ? .semibold : .regular).monospacedDigit())
                                }
                                .foregroundStyle(usersColor)
                            }
                        }
                    }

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
