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
    public typealias HealthProbeHandler = @Sendable (URL) async throws -> MumboHealthProbeResult
    public typealias NowProvider = @Sendable () -> ContinuousClock.Instant

    public nonisolated static let defaultHealthPingInterval: Duration = .seconds(1)
    public nonisolated static let defaultStatusRefreshInterval: Duration = .seconds(30)
    public nonisolated static let defaultRecoveryCooldown: Duration = .seconds(5)

    public enum ProbeTargetKey: Hashable, Sendable {
        case bookmark(UUID)
        case recent(String)
    }

    private struct InFlightProbe {
        let endpointKey: String
        let isHealthProbe: Bool
        let cancel: () -> Void
        var subscribers: Set<ProbeTargetKey>
    }

    @Published public private(set) var resultsByID: [UUID: MumboStatusProbeResult] = [:]
    @Published public private(set) var healthResultsByID: [UUID: MumboHealthProbeResult] = [:]
    @Published public private(set) var failedIDs: Set<UUID> = []
    @Published public private(set) var probingIDs: Set<UUID> = []

    @Published public private(set) var recentResultsByID: [String: MumboStatusProbeResult] = [:]
    @Published public private(set) var recentHealthResultsByID: [String: MumboHealthProbeResult] = [:]
    @Published public private(set) var recentFailedIDs: Set<String> = []
    @Published public private(set) var recentProbingIDs: Set<String> = []

    private var inFlightByToken: [UUID: InFlightProbe] = [:]
    private var activeTokenByTarget: [ProbeTargetKey: UUID] = [:]
    private var endpointByTarget: [ProbeTargetKey: String] = [:]
    private var generationByTarget: [ProbeTargetKey: UInt64] = [:]
    private var lastRecoveryRefreshByEndpoint: [String: ContinuousClock.Instant] = [:]
    private var pendingRecoveryEndpoints: Set<String> = []
    private var status404Endpoints: Set<String> = []
    private var healthPingTask: Task<Void, Never>?
    private var statusRefreshTask: Task<Void, Never>?
    private let probeHandler: ProbeHandler
    private let healthProbeHandler: HealthProbeHandler
    private let recoveryCooldown: Duration
    private let nowProvider: NowProvider
    var onRecoveryStatusUpdated: (@MainActor (String, MumboStatusProbeResult) -> Void)?

    public var isHealthPingActive: Bool {
        healthPingTask != nil
    }

    public var isStatusRefreshActive: Bool {
        statusRefreshTask != nil
    }

    public init(
        probeHandler: @escaping ProbeHandler = { url in
            try await MumboAPIClient(baseURL: url).probeStatus()
        },
        healthProbeHandler: @escaping HealthProbeHandler = { url in
            try await MumboAPIClient(baseURL: url).probeHealthz()
        },
        recoveryCooldown: Duration = FavouriteServerProbeViewModel.defaultRecoveryCooldown,
        nowProvider: @escaping NowProvider = { ContinuousClock.now }
    ) {
        self.probeHandler = probeHandler
        self.healthProbeHandler = healthProbeHandler
        self.recoveryCooldown = recoveryCooldown
        self.nowProvider = nowProvider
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

    public func latencyMs(for bookmarkID: UUID) -> Int? {
        healthResultsByID[bookmarkID]?.rttMs ?? resultsByID[bookmarkID]?.rttMs
    }

    public func isReusedConnection(for bookmarkID: UUID) -> Bool? {
        healthResultsByID[bookmarkID]?.isReusedConnection ?? resultsByID[bookmarkID]?.isReusedConnection
    }

    public func handshakeMs(for bookmarkID: UUID) -> Int? {
        if let health = healthResultsByID[bookmarkID] {
            return health.handshakeMs
        }
        return resultsByID[bookmarkID]?.handshakeMs
    }

    public func latencyMs(for recent: MumboRecentServer) -> Int? {
        let key = Self.recentProbeKey(for: recent)
        return recentHealthResultsByID[key]?.rttMs ?? recentResultsByID[key]?.rttMs
    }

    public func isReusedConnection(for recent: MumboRecentServer) -> Bool? {
        let key = Self.recentProbeKey(for: recent)
        return recentHealthResultsByID[key]?.isReusedConnection ?? recentResultsByID[key]?.isReusedConnection
    }

    public func handshakeMs(for recent: MumboRecentServer) -> Int? {
        let key = Self.recentProbeKey(for: recent)
        if let health = recentHealthResultsByID[key] {
            return health.handshakeMs
        }
        return recentResultsByID[key]?.handshakeMs
    }

    public func publicStatus(forCanonicalURL canonicalURL: String) -> MumboPublicStatus? {
        for (target, endpoint) in endpointByTarget where endpoint == canonicalURL {
            switch target {
            case let .bookmark(id):
                if let status = resultsByID[id]?.status { return status }
            case let .recent(key):
                if let status = recentResultsByID[key]?.status { return status }
            }
        }
        return nil
    }

    /// Reserves a recovery `GET /api/v1/status` refresh slot for `canonicalURL`
    /// if at least `cooldown` (default `5 s`) has elapsed since the previous recovery.
    @discardableResult
    public func claimRecoveryRefresh(
        forCanonicalURL canonicalURL: String,
        now: ContinuousClock.Instant? = nil,
        cooldown: Duration? = nil
    ) -> Bool {
        let effectiveNow = now ?? nowProvider()
        let effectiveCooldown = cooldown ?? recoveryCooldown
        if let last = lastRecoveryRefreshByEndpoint[canonicalURL],
           last.duration(to: effectiveNow) < effectiveCooldown {
            return false
        }
        lastRecoveryRefreshByEndpoint[canonicalURL] = effectiveNow
        return true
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

    public func probeAll(bookmarks: [MumboServerBookmark], silent: Bool = false) {
        let validIDs = Set(bookmarks.map(\.id))
        pruneRemovedBookmarks(keeping: validIDs)
        probeBatch(bookmarks.map { (.bookmark($0.id), $0.baseURLString) }, silent: silent)
    }

    /// Probes both saved bookmarks and recent servers while deduplicating
    /// identical normalized endpoints into a single HTTP request per refresh cycle.
    public func probeAll(
        bookmarks: [MumboServerBookmark],
        recentServers: [MumboRecentServer],
        silent: Bool = false
    ) {
        pruneRemovedBookmarks(keeping: Set(bookmarks.map(\.id)))
        pruneRemovedRecents(keeping: Set(recentServers.map(Self.recentProbeKey(for:))))
        var targets: [(ProbeTargetKey, String)] = bookmarks.map { (.bookmark($0.id), $0.baseURLString) }
        targets.append(contentsOf: recentServers.map { (.recent(Self.recentProbeKey(for: $0)), $0.baseURLString) })
        probeBatch(targets, silent: silent)
    }

    /// Silently probes `GET /healthz` across saved bookmarks, recent servers, and optional
    /// additional URLs (such as Quick Connect), deduplicating identical canonical URLs into
    /// a single request per tick while preserving prior `MumboPublicStatus` payloads and
    /// triggering cooldown-guarded `/api/v1/status` recovery on `offline -> online` transitions.
    /// Never inserts targets into `probingIDs` or `recentProbingIDs`.
    @discardableResult
    public func probeHealthzAll(
        bookmarks: [MumboServerBookmark],
        recentServers: [MumboRecentServer] = [],
        additionalURLs: [String] = [],
        additionalHealthProbeHandler: HealthProbeHandler? = nil,
        now: ContinuousClock.Instant? = nil,
        cooldown: Duration? = nil
    ) async -> [String: Result<MumboHealthProbeResult, Error>] {
        pruneRemovedBookmarks(keeping: Set(bookmarks.map(\.id)))
        pruneRemovedRecents(keeping: Set(recentServers.map(Self.recentProbeKey(for:))))

        var rawTargets: [(ProbeTargetKey, String)] = bookmarks.map { (.bookmark($0.id), $0.baseURLString) }
        rawTargets.append(contentsOf: recentServers.map { (.recent(Self.recentProbeKey(for: $0)), $0.baseURLString) })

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

        let activeEndpointKeys = Set(inFlightByToken.values.map(\.endpointKey))
        var groupedByEndpoint: [String: (url: URL, members: [(ProbeTargetKey, UInt64)], hasAdditional: Bool)] = [:]
        var endpointOrder: [String] = []

        for (target, rawURL) in orderedTargets {
            guard let url = try? MumboServerURLNormalizer.normalize(rawURL) else {
                let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
                if endpointByTarget[target] != trimmed {
                    detachTarget(target)
                    generationByTarget[target] = (generationByTarget[target] ?? 0) &+ 1
                    endpointByTarget[target] = trimmed
                    applyFailure(for: target)
                } else if !isFailed(for: target) {
                    applyFailure(for: target)
                }
                continue
            }

            let canonical = url.absoluteString
            if let previous = endpointByTarget[target], previous != canonical {
                detachTarget(target)
                clearState(for: target)
            }
            // Skip targets that already have an in-flight status or health probe so silent
            // 1 s ticks never cancel slower initial/manual `/api/v1/status` requests.
            if activeTokenByTarget[target] != nil {
                continue
            }
            if activeEndpointKeys.contains(canonical) {
                continue
            }

            let nextGeneration = (generationByTarget[target] ?? 0) &+ 1
            generationByTarget[target] = nextGeneration
            endpointByTarget[target] = canonical

            if var existing = groupedByEndpoint[canonical] {
                existing.members.append((target, nextGeneration))
                groupedByEndpoint[canonical] = existing
            } else {
                groupedByEndpoint[canonical] = (url: url, members: [(target, nextGeneration)], hasAdditional: false)
                endpointOrder.append(canonical)
            }
        }

        for rawAdditional in additionalURLs {
            guard let url = try? MumboServerURLNormalizer.normalize(rawAdditional) else { continue }
            let canonical = url.absoluteString
            if activeEndpointKeys.contains(canonical) {
                continue
            }
            if var existing = groupedByEndpoint[canonical] {
                existing.hasAdditional = true
                groupedByEndpoint[canonical] = existing
            } else {
                groupedByEndpoint[canonical] = (url: url, members: [], hasAdditional: true)
                endpointOrder.append(canonical)
            }
        }

        guard !endpointOrder.isEmpty else { return [:] }

        let primaryHandler = self.healthProbeHandler
        let tickNow = now ?? nowProvider()
        let effectiveCooldown = cooldown ?? recoveryCooldown

        var pendingTasks: [(canonical: String, token: UUID, members: [(ProbeTargetKey, UInt64)], task: Task<Result<MumboHealthProbeResult, Error>, Never>)] = []
        pendingTasks.reserveCapacity(endpointOrder.count)

        for canonical in endpointOrder {
            guard let group = groupedByEndpoint[canonical] else { continue }
            let token = UUID()
            let members = group.members
            let subscribers = Set(members.map(\.0))
            let url = group.url
            let handler: HealthProbeHandler = (members.isEmpty && group.hasAdditional)
                ? (additionalHealthProbeHandler ?? primaryHandler)
                : primaryHandler

            let workTask = Task<Result<MumboHealthProbeResult, Error>, Never> {
                do {
                    return .success(try await handler(url))
                } catch {
                    return .failure(error)
                }
            }
            inFlightByToken[token] = InFlightProbe(
                endpointKey: canonical,
                isHealthProbe: true,
                cancel: { workTask.cancel() },
                subscribers: subscribers
            )
            for (target, _) in members {
                activeTokenByTarget[target] = token
            }
            pendingTasks.append((canonical: canonical, token: token, members: members, task: workTask))
        }

        let tasksSnapshot = pendingTasks
        var outcomes: [String: Result<MumboHealthProbeResult, Error>] = [:]
        outcomes.reserveCapacity(tasksSnapshot.count)

        await withTaskCancellationHandler {
            for entry in tasksSnapshot {
                let outcome = await entry.task.value
                self.inFlightByToken.removeValue(forKey: entry.token)

                let isCancelled: Bool = {
                    if Task.isCancelled { return true }
                    if case let .failure(error) = outcome {
                        return error is CancellationError || (error as? URLError)?.code == .cancelled
                    }
                    return false
                }()

                guard !isCancelled else {
                    for (target, generation) in entry.members {
                        guard self.generationByTarget[target] == generation else { continue }
                        if self.activeTokenByTarget[target] == entry.token {
                            self.activeTokenByTarget.removeValue(forKey: target)
                        }
                    }
                    continue
                }

                outcomes[entry.canonical] = outcome
                var recoveryTargets: [ProbeTargetKey] = []

                for (target, generation) in entry.members {
                    guard self.generationByTarget[target] == generation,
                          self.endpointByTarget[target] == entry.canonical else {
                        continue
                    }
                    if self.activeTokenByTarget[target] == entry.token {
                        self.activeTokenByTarget.removeValue(forKey: target)
                    }
                    switch outcome {
                    case let .success(health):
                        let recovered = self.applyHealthResult(health, for: target)
                        if recovered || self.pendingRecoveryEndpoints.contains(entry.canonical) {
                            recoveryTargets.append(target)
                        }
                    case .failure:
                        self.applyFailure(for: target)
                    }
                }

                if !recoveryTargets.isEmpty, !self.status404Endpoints.contains(entry.canonical) {
                    if self.claimRecoveryRefresh(forCanonicalURL: entry.canonical, now: tickNow, cooldown: effectiveCooldown) {
                        self.pendingRecoveryEndpoints.remove(entry.canonical)
                        self.probeBatch(
                            recoveryTargets.map { ($0, entry.canonical) },
                            silent: true,
                            isRecovery: true
                        )
                    } else {
                        self.pendingRecoveryEndpoints.insert(entry.canonical)
                    }
                }
            }
        } onCancel: {
            for entry in tasksSnapshot {
                entry.task.cancel()
            }
        }

        return outcomes
    }

    /// Starts serial wait-after-complete `1 s` `/healthz` and `30 s` `/api/v1/status`
    /// foreground polling loops for `FavouriteServerListView`.
    public func startPeriodicProbing(
        bookmarksProvider: @escaping @MainActor () -> [MumboServerBookmark],
        recentServersProvider: @escaping @MainActor () -> [MumboRecentServer] = { [] },
        healthInterval: Duration = FavouriteServerProbeViewModel.defaultHealthPingInterval,
        statusInterval: Duration = FavouriteServerProbeViewModel.defaultStatusRefreshInterval
    ) {
        stopPeriodicProbing()
        healthPingTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: healthInterval)
                } catch {
                    return
                }
                guard !Task.isCancelled, let self else { return }
                let bookmarks = bookmarksProvider()
                let recents = recentServersProvider()
                guard !bookmarks.isEmpty || !recents.isEmpty else { continue }
                _ = await self.probeHealthzAll(bookmarks: bookmarks, recentServers: recents)
            }
        }
        statusRefreshTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: statusInterval)
                } catch {
                    return
                }
                guard !Task.isCancelled, let self else { return }
                let bookmarks = bookmarksProvider()
                let recents = recentServersProvider()
                guard !bookmarks.isEmpty || !recents.isEmpty else { continue }
                self.probeAll(bookmarks: bookmarks, recentServers: recents, silent: true)
            }
        }
    }

    public func stopPeriodicProbing() {
        healthPingTask?.cancel()
        healthPingTask = nil
        statusRefreshTask?.cancel()
        statusRefreshTask = nil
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
        stopPeriodicProbing()
        let cancels = inFlightByToken.values.map(\.cancel)
        inFlightByToken.removeAll()
        activeTokenByTarget.removeAll()
        for cancel in cancels {
            cancel()
        }
        let knownTargets = Set(endpointByTarget.keys).union(generationByTarget.keys)
        for target in knownTargets {
            generationByTarget[target] = (generationByTarget[target] ?? 0) &+ 1
        }
        probingIDs.removeAll()
        recentProbingIDs.removeAll()
    }

    private func probeBatch(
        _ rawTargets: [(ProbeTargetKey, String)],
        silent: Bool = false,
        isRecovery: Bool = false
    ) {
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
            if !silent || (!isRecovery && !hasPriorState(for: target)) {
                setProbing(true, for: target)
            }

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
                        self.status404Endpoints.remove(canonical)
                        self.pendingRecoveryEndpoints.remove(canonical)
                        var acceptedAny = false
                        for (target, generation) in members {
                            guard self.generationByTarget[target] == generation,
                                  self.endpointByTarget[target] == canonical else {
                                continue
                            }
                            if self.activeTokenByTarget[target] == token {
                                self.activeTokenByTarget.removeValue(forKey: target)
                            }
                            self.applyResult(result, for: target)
                            acceptedAny = true
                        }
                        if isRecovery && acceptedAny {
                            self.onRecoveryStatusUpdated?(canonical, result)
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
                } catch let apiError as MumboAPIError {
                    guard !Task.isCancelled else { return }
                    await MainActor.run {
                        guard let self else { return }
                        self.inFlightByToken.removeValue(forKey: token)
                        let is404: Bool = {
                            if case .httpError(statusCode: 404, _, _) = apiError { return true }
                            return false
                        }()
                        if isRecovery && is404 {
                            self.status404Endpoints.insert(canonical)
                            self.pendingRecoveryEndpoints.remove(canonical)
                            for (target, generation) in members {
                                guard self.generationByTarget[target] == generation,
                                      self.endpointByTarget[target] == canonical else {
                                    continue
                                }
                                if self.activeTokenByTarget[target] == token {
                                    self.activeTokenByTarget.removeValue(forKey: target)
                                }
                                self.setProbing(false, for: target)
                            }
                            return
                        }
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
                isHealthProbe: false,
                cancel: { task.cancel() },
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
            inFlight.cancel()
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
        for id in healthResultsByID.keys { targets.insert(.bookmark(id)) }
        for id in failedIDs { targets.insert(.bookmark(id)) }
        for id in probingIDs { targets.insert(.bookmark(id)) }
        for key in recentResultsByID.keys { targets.insert(.recent(key)) }
        for key in recentHealthResultsByID.keys { targets.insert(.recent(key)) }
        for key in recentFailedIDs { targets.insert(.recent(key)) }
        for key in recentProbingIDs { targets.insert(.recent(key)) }
        return targets
    }

    private func isFailed(for target: ProbeTargetKey) -> Bool {
        switch target {
        case let .bookmark(id): return failedIDs.contains(id)
        case let .recent(key): return recentFailedIDs.contains(key)
        }
    }

    private func hasPriorState(for target: ProbeTargetKey) -> Bool {
        switch target {
        case let .bookmark(id):
            return resultsByID[id] != nil || healthResultsByID[id] != nil || failedIDs.contains(id)
        case let .recent(key):
            return recentResultsByID[key] != nil || recentHealthResultsByID[key] != nil || recentFailedIDs.contains(key)
        }
    }

    private func removeTargets(_ removed: Set<ProbeTargetKey>) {
        var removedEndpoints: Set<String> = []
        for target in removed {
            detachTarget(target)
            generationByTarget[target] = (generationByTarget[target] ?? 0) &+ 1
            if let endpoint = endpointByTarget.removeValue(forKey: target) {
                removedEndpoints.insert(endpoint)
            }
            clearState(for: target)
        }
        guard !removedEndpoints.isEmpty else { return }
        let activeEndpoints = Set(endpointByTarget.values)
        for endpoint in removedEndpoints where !activeEndpoints.contains(endpoint) {
            lastRecoveryRefreshByEndpoint.removeValue(forKey: endpoint)
            pendingRecoveryEndpoints.remove(endpoint)
            status404Endpoints.remove(endpoint)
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
        let health = MumboHealthProbeResult(
            rttMs: result.rttMs,
            isReusedConnection: result.isReusedConnection,
            handshakeMs: result.handshakeMs
        )
        switch target {
        case let .bookmark(id):
            probingIDs.remove(id)
            if resultsByID[id] != result { resultsByID[id] = result }
            if healthResultsByID[id] != health { healthResultsByID[id] = health }
            failedIDs.remove(id)
        case let .recent(key):
            recentProbingIDs.remove(key)
            if recentResultsByID[key] != result { recentResultsByID[key] = result }
            if recentHealthResultsByID[key] != health { recentHealthResultsByID[key] = health }
            recentFailedIDs.remove(key)
        }
    }

    /// Updates RTT and connection-reuse metadata from `/healthz` while preserving any
    /// previously fetched `MumboPublicStatus`. Returns `true` when transitioning from
    /// offline (failed) back to online (healthy).
    private func applyHealthResult(_ result: MumboHealthProbeResult, for target: ProbeTargetKey) -> Bool {
        switch target {
        case let .bookmark(id):
            let wasFailed = failedIDs.contains(id)
            if wasFailed { failedIDs.remove(id) }
            if let existing = resultsByID[id] {
                let updated = MumboStatusProbeResult(
                    status: existing.status,
                    rttMs: result.rttMs,
                    isReusedConnection: result.isReusedConnection,
                    handshakeMs: result.handshakeMs
                )
                if resultsByID[id] != updated {
                    resultsByID[id] = updated
                }
            }
            if healthResultsByID[id] != result {
                healthResultsByID[id] = result
            }
            return wasFailed
        case let .recent(key):
            let wasFailed = recentFailedIDs.contains(key)
            if wasFailed { recentFailedIDs.remove(key) }
            if let existing = recentResultsByID[key] {
                let updated = MumboStatusProbeResult(
                    status: existing.status,
                    rttMs: result.rttMs,
                    isReusedConnection: result.isReusedConnection,
                    handshakeMs: result.handshakeMs
                )
                if recentResultsByID[key] != updated {
                    recentResultsByID[key] = updated
                }
            }
            if recentHealthResultsByID[key] != result {
                recentHealthResultsByID[key] = result
            }
            return wasFailed
        }
    }

    private func applyFailure(for target: ProbeTargetKey) {
        switch target {
        case let .bookmark(id):
            probingIDs.remove(id)
            resultsByID.removeValue(forKey: id)
            healthResultsByID.removeValue(forKey: id)
            failedIDs.insert(id)
        case let .recent(key):
            recentProbingIDs.remove(key)
            recentResultsByID.removeValue(forKey: key)
            recentHealthResultsByID.removeValue(forKey: key)
            recentFailedIDs.insert(key)
        }
    }

    private func clearState(for target: ProbeTargetKey) {
        switch target {
        case let .bookmark(id):
            probingIDs.remove(id)
            resultsByID.removeValue(forKey: id)
            healthResultsByID.removeValue(forKey: id)
            failedIDs.remove(id)
        case let .recent(key):
            recentProbingIDs.remove(key)
            recentResultsByID.removeValue(forKey: key)
            recentHealthResultsByID.removeValue(forKey: key)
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

/// NeoMumble-styled Favourite Server list with lifecycle-isolated two-tier
/// (`1 s` `/healthz` RTT + `30 s` `/api/v1/status` user counts) probes and CRUD sheets.
public struct FavouriteServerListView: View {
    @ObservedObject var store: MumboSessionStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    @StateObject private var probeModel = FavouriteServerProbeViewModel()
    @State private var isSheetVisible = false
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
                                latencyMs: probeModel.latencyMs(for: bookmark.id),
                                pingFailed: probeModel.failedIDs.contains(bookmark.id),
                                publicStatus: probe?.status,
                                isReusedConnection: probeModel.isReusedConnection(for: bookmark.id),
                                handshakeMs: probeModel.handshakeMs(for: bookmark.id),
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
            .onAppear {
                isSheetVisible = true
                if scenePhase == .active && !store.isLoading {
                    probeModel.probeAll(bookmarks: store.bookmarks)
                }
                reconcilePolling()
            }
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .active {
                    if isSheetVisible && !store.isLoading {
                        probeModel.probeAll(bookmarks: store.bookmarks, silent: true)
                    }
                    reconcilePolling()
                } else {
                    probeModel.cancelAll()
                }
            }
            .onChange(of: store.isLoading) { _, isLoading in
                if isLoading {
                    probeModel.cancelAll()
                } else {
                    reconcilePolling()
                }
            }
            .onChange(of: store.bookmarks) { _, updated in
                probeModel.syncBookmarks(updated)
            }
            .onDisappear {
                isSheetVisible = false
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

    private func reconcilePolling() {
        guard isSheetVisible, scenePhase == .active, !store.isLoading else {
            probeModel.stopPeriodicProbing()
            return
        }
        guard !probeModel.isHealthPingActive || !probeModel.isStatusRefreshActive else { return }
        probeModel.startPeriodicProbing(
            bookmarksProvider: { store.bookmarks },
            healthInterval: FavouriteServerProbeViewModel.defaultHealthPingInterval,
            statusInterval: FavouriteServerProbeViewModel.defaultStatusRefreshInterval
        )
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
