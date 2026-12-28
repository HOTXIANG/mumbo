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

/// Page-scoped probe coordinator for `FavouriteServerListView` and `WelcomeView`.
/// Holds all in-flight status probe tasks at the page level (never inside
/// `LazyVStack` rows), deduplicates identical normalized server URLs across
/// saved bookmarks and recent servers, cancels superseded requests on endpoint
/// change or disappearance, and isolates late responses with monotonic
/// per-target generations.
@MainActor
public final class FavouriteServerProbeViewModel: ObservableObject {
    public typealias ProbeHandler = @Sendable (URL) async throws -> MumboStatusProbeResult

    public enum ProbeTargetKey: Hashable, Sendable {
        case bookmark(UUID)
        case recent(String)
    }

    private struct InFlightProbe {
        let endpointKey: String
        let task: Task<Void, Never>
        var subscribers: Set<ProbeTargetKey>
    }

    @Published public private(set) var resultsByID: [UUID: MumboStatusProbeResult] = [:]
    @Published public private(set) var failedIDs: Set<UUID> = []
    @Published public private(set) var probingIDs: Set<UUID> = []

    @Published public private(set) var recentResultsByID: [String: MumboStatusProbeResult] = [:]
    @Published public private(set) var recentFailedIDs: Set<String> = []
    @Published public private(set) var recentProbingIDs: Set<String> = []

    private var inFlightByToken: [UUID: InFlightProbe] = [:]
    private var activeTokenByTarget: [ProbeTargetKey: UUID] = [:]
    private var endpointByTarget: [ProbeTargetKey: String] = [:]
    private var generationByTarget: [ProbeTargetKey: UInt64] = [:]
    private let probeHandler: ProbeHandler

    public init(
        probeHandler: @escaping ProbeHandler = { url in
            try await MumboAPIClient(baseURL: url).probeStatus()
        }
    ) {
        self.probeHandler = probeHandler
    }

    /// Deterministic namespace-prefixed key for a saved bookmark.
    public static func bookmarkProbeKey(for bookmarkID: UUID) -> String {
        "bookmark:\(bookmarkID.uuidString)"
    }

    /// Deterministic namespace-prefixed key for a recent server entry.
    /// Avoids calling `MumboRecentServer.asBookmark()` (which mints a random `UUID`)
    /// and never collides with bookmark `UUID` strings.
    public static func recentProbeKey(for recent: MumboRecentServer) -> String {
        recentProbeKey(forRecentID: recent.id)
    }

    public static func recentProbeKey(forRecentID recentID: String) -> String {
        "recent:\(recentID)"
    }

    public func currentGeneration(for bookmarkID: UUID) -> UInt64 {
        generationByTarget[.bookmark(bookmarkID)] ?? 0
    }

    public func currentGeneration(for recent: MumboRecentServer) -> UInt64 {
        generationByTarget[.recent(Self.recentProbeKey(for: recent))] ?? 0
    }

    public func currentGeneration(forRecentID recentID: String) -> UInt64 {
        generationByTarget[.recent(Self.recentProbeKey(forRecentID: recentID))] ?? 0
    }

    public func probeResult(for recent: MumboRecentServer) -> MumboStatusProbeResult? {
        recentResultsByID[Self.recentProbeKey(for: recent)]
    }

    public func isFailed(for recent: MumboRecentServer) -> Bool {
        recentFailedIDs.contains(Self.recentProbeKey(for: recent))
    }

    public func isProbing(for recent: MumboRecentServer) -> Bool {
        recentProbingIDs.contains(Self.recentProbeKey(for: recent))
    }

    public func activeTaskCount() -> Int {
        inFlightByToken.count
    }

    public func probeAll(bookmarks: [MumboServerBookmark]) {
        let validIDs = Set(bookmarks.map(\.id))
        pruneRemovedBookmarks(keeping: validIDs)
        probeBatch(bookmarks.map { (.bookmark($0.id), $0.baseURLString) })
    }

    /// Probes both saved bookmarks and recent servers while deduplicating
    /// identical normalized endpoints into a single HTTP request per refresh cycle.
    public func probeAll(bookmarks: [MumboServerBookmark], recentServers: [MumboRecentServer]) {
        pruneRemovedBookmarks(keeping: Set(bookmarks.map(\.id)))
        pruneRemovedRecents(keeping: Set(recentServers.map(Self.recentProbeKey(for:))))
        var targets: [(ProbeTargetKey, String)] = bookmarks.map { (.bookmark($0.id), $0.baseURLString) }
        targets.append(contentsOf: recentServers.map { (.recent(Self.recentProbeKey(for: $0)), $0.baseURLString) })
        probeBatch(targets)
    }

    public func probeRecentServers(_ recentServers: [MumboRecentServer]) {
        pruneRemovedRecents(keeping: Set(recentServers.map(Self.recentProbeKey(for:))))
        probeBatch(recentServers.map { (.recent(Self.recentProbeKey(for: $0)), $0.baseURLString) })
    }

    /// Cancels probes for deleted bookmarks and re-probes any bookmark whose endpoint changed.
    public func syncBookmarks(_ bookmarks: [MumboServerBookmark]) {
        let validIDs = Set(bookmarks.map(\.id))
        pruneRemovedBookmarks(keeping: validIDs)
        let changed = bookmarks.filter { bookmark in
            let normalized = Self.normalizeEndpointKey(bookmark.baseURLString)
            guard let previous = endpointByTarget[.bookmark(bookmark.id)] else { return false }
            return previous != normalized
        }
        if !changed.isEmpty {
            probeBatch(changed.map { (.bookmark($0.id), $0.baseURLString) })
        }
    }

    /// Cancels probes for deleted recent servers and re-probes any entry whose endpoint changed.
    public func syncRecentServers(_ recentServers: [MumboRecentServer]) {
        let validKeys = Set(recentServers.map(Self.recentProbeKey(for:)))
        pruneRemovedRecents(keeping: validKeys)
        let changed = recentServers.filter { recent in
            let key = Self.recentProbeKey(for: recent)
            let normalized = Self.normalizeEndpointKey(recent.baseURLString)
            guard let previous = endpointByTarget[.recent(key)] else { return false }
            return previous != normalized
        }
        if !changed.isEmpty {
            probeBatch(changed.map { (.recent(Self.recentProbeKey(for: $0)), $0.baseURLString) })
        }
    }

    public func probeBookmark(_ bookmark: MumboServerBookmark) {
        probeBatch([(.bookmark(bookmark.id), bookmark.baseURLString)])
    }

    public func probeRecent(_ recent: MumboRecentServer) {
        probeBatch([(.recent(Self.recentProbeKey(for: recent)), recent.baseURLString)])
    }

    public func cancelAll() {
        let tasks = inFlightByToken.values.map(\.task)
        inFlightByToken.removeAll()
        activeTokenByTarget.removeAll()
        for task in tasks {
            task.cancel()
        }
        let knownTargets = Set(endpointByTarget.keys).union(generationByTarget.keys)
        for target in knownTargets {
            generationByTarget[target] = (generationByTarget[target] ?? 0) &+ 1
        }
        probingIDs.removeAll()
        recentProbingIDs.removeAll()
    }

    private func probeBatch(_ rawTargets: [(ProbeTargetKey, String)]) {
        guard !rawTargets.isEmpty else { return }

        // Deduplicate duplicate target keys within one batch (last entry wins).
        var orderedTargets: [(ProbeTargetKey, String)] = []
        var indexByTarget: [ProbeTargetKey: Int] = [:]
        for entry in rawTargets {
            if let existingIndex = indexByTarget[entry.0] {
                orderedTargets[existingIndex] = entry
            } else {
                indexByTarget[entry.0] = orderedTargets.count
                orderedTargets.append(entry)
            }
        }

        var groupedByEndpoint: [String: (url: URL, members: [(ProbeTargetKey, UInt64)])] = [:]
        var endpointOrder: [String] = []

        for (target, rawURL) in orderedTargets {
            detachTarget(target)
            let nextGeneration = (generationByTarget[target] ?? 0) &+ 1
            generationByTarget[target] = nextGeneration

            guard let url = try? MumboServerURLNormalizer.normalize(rawURL) else {
                endpointByTarget[target] = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
                applyFailure(for: target)
                continue
            }

            let canonical = url.absoluteString
            if endpointByTarget[target] != canonical {
                clearState(for: target)
            }
            endpointByTarget[target] = canonical
            setProbing(true, for: target)

            if var existing = groupedByEndpoint[canonical] {
                existing.members.append((target, nextGeneration))
                groupedByEndpoint[canonical] = existing
            } else {
                groupedByEndpoint[canonical] = (url: url, members: [(target, nextGeneration)])
                endpointOrder.append(canonical)
            }
        }

        let handler = self.probeHandler
        for canonical in endpointOrder {
            guard let group = groupedByEndpoint[canonical] else { continue }
            let token = UUID()
            let members = group.members
            let url = group.url
            let subscribers = Set(members.map(\.0))

            let task = Task { [weak self] in
                do {
                    let result = try await handler(url)
                    guard !Task.isCancelled else { return }
                    await MainActor.run {
                        guard let self else { return }
                        self.inFlightByToken.removeValue(forKey: token)
                        for (target, generation) in members {
                            guard self.generationByTarget[target] == generation,
                                  self.endpointByTarget[target] == canonical else {
                                continue
                            }
                            if self.activeTokenByTarget[target] == token {
                                self.activeTokenByTarget.removeValue(forKey: target)
                            }
                            self.applyResult(result, for: target)
                        }
                    }
                } catch is CancellationError {
                    await MainActor.run {
                        guard let self else { return }
                        self.inFlightByToken.removeValue(forKey: token)
                        for (target, generation) in members {
                            guard self.generationByTarget[target] == generation else { continue }
                            if self.activeTokenByTarget[target] == token {
                                self.activeTokenByTarget.removeValue(forKey: target)
                            }
                            self.setProbing(false, for: target)
                        }
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    await MainActor.run {
                        guard let self else { return }
                        self.inFlightByToken.removeValue(forKey: token)
                        for (target, generation) in members {
                            guard self.generationByTarget[target] == generation,
                                  self.endpointByTarget[target] == canonical else {
                                continue
                            }
                            if self.activeTokenByTarget[target] == token {
                                self.activeTokenByTarget.removeValue(forKey: target)
                            }
                            self.applyFailure(for: target)
                        }
                    }
                }
            }

            inFlightByToken[token] = InFlightProbe(
                endpointKey: canonical,
                task: task,
                subscribers: subscribers
            )
            for (target, _) in members {
                activeTokenByTarget[target] = token
            }
        }
    }

    private func detachTarget(_ target: ProbeTargetKey) {
        guard let token = activeTokenByTarget.removeValue(forKey: target) else { return }
        guard var inFlight = inFlightByToken[token] else { return }
        inFlight.subscribers.remove(target)
        if inFlight.subscribers.isEmpty {
            inFlightByToken.removeValue(forKey: token)
            inFlight.task.cancel()
        } else {
            inFlightByToken[token] = inFlight
        }
    }

    private func pruneRemovedBookmarks(keeping validIDs: Set<UUID>) {
        var removed: Set<ProbeTargetKey> = []
        for target in allKnownTargets() {
            if case let .bookmark(id) = target, !validIDs.contains(id) {
                removed.insert(target)
            }
        }
        removeTargets(removed)
    }

    private func pruneRemovedRecents(keeping validKeys: Set<String>) {
        var removed: Set<ProbeTargetKey> = []
        for target in allKnownTargets() {
            if case let .recent(key) = target, !validKeys.contains(key) {
                removed.insert(target)
            }
        }
        removeTargets(removed)
    }

    private func allKnownTargets() -> Set<ProbeTargetKey> {
        var targets = Set(endpointByTarget.keys).union(activeTokenByTarget.keys)
        for id in resultsByID.keys { targets.insert(.bookmark(id)) }
        for id in failedIDs { targets.insert(.bookmark(id)) }
        for id in probingIDs { targets.insert(.bookmark(id)) }
        for key in recentResultsByID.keys { targets.insert(.recent(key)) }
        for key in recentFailedIDs { targets.insert(.recent(key)) }
        for key in recentProbingIDs { targets.insert(.recent(key)) }
        return targets
    }

    private func removeTargets(_ removed: Set<ProbeTargetKey>) {
        for target in removed {
            detachTarget(target)
            generationByTarget[target] = (generationByTarget[target] ?? 0) &+ 1
            endpointByTarget.removeValue(forKey: target)
            clearState(for: target)
        }
    }

    private func setProbing(_ isProbing: Bool, for target: ProbeTargetKey) {
        switch target {
        case let .bookmark(id):
            if isProbing {
                probingIDs.insert(id)
            } else {
                probingIDs.remove(id)
            }
        case let .recent(key):
            if isProbing {
                recentProbingIDs.insert(key)
            } else {
                recentProbingIDs.remove(key)
            }
        }
    }

    private func applyResult(_ result: MumboStatusProbeResult, for target: ProbeTargetKey) {
        switch target {
        case let .bookmark(id):
            probingIDs.remove(id)
            resultsByID[id] = result
            failedIDs.remove(id)
        case let .recent(key):
            recentProbingIDs.remove(key)
            recentResultsByID[key] = result
            recentFailedIDs.remove(key)
        }
    }

    private func applyFailure(for target: ProbeTargetKey) {
        switch target {
        case let .bookmark(id):
            probingIDs.remove(id)
            resultsByID.removeValue(forKey: id)
            failedIDs.insert(id)
        case let .recent(key):
            recentProbingIDs.remove(key)
            recentResultsByID.removeValue(forKey: key)
            recentFailedIDs.insert(key)
        }
    }

    private func clearState(for target: ProbeTargetKey) {
        switch target {
        case let .bookmark(id):
            probingIDs.remove(id)
            resultsByID.removeValue(forKey: id)
            failedIDs.remove(id)
        case let .recent(key):
            recentProbingIDs.remove(key)
            recentResultsByID.removeValue(forKey: key)
            recentFailedIDs.remove(key)
        }
    }

    private static func normalizeEndpointKey(_ raw: String) -> String {
        if let normalized = try? MumboServerURLNormalizer.canonicalKey(raw) {
            return normalized
        }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

enum ServerStatusLocalization {
    static func localized(_ key: String) -> String {
        NSLocalizedString(
            key,
            tableName: nil,
            bundle: MumboAssets.localizationBundle,
            value: key,
            comment: ""
        )
    }

    static func localizedOnlineUsersAccessibilityLabel(for status: MumboPublicStatus) -> String? {
        guard let activeUsers = status.activeUsers else { return nil }
        if let maxUsers = status.maxUsers, maxUsers > 0 {
            return String(
                format: localized("%lld of %lld online"),
                Int64(activeUsers),
                Int64(maxUsers)
            )
        }
        return String(
            format: localized("%lld online"),
            Int64(activeUsers)
        )
    }
}

/// Compact pre-connect online user count pill shared across Favourite Servers
/// and all Welcome Hub surfaces. Omits itself completely when `activeUsers == nil`.
struct ServerOnlineUsersPill: View {
    let status: MumboPublicStatus?
    var iconFontSize: CGFloat = 9
    var textFontSize: CGFloat = 11
    var spacing: CGFloat = 3
    var showCapsuleBackground: Bool = false

    var body: some View {
        if let status,
           let badge = status.formattedOnlineUsersBadge,
           let accessibilityLabel = ServerStatusLocalization.localizedOnlineUsersAccessibilityLabel(for: status) {
            let tint: Color = status.isFull ? .red : .secondary
            let content = HStack(spacing: spacing) {
                Image(systemName: "person.2.fill")
                    .font(.system(size: iconFontSize))
                Text(badge)
                    .font(.system(size: textFontSize, weight: status.isFull ? .semibold : .regular).monospacedDigit())
            }
            .foregroundStyle(tint)
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityLabel)

            if showCapsuleBackground {
                content
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(tint.opacity(status.isFull ? 0.14 : 0.10), in: Capsule())
            } else {
                content
            }
        }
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
        publicStatus?.formattedOnlineUsersBadge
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
                            if usersLabel != nil {
                                ServerOnlineUsersPill(
                                    status: publicStatus,
                                    iconFontSize: 9,
                                    textFontSize: usersFontSize,
                                    spacing: 2,
                                    showCapsuleBackground: false
                                )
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
