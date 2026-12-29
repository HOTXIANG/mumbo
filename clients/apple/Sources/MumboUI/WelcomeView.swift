import Combine
import MumboCore
import SwiftUI

enum WelcomeSection: String, Hashable, CaseIterable, Identifiable {
    case favourites
    case quickConnect
    case recent
    case audioSetup

    var id: String { rawValue }

    var title: String {
        switch self {
        case .favourites: return "Favourites"
        case .quickConnect: return "Quick Connect"
        case .recent: return "Recent"
        case .audioSetup: return "Microphone & Audio"
        }
    }

    var systemImage: String {
        switch self {
        case .favourites: return "star.fill"
        case .quickConnect: return "bolt.horizontal.fill"
        case .recent: return "clock.fill"
        case .audioSetup: return "waveform.badge.mic"
        }
    }
}

@MainActor
final class WelcomeHubState: ObservableObject {
    typealias QuickStatusProbeHandler = @Sendable (URL) async throws -> MumboStatusProbeResult
    typealias QuickHealthFallbackHandler = @Sendable (URL) async -> Int?
    typealias QuickHealthProbeHandler = @Sendable (URL) async throws -> MumboHealthProbeResult
    typealias NowProvider = @Sendable () -> ContinuousClock.Instant

    nonisolated static let defaultAutoRefreshInterval: Duration = .seconds(30)
    nonisolated static let defaultHealthPingInterval: Duration = .seconds(1)
    nonisolated static let defaultRecoveryCooldown: Duration = .seconds(5)

    @Published var selectedSection: WelcomeSection = .quickConnect
    @Published var quickURLString: String = MumboServerBookmark.localDevDefault.baseURLString {
        didSet {
            guard Self.normalizedQuickURLKey(oldValue) != Self.normalizedQuickURLKey(quickURLString) else {
                return
            }
            clearQuickProbeState()
        }
    }
    @Published var quickIdentity: String = MumboServerBookmark.localDevDefault.identity
    @Published var quickDisplayName: String = MumboServerBookmark.localDevDefault.displayName
    @Published var quickAuthMode: MumboBookmarkAuthMode = .guest
    @Published var quickPassword: String = ""
    @Published var quickRememberPassword: Bool = false
    @Published var isPinging: Bool = false
    @Published var quickLatencyMs: Int?
    @Published var quickPublicStatus: MumboPublicStatus?
    @Published var pingFailed: Bool = false
    @Published var showingFavouriteServers = false
    @Published var showingAddBookmark = false
    @Published var editingBookmark: MumboServerBookmark?
    @Published var bookmarkPendingDelete: MumboServerBookmark?
    @Published var accountConnectPromptBookmark: MumboServerBookmark?
    @Published var accountConnectPromptPassword: String = ""
    @Published var accountConnectPromptRemember: Bool = false
    @Published var showingVADOnboarding = false
    @Published var showingLogoutConfirmation = false
    @Published private var didSeedInitialSection = false

    let probeModel: FavouriteServerProbeViewModel

    private let quickStatusProbeHandler: QuickStatusProbeHandler
    private let quickHealthFallbackHandler: QuickHealthFallbackHandler?
    private let quickHealthProbeHandler: QuickHealthProbeHandler
    private let autoRefreshInterval: Duration
    private let healthPingInterval: Duration
    private let recoveryCooldown: Duration
    private let nowProvider: NowProvider

    private var quickProbeTask: Task<Void, Never>?
    private var quickRecoveryTask: Task<Void, Never>?
    private var pendingQuickRecoveryCanonicalURL: String?
    private var quickProbeGeneration: UInt64 = 0
    private var quickProbeNormalizedURL: String?

    private var visibleSurfaces: Set<String> = []
    private var isSceneActive = true
    private var isConnecting = false
    private var autoRefreshTask: Task<Void, Never>?
    private var healthPingTask: Task<Void, Never>?
    private var healthPingGeneration: UInt64 = 0
    private var probeModelCancellable: AnyCancellable?

    var isAutoRefreshActive: Bool {
        autoRefreshTask != nil
    }

    var isHealthPingActive: Bool {
        healthPingTask != nil
    }

    private var shouldRunAutoRefresh: Bool {
        !visibleSurfaces.isEmpty && isSceneActive && !isConnecting
    }

    private static func makeDefaultProbeModel(
        recoveryCooldown: Duration = defaultRecoveryCooldown,
        nowProvider: @escaping NowProvider = { ContinuousClock.now }
    ) -> FavouriteServerProbeViewModel {
        #if os(macOS) && DEBUG
        if ProcessInfo.processInfo.environment[MumboUIReferenceCaptureParser.enableEnvKey] == "1" {
            return FavouriteServerProbeViewModel(
                probeHandler: { url in
                    let isLab = url.host?.contains("lab.") == true
                    return MumboStatusProbeResult(
                        status: MumboPublicStatus(
                            status: "ok",
                            version: "1.0.0",
                            channelCount: isLab ? 4 : 6,
                            activeUsers: isLab ? 3 : 8,
                            maxUsers: 64,
                            allowAnonymous: true,
                            serverTime: "2026-12-27T05:00:00Z"
                        ),
                        rttMs: isLab ? 24 : 12
                    )
                },
                healthProbeHandler: { url in
                    let isLab = url.host?.contains("lab.") == true
                    return MumboHealthProbeResult(rttMs: isLab ? 24 : 12, isReusedConnection: true)
                },
                recoveryCooldown: recoveryCooldown,
                nowProvider: nowProvider
            )
        }
        #endif
        return FavouriteServerProbeViewModel(
            recoveryCooldown: recoveryCooldown,
            nowProvider: nowProvider
        )
    }

    private static func makeDefaultQuickHealthProbeHandler() -> QuickHealthProbeHandler {
        #if os(macOS) && DEBUG
        if ProcessInfo.processInfo.environment[MumboUIReferenceCaptureParser.enableEnvKey] == "1" {
            return { url in
                let isLab = url.host?.contains("lab.") == true
                return MumboHealthProbeResult(rttMs: isLab ? 24 : 12, isReusedConnection: true)
            }
        }
        #endif
        return { url in
            try await MumboAPIClient(baseURL: url).probeHealthz()
        }
    }

    init(
        probeModel: FavouriteServerProbeViewModel? = nil,
        quickStatusProbeHandler: @escaping QuickStatusProbeHandler = { url in
            try await MumboAPIClient(baseURL: url).probeStatus()
        },
        quickHealthFallbackHandler: QuickHealthFallbackHandler? = nil,
        quickHealthProbeHandler: QuickHealthProbeHandler? = nil,
        autoRefreshInterval: Duration = WelcomeHubState.defaultAutoRefreshInterval,
        healthPingInterval: Duration = WelcomeHubState.defaultHealthPingInterval,
        recoveryCooldown: Duration = WelcomeHubState.defaultRecoveryCooldown,
        nowProvider: @escaping NowProvider = { ContinuousClock.now }
    ) {
        self.probeModel = probeModel ?? Self.makeDefaultProbeModel(
            recoveryCooldown: recoveryCooldown,
            nowProvider: nowProvider
        )
        self.quickStatusProbeHandler = quickStatusProbeHandler
        self.quickHealthFallbackHandler = quickHealthFallbackHandler
        self.quickHealthProbeHandler = quickHealthProbeHandler ?? Self.makeDefaultQuickHealthProbeHandler()
        self.autoRefreshInterval = autoRefreshInterval
        self.healthPingInterval = healthPingInterval
        self.recoveryCooldown = recoveryCooldown
        self.nowProvider = nowProvider
        self.probeModel.onRecoveryStatusUpdated = { [weak self] canonicalURL, result in
            guard let self else { return }
            guard self.shouldRunAutoRefresh, !self.isPinging else { return }
            guard Self.normalizedQuickURLKey(self.quickURLString) == canonicalURL else { return }
            self.quickLatencyMs = result.rttMs
            self.quickPublicStatus = result.status
            self.pingFailed = false
        }
        probeModelCancellable = self.probeModel.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
    }

    static func isValidProbeURLString(_ raw: String) -> Bool {
        (try? MumboServerURLNormalizer.normalize(raw)) != nil
    }

    private static func normalizedQuickURLKey(_ raw: String) -> String {
        if let key = try? MumboServerURLNormalizer.canonicalKey(raw) {
            return key
        }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func seedInitialSectionIfNeeded(hasBookmarks: Bool) {
        guard !didSeedInitialSection else { return }
        didSeedInitialSection = true
        selectedSection = hasBookmarks ? .favourites : .quickConnect
    }

    func clearQuickPassword() {
        quickPassword = ""
    }

    func consumeQuickPassword() -> String {
        let value = quickPassword
        quickPassword = ""
        return value
    }

    func clearAccountPromptSecrets() {
        accountConnectPromptPassword = ""
        accountConnectPromptRemember = false
    }

    func connectToBookmark(_ bookmark: MumboServerBookmark, using store: MumboSessionStore) {
        if bookmark.authMode == .account {
            let expectedUser = bookmark.savedUsername ?? bookmark.identity
            if !store.hasStoredAuthOrPassword(forServerURL: bookmark.baseURLString, expectedUsername: expectedUser) {
                accountConnectPromptPassword = ""
                accountConnectPromptRemember = bookmark.rememberPassword
                accountConnectPromptBookmark = bookmark
                return
            }
        }
        Task { await store.connect(to: bookmark) }
    }

    func makeQuickBookmark() -> MumboServerBookmark {
        let trimmedURL = quickURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedIdentity = quickIdentity.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedDisplay = quickDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = URL(string: trimmedURL)?.host ?? "Mumbo Server"
        if quickAuthMode == .account {
            let normalizedUsername = MumboAccountAuthValidation.normalizedUsername(trimmedIdentity)
            return MumboServerBookmark(
                name: name,
                baseURLString: trimmedURL,
                identity: normalizedUsername,
                displayName: trimmedDisplay.isEmpty ? normalizedUsername : trimmedDisplay,
                authMode: .account,
                savedUsername: normalizedUsername,
                rememberPassword: quickRememberPassword
            )
        }
        return MumboServerBookmark(
            name: name,
            baseURLString: trimmedURL,
            identity: trimmedIdentity,
            displayName: trimmedDisplay.isEmpty ? trimmedIdentity : trimmedDisplay,
            authMode: .guest,
            savedUsername: nil,
            rememberPassword: false
        )
    }

    func refreshAllServers(using store: MumboSessionStore, silent: Bool = false) {
        guard !store.isLoading else { return }
        probeModel.probeAll(bookmarks: store.bookmarks, recentServers: store.recentServers, silent: silent)
    }

    func surfaceDidAppear(_ surfaceID: String, store: MumboSessionStore, isSceneActive: Bool) {
        let wasVisible = !visibleSurfaces.isEmpty
        visibleSurfaces.insert(surfaceID)
        self.isSceneActive = isSceneActive
        self.isConnecting = store.isLoading
        if !wasVisible && shouldRunAutoRefresh {
            refreshAllServers(using: store, silent: false)
        }
        reconcileAutoRefresh(using: store)
    }

    func surfaceDidDisappear(_ surfaceID: String) {
        visibleSurfaces.remove(surfaceID)
        if visibleSurfaces.isEmpty {
            stopAutoRefresh()
            cancelQuickProbe()
            probeModel.cancelAll()
        }
    }

    func scenePhaseDidChange(to isActive: Bool, store: MumboSessionStore) {
        let becameActive = !isSceneActive && isActive
        isSceneActive = isActive
        if !isActive {
            stopAutoRefresh()
            cancelQuickProbe()
            probeModel.cancelAll()
            return
        }
        if becameActive && shouldRunAutoRefresh {
            refreshAllServers(using: store, silent: true)
        }
        reconcileAutoRefresh(using: store)
    }

    func connectionLoadingDidChange(_ isLoading: Bool, store: MumboSessionStore) {
        isConnecting = isLoading
        if isLoading {
            stopAutoRefresh()
            cancelQuickProbe()
            probeModel.cancelAll()
        } else {
            reconcileAutoRefresh(using: store)
        }
    }

    func stopAutoRefresh() {
        autoRefreshTask?.cancel()
        autoRefreshTask = nil
        healthPingGeneration &+= 1
        healthPingTask?.cancel()
        healthPingTask = nil
    }

    func cancelQuickProbe() {
        quickProbeTask?.cancel()
        quickProbeTask = nil
        quickRecoveryTask?.cancel()
        quickRecoveryTask = nil
        quickProbeGeneration &+= 1
        quickProbeNormalizedURL = nil
        isPinging = false
    }

    private func clearQuickProbeState() {
        cancelQuickProbe()
        pendingQuickRecoveryCanonicalURL = nil
        quickLatencyMs = nil
        quickPublicStatus = nil
        pingFailed = false
    }

    private func reconcileAutoRefresh(using store: MumboSessionStore) {
        guard shouldRunAutoRefresh else {
            stopAutoRefresh()
            return
        }
        if autoRefreshTask == nil {
            let interval = autoRefreshInterval
            autoRefreshTask = Task { [weak self, weak store] in
                while !Task.isCancelled {
                    do {
                        try await Task.sleep(for: interval)
                    } catch {
                        return
                    }
                    guard !Task.isCancelled else { return }
                    let shouldContinue = await MainActor.run { () -> Bool in
                        guard let self, let store else { return false }
                        guard self.shouldRunAutoRefresh, !store.isLoading else {
                            self.autoRefreshTask = nil
                            return false
                        }
                        self.refreshAllServers(using: store, silent: true)
                        return true
                    }
                    if !shouldContinue { return }
                }
            }
        }
        if healthPingTask == nil {
            let interval = healthPingInterval
            let loopGeneration = healthPingGeneration
            healthPingTask = Task { [weak self, weak store] in
                while !Task.isCancelled {
                    do {
                        try await Task.sleep(for: interval)
                    } catch {
                        return
                    }
                    guard !Task.isCancelled else { return }
                    guard let self, let store else { return }
                    let snapshot = await MainActor.run { () -> (Bool, [MumboServerBookmark], [MumboRecentServer], URL?, String?, UInt64, Bool, Bool) in
                        guard self.healthPingGeneration == loopGeneration,
                              self.shouldRunAutoRefresh,
                              !store.isLoading else {
                            if self.healthPingGeneration == loopGeneration {
                                self.healthPingTask = nil
                            }
                            return (false, [], [], nil, nil, 0, false, false)
                        }
                        let quickURL = try? MumboServerURLNormalizer.normalize(self.quickURLString)
                        let shouldProbeQuick = (quickURL != nil && !self.isPinging && self.quickRecoveryTask == nil)
                        return (
                            true,
                            store.bookmarks,
                            store.recentServers,
                            shouldProbeQuick ? quickURL : nil,
                            shouldProbeQuick ? quickURL?.absoluteString : nil,
                            self.quickProbeGeneration,
                            self.pingFailed,
                            shouldProbeQuick
                        )
                    }
                    guard snapshot.0 else { return }

                    let additional = snapshot.4.map { [$0] } ?? []
                    guard !snapshot.1.isEmpty || !snapshot.2.isEmpty || !additional.isEmpty else { continue }

                    let outcomes = await self.probeModel.probeHealthzAll(
                        bookmarks: snapshot.1,
                        recentServers: snapshot.2,
                        additionalURLs: additional,
                        additionalHealthProbeHandler: self.quickHealthProbeHandler,
                        now: self.nowProvider(),
                        cooldown: self.recoveryCooldown
                    )
                    guard !Task.isCancelled else { return }

                    let shouldContinue = await MainActor.run { () -> Bool in
                        guard self.healthPingGeneration == loopGeneration,
                              self.shouldRunAutoRefresh,
                              !store.isLoading else {
                            if self.healthPingGeneration == loopGeneration {
                                self.healthPingTask = nil
                            }
                            return false
                        }
                        if snapshot.7,
                           let quickURL = snapshot.3,
                           let quickKey = snapshot.4,
                           let outcome = outcomes[quickKey] {
                            self.applyQuickHealthOutcome(
                                outcome,
                                wasFailed: snapshot.6,
                                canonicalKey: quickKey,
                                url: quickURL,
                                expectedGeneration: snapshot.5,
                                store: store
                            )
                        }
                        return true
                    }
                    if !shouldContinue { return }
                }
            }
        }
    }

    private func applyQuickHealthOutcome(
        _ outcome: Result<MumboHealthProbeResult, Error>,
        wasFailed: Bool,
        canonicalKey: String,
        url: URL,
        expectedGeneration: UInt64,
        store: MumboSessionStore
    ) {
        guard !isPinging,
              quickProbeGeneration == expectedGeneration,
              Self.normalizedQuickURLKey(quickURLString) == canonicalKey else {
            return
        }

        switch outcome {
        case let .success(health):
            if quickLatencyMs != health.rttMs {
                quickLatencyMs = health.rttMs
            }
            if pingFailed {
                pingFailed = false
            }
            guard wasFailed || pendingQuickRecoveryCanonicalURL == canonicalKey else { return }
            if let existingStatus = probeModel.publicStatus(forCanonicalURL: canonicalKey) {
                pendingQuickRecoveryCanonicalURL = nil
                quickPublicStatus = existingStatus
                return
            }
            if probeModel.claimRecoveryRefresh(
                forCanonicalURL: canonicalKey,
                now: nowProvider(),
                cooldown: recoveryCooldown
            ) {
                pendingQuickRecoveryCanonicalURL = nil
                triggerQuickRecoveryStatusRefresh(
                    url: url,
                    canonicalKey: canonicalKey,
                    generation: expectedGeneration,
                    store: store
                )
            } else {
                pendingQuickRecoveryCanonicalURL = canonicalKey
            }
        case let .failure(error):
            if error is CancellationError || (error as? URLError)?.code == .cancelled {
                return
            }
            pendingQuickRecoveryCanonicalURL = nil
            quickLatencyMs = nil
            quickPublicStatus = nil
            pingFailed = true
        }
    }

    private func triggerQuickRecoveryStatusRefresh(
        url: URL,
        canonicalKey: String,
        generation: UInt64,
        store: MumboSessionStore
    ) {
        quickRecoveryTask?.cancel()
        let statusHandler = quickStatusProbeHandler
        quickRecoveryTask = Task { [weak self, weak store] in
            do {
                let result = try await statusHandler(url)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard let self,
                          let store,
                          !store.isLoading,
                          self.shouldRunAutoRefresh,
                          !self.isPinging,
                          self.quickProbeGeneration == generation,
                          Self.normalizedQuickURLKey(self.quickURLString) == canonicalKey else { return }
                    self.quickRecoveryTask = nil
                    self.quickLatencyMs = result.rttMs
                    self.quickPublicStatus = result.status
                    self.pingFailed = false
                }
            } catch is CancellationError {
                await MainActor.run {
                    guard let self, self.quickProbeGeneration == generation else { return }
                    self.quickRecoveryTask = nil
                }
            } catch let apiError as MumboAPIError {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard let self,
                          self.quickProbeGeneration == generation,
                          Self.normalizedQuickURLKey(self.quickURLString) == canonicalKey else { return }
                    self.quickRecoveryTask = nil
                    if case .httpError(statusCode: 404, _, _) = apiError {
                        self.pendingQuickRecoveryCanonicalURL = nil
                        self.quickPublicStatus = nil
                        self.pingFailed = false
                    } else if !self.isPinging {
                        self.quickPublicStatus = nil
                        self.quickLatencyMs = nil
                        self.pingFailed = true
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard let self,
                          self.quickProbeGeneration == generation,
                          Self.normalizedQuickURLKey(self.quickURLString) == canonicalKey else { return }
                    self.quickRecoveryTask = nil
                    if !self.isPinging {
                        self.quickPublicStatus = nil
                        self.quickLatencyMs = nil
                        self.pingFailed = true
                    }
                }
            }
        }
    }

    func checkLatency(using store: MumboSessionStore) {
        quickProbeTask?.cancel()
        quickProbeTask = nil
        quickRecoveryTask?.cancel()
        quickRecoveryTask = nil
        pendingQuickRecoveryCanonicalURL = nil
        let generation = quickProbeGeneration &+ 1
        quickProbeGeneration = generation

        guard let url = try? MumboServerURLNormalizer.normalize(quickURLString) else {
            quickProbeNormalizedURL = nil
            isPinging = false
            quickLatencyMs = nil
            quickPublicStatus = nil
            pingFailed = true
            return
        }

        let normalizedKey = url.absoluteString
        quickProbeNormalizedURL = normalizedKey
        isPinging = true
        quickLatencyMs = nil
        quickPublicStatus = nil
        pingFailed = false

        let statusHandler = quickStatusProbeHandler
        let fallbackHandler = quickHealthFallbackHandler

        quickProbeTask = Task { [weak self, weak store] in
            do {
                let result = try await statusHandler(url)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard let self,
                          self.quickProbeGeneration == generation,
                          self.quickProbeNormalizedURL == normalizedKey else { return }
                    self.quickProbeTask = nil
                    self.isPinging = false
                    self.quickLatencyMs = result.rttMs
                    self.quickPublicStatus = result.status
                    self.pingFailed = false
                }
            } catch is CancellationError {
                await MainActor.run {
                    guard let self, self.quickProbeGeneration == generation else { return }
                    self.quickProbeTask = nil
                    self.isPinging = false
                }
            } catch let apiError as MumboAPIError {
                if case .httpError(statusCode: 404, _, _) = apiError {
                    guard !Task.isCancelled else { return }
                    let fallbackRTT: Int?
                    if let fallbackHandler {
                        fallbackRTT = await fallbackHandler(url)
                    } else if let store {
                        fallbackRTT = await store.pingServer(baseURL: url)
                    } else {
                        fallbackRTT = nil
                    }
                    guard !Task.isCancelled else { return }
                    await MainActor.run {
                        guard let self,
                              self.quickProbeGeneration == generation,
                              self.quickProbeNormalizedURL == normalizedKey else { return }
                        self.quickProbeTask = nil
                        self.isPinging = false
                        self.quickPublicStatus = nil
                        self.quickLatencyMs = fallbackRTT
                        self.pingFailed = (fallbackRTT == nil)
                    }
                    return
                }
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard let self,
                          self.quickProbeGeneration == generation,
                          self.quickProbeNormalizedURL == normalizedKey else { return }
                    self.quickProbeTask = nil
                    self.isPinging = false
                    self.quickPublicStatus = nil
                    self.quickLatencyMs = nil
                    self.pingFailed = true
                }
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard let self,
                          self.quickProbeGeneration == generation,
                          self.quickProbeNormalizedURL == normalizedKey else { return }
                    self.quickProbeTask = nil
                    self.isPinging = false
                    self.quickPublicStatus = nil
                    self.quickLatencyMs = nil
                    self.pingFailed = true
                }
            }
        }
    }
}

/// NeoMumble-styled Welcome & Server Hub screen.
/// Strictly obeys the Audio Lifecycle Rule: never activates microphone capture or joins a room here.
public struct WelcomeView: View {
    @ObservedObject var store: MumboSessionStore
    @ObservedObject var preferences: MumboPreferencesStore
    @StateObject private var hubState: WelcomeHubState
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    #endif

    public init(store: MumboSessionStore, preferences: MumboPreferencesStore? = nil) {
        self.store = store
        self.preferences = preferences ?? store.preferences
        self._hubState = StateObject(wrappedValue: WelcomeHubState())
    }

    /// Shares form input with the workspace split view, so resizing an iPad window
    /// between compact and regular width keeps what the user typed.
    init(store: MumboSessionStore, preferences: MumboPreferencesStore, hubState: WelcomeHubState) {
        self.store = store
        self.preferences = preferences
        self._hubState = StateObject(wrappedValue: hubState)
    }

    public var body: some View {
        Group {
            #if os(macOS)
            NavigationSplitView {
                splitSidebar
            } detail: {
                splitDetail
            }
            #else
            if horizontalSizeClass == .regular {
                NavigationSplitView(columnVisibility: $columnVisibility) {
                    splitSidebar
                        .navigationBarTitleDisplayMode(.inline)
                } detail: {
                    splitDetail
                }
                .navigationSplitViewStyle(.balanced)
            } else {
                WelcomeCompactScrollView(store: store, preferences: preferences, state: hubState)
            }
            #endif
        }
        .modifier(WelcomeModalsModifier(store: store, preferences: preferences, state: hubState))
        .onAppear {
            hubState.seedInitialSectionIfNeeded(hasBookmarks: !store.bookmarks.isEmpty)
        }
    }

    private var splitSidebar: some View {
        WelcomeSidebarContent(store: store, preferences: preferences, state: hubState)
            .navigationTitle("")
            .navigationSplitViewColumnWidth(min: 210, ideal: 240, max: 290)
    }

    private var splitDetail: some View {
        WelcomeDetailContent(store: store, preferences: preferences, state: hubState)
            #if os(iOS)
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                WelcomeDetailToolbarContent(state: hubState, store: store)
            }
    }
}

// MARK: - Shared Modals & Lifecycle Modifier

struct WelcomeModalsModifier: ViewModifier {
    @ObservedObject var store: MumboSessionStore
    @ObservedObject var preferences: MumboPreferencesStore
    @ObservedObject var state: WelcomeHubState

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $state.showingFavouriteServers) {
                FavouriteServerListView(store: store)
            }
            .sheet(isPresented: $state.showingAddBookmark) {
                ServerBookmarkEditorView(
                    onSave: { created in
                        store.addBookmark(created)
                        state.probeModel.probeBookmark(created)
                        store.showToast("Saved \"\(created.name)\"", type: .success)
                    },
                    onSaveAccountPassword: { password, bookmark in
                        store.saveAccountPasswordWithWarning(
                            password,
                            forServerURL: bookmark.baseURLString,
                            username: bookmark.savedUsername ?? bookmark.identity
                        )
                    },
                    onDeleteAccountPassword: { bookmark in
                        store.cleanupOrphanedAccountPassword(forServerURL: bookmark.baseURLString)
                    }
                )
            }
            .sheet(item: $state.editingBookmark) { existing in
                ServerBookmarkEditorView(
                    bookmark: existing,
                    initiallyHasRememberedPassword: store.hasRememberedPassword(forServerURL: existing.baseURLString),
                    onSave: { updated in
                        store.updateBookmark(updated)
                        state.probeModel.probeBookmark(updated)
                        store.showToast("Updated \"\(updated.name)\"", type: .success)
                    },
                    onSaveAccountPassword: { password, bookmark in
                        store.saveAccountPasswordWithWarning(
                            password,
                            forServerURL: bookmark.baseURLString,
                            username: bookmark.savedUsername ?? bookmark.identity
                        )
                    },
                    onDeleteAccountPassword: { bookmark in
                        store.cleanupOrphanedAccountPassword(forServerURL: bookmark.baseURLString)
                    }
                )
            }
            .sheet(item: $state.accountConnectPromptBookmark) { bookmark in
                WelcomeAccountPasswordPromptSheet(
                    bookmark: bookmark,
                    store: store,
                    password: $state.accountConnectPromptPassword,
                    rememberPassword: $state.accountConnectPromptRemember,
                    onCancel: {
                        state.clearAccountPromptSecrets()
                        state.accountConnectPromptBookmark = nil
                    },
                    onSubmit: {
                        let pw = state.accountConnectPromptPassword
                        let remember = state.accountConnectPromptRemember
                        state.clearAccountPromptSecrets()
                        state.accountConnectPromptBookmark = nil
                        var updated = bookmark
                        updated.rememberPassword = remember
                        if store.bookmarks.contains(where: { $0.id == updated.id }) {
                            store.updateBookmark(updated)
                        }
                        Task {
                            await store.connect(
                                to: updated,
                                accountPassword: pw,
                                rememberPassword: remember
                            )
                        }
                    }
                )
            }
            .sheet(isPresented: $state.showingVADOnboarding) {
                VADOnboardingView(store: store, preferences: preferences)
            }
            .alert(
                "Delete Server?",
                isPresented: Binding(
                    get: { state.bookmarkPendingDelete != nil },
                    set: { if !$0 { state.bookmarkPendingDelete = nil } }
                ),
                presenting: state.bookmarkPendingDelete
            ) { bookmark in
                Button("Delete", role: .destructive) {
                    state.bookmarkPendingDelete = nil
                    InteractionFeedback.cancel()
                    store.deleteBookmark(id: bookmark.id)
                    state.probeModel.syncBookmarks(store.bookmarks)
                }
                Button("Cancel", role: .cancel) {
                    state.bookmarkPendingDelete = nil
                }
            } message: { bookmark in
                Text("Remove \"\(bookmark.name)\" from your favourite servers?")
            }
            .alert("Log Out & Clear Credentials?", isPresented: $state.showingLogoutConfirmation) {
                Button("Log Out", role: .destructive) {
                    Task { await store.logoutAndClearCredentials() }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This revokes your active refresh token on the server and removes all stored Keychain credentials (including any remembered password) for this server.")
            }
    }
}

// MARK: - Persistent Split-View Components (macOS & Regular-Width iPadOS)

struct WelcomeSidebarContent: View {
    @ObservedObject var store: MumboSessionStore
    @ObservedObject var preferences: MumboPreferencesStore
    @ObservedObject var state: WelcomeHubState
    @Environment(\.scenePhase) private var scenePhase
    #if os(macOS)
    @Environment(\.openSettings) private var openSettings
    #endif

    var body: some View {
        VStack(spacing: 0) {
            List(selection: sectionSelection) {
                Section("Servers") {
                    sidebarNavRow(.favourites, badgeCount: store.bookmarks.count)
                    sidebarNavRow(.quickConnect)
                    sidebarNavRow(.recent, badgeCount: store.recentServers.count)
                }

                if !store.bookmarks.isEmpty {
                    Section("Saved") {
                        ForEach(store.bookmarks) { bookmark in
                            savedBookmarkRow(bookmark)
                        }
                    }
                }

                Section("Setup") {
                    HStack(spacing: 8) {
                        Label(WelcomeSection.audioSetup.title, systemImage: WelcomeSection.audioSetup.systemImage)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        if !preferences.hasCompletedVADOnboarding {
                            Circle()
                                .fill(Color.indigo)
                                .frame(width: 7, height: 7)
                                .accessibilityLabel("Recommended setup")
                        }
                    }
                    .tag(WelcomeSection.audioSetup)
                }
            }
            .listStyle(.sidebar)
            .mumboScrollEdgeEffect(edges: [.top, .bottom], style: .soft)

            Divider()
            sidebarFooter
        }
        .onAppear {
            store.hydrateSavedIdentities()
            state.seedInitialSectionIfNeeded(hasBookmarks: !store.bookmarks.isEmpty)
            state.surfaceDidAppear("sidebar", store: store, isSceneActive: scenePhase == .active)
        }
        .onDisappear {
            state.surfaceDidDisappear("sidebar")
        }
        .onChange(of: scenePhase) { _, newPhase in
            state.scenePhaseDidChange(to: newPhase == .active, store: store)
        }
        .onChange(of: store.isLoading) { _, isLoading in
            state.connectionLoadingDidChange(isLoading, store: store)
        }
        .onChange(of: store.bookmarks) { _, updated in
            state.probeModel.syncBookmarks(updated)
        }
        .onChange(of: store.recentServers) { _, updated in
            state.probeModel.syncRecentServers(updated)
        }
    }

    #if os(macOS)
    private var sectionSelection: Binding<WelcomeSection> {
        $state.selectedSection
    }
    #else
    /// iOS lists only accept an optional single selection; clearing it keeps the current section.
    private var sectionSelection: Binding<WelcomeSection?> {
        Binding(
            get: { state.selectedSection },
            set: { newValue in
                if let newValue {
                    state.selectedSection = newValue
                }
            }
        )
    }
    #endif

    private func openPreferences() {
        #if os(macOS)
        openSettings()
        #else
        NotificationCenter.default.post(name: .mumboOpenPreferences, object: nil)
        #endif
    }

    private func sidebarNavRow(_ section: WelcomeSection, badgeCount: Int? = nil) -> some View {
        HStack(spacing: 8) {
            Label(section.title, systemImage: section.systemImage)
                .lineLimit(1)
            Spacer(minLength: 4)
            if let badgeCount, badgeCount > 0 {
                Text("\(badgeCount)")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Color.primary.opacity(0.08), in: Capsule())
            }
        }
        .tag(section)
    }

    private func savedBookmarkRow(_ bookmark: MumboServerBookmark) -> some View {
        Button {
            InteractionFeedback.action()
            state.connectToBookmark(bookmark, using: store)
        } label: {
            HStack(spacing: 8) {
                WelcomeStatusDot(probeModel: state.probeModel, bookmarkID: bookmark.id)
                VStack(alignment: .leading, spacing: 2) {
                    Text(bookmark.name)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if let latencyMs = state.probeModel.latencyMs(for: bookmark.id) {
                        HStack(spacing: 6) {
                            Text("\(latencyMs) ms")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: true, vertical: false)
                            ServerOnlineUsersPill(
                                status: state.probeModel.resultsByID[bookmark.id]?.status,
                                iconFontSize: 8.5,
                                textFontSize: 10,
                                showCapsuleBackground: true
                            )
                        }
                    }
                }
                Spacer(minLength: 4)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(store.isLoading)
        .contextMenu {
            Button {
                state.connectToBookmark(bookmark, using: store)
            } label: {
                Label("Connect", systemImage: "arrow.right.circle")
            }
            Button {
                state.editingBookmark = bookmark
            } label: {
                Label("Edit…", systemImage: "pencil")
            }
            Divider()
            Button(role: .destructive) {
                state.bookmarkPendingDelete = bookmark
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
    }

    private var sidebarFooter: some View {
        HStack(spacing: 8) {
            if store.isCredentialStoreLocked {
                Image(systemName: "lock.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                Text("Keychain locked")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .lineLimit(1)
            } else if let identity = store.resolvedIdentity {
                Image(systemName: "person.crop.circle.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(identity.isGuest ? Color.secondary : Color.accentColor)
                VStack(alignment: .leading, spacing: 1) {
                    Text(identity.preferredDisplayLabel)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                    Text(identity.identityTypeLabel)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            } else {
                Image(systemName: "person.crop.circle")
                    .font(.system(size: 16))
                    .foregroundStyle(.secondary)
                Text("Not signed in")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            if store.resolvedIdentity != nil {
                Button {
                    state.showingLogoutConfirmation = true
                } label: {
                    Image(systemName: "rectangle.portrait.and.arrow.right")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                        .modifier(WelcomeFooterHitTargetModifier())
                }
                .buttonStyle(.borderless)
                .help("Log out and clear credentials")
                .accessibilityLabel("Log out and clear credentials")
            }

            Button {
                openPreferences()
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.secondary)
                    .modifier(WelcomeFooterHitTargetModifier())
            }
            .buttonStyle(.borderless)
            .help("Preferences")
            .accessibilityLabel("Preferences")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }
}

/// Keeps the compact macOS footer while giving touch users a 44 pt target on iPadOS.
private struct WelcomeFooterHitTargetModifier: ViewModifier {
    func body(content: Content) -> some View {
        #if os(iOS)
        content
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        #else
        content
        #endif
    }
}

struct WelcomeDetailToolbarContent: ToolbarContent {
    @ObservedObject var state: WelcomeHubState
    @ObservedObject var store: MumboSessionStore

    var body: some ToolbarContent {
        if state.selectedSection == .favourites {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    state.refreshAllServers(using: store)
                } label: {
                    Label("Refresh Ping", systemImage: "arrow.clockwise")
                }
                .disabled(store.isLoading)
                .help(ServerStatusLocalization.localized("Refresh server ping"))

                Button {
                    state.showingAddBookmark = true
                } label: {
                    Label("Add Server", systemImage: "plus")
                }
                .help("Add a favourite server")
            }
        } else if state.selectedSection == .recent {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    state.refreshAllServers(using: store)
                } label: {
                    Label("Refresh Ping", systemImage: "arrow.clockwise")
                }
                .disabled(store.isLoading)
                .help(ServerStatusLocalization.localized("Refresh server ping"))
            }
        }
    }
}

struct WelcomeDetailContent: View {
    @ObservedObject var store: MumboSessionStore
    @ObservedObject var preferences: MumboPreferencesStore
    @ObservedObject var state: WelcomeHubState
    @Environment(\.scenePhase) private var scenePhase
    #if os(macOS)
    @Environment(\.openSettings) private var openSettings
    #endif

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(state.selectedSection.title)
                        .font(.system(.title, design: .rounded, weight: .bold))
                        .foregroundStyle(.primary)

                    Text(detailSubtitle(for: state.selectedSection))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                switch state.selectedSection {
                case .favourites:
                    favouritesSection
                case .quickConnect:
                    VStack(alignment: .leading, spacing: 18) {
                        WelcomeQuickConnectCard(store: store, state: state)
                        if !store.recentServers.isEmpty {
                            WelcomeRecentSection(store: store, state: state, limit: 3)
                        }
                    }
                case .recent:
                    WelcomeRecentSection(store: store, state: state, limit: nil)
                case .audioSetup:
                    VStack(alignment: .leading, spacing: 16) {
                        WelcomeVADCardButton(preferences: preferences, state: state)
                        if store.resolvedIdentity != nil || store.isCredentialStoreLocked {
                            WelcomeIdentitySummaryCard(store: store, state: state)
                        }
                        preferencesShortcutCard
                    }
                }
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 24)
            .frame(maxWidth: 720, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .mumboScrollEdgeEffect(edges: [.top, .bottom], style: .soft)
        .background(Color.secondarySystemBackground)
        .onAppear {
            state.surfaceDidAppear("detail", store: store, isSceneActive: scenePhase == .active)
        }
        .onDisappear {
            state.surfaceDidDisappear("detail")
        }
        .onChange(of: scenePhase) { _, newPhase in
            state.scenePhaseDidChange(to: newPhase == .active, store: store)
        }
        .onChange(of: store.isLoading) { _, isLoading in
            state.connectionLoadingDidChange(isLoading, store: store)
        }
    }

    private func openPreferences() {
        #if os(macOS)
        openSettings()
        #else
        NotificationCenter.default.post(name: .mumboOpenPreferences, object: nil)
        #endif
    }

    private func detailSubtitle(for section: WelcomeSection) -> String {
        switch section {
        case .favourites:
            return "Select a saved server to join, or add a new one."
        case .quickConnect:
            return "Connect directly to any Mumbo server address."
        case .recent:
            return "Rejoin servers you connected to recently."
        case .audioSetup:
            return "Calibrate voice activation, check your identity, and adjust app preferences."
        }
    }

    private var favouritesSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            if store.bookmarks.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "star.slash")
                        .font(.system(size: 28))
                        .foregroundStyle(.tertiary)
                    Text("No Favourite Servers Yet")
                        .font(.headline)
                    Text("Save servers you visit often for one-click access and live ping status.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    HStack(spacing: 10) {
                        Button {
                            state.showingAddBookmark = true
                        } label: {
                            Label("Add Server", systemImage: "plus")
                        }
                        .buttonStyle(.borderedProminent)

                        Button {
                            state.selectedSection = .quickConnect
                        } label: {
                            Text("Quick Connect")
                        }
                        .buttonStyle(.bordered)
                    }
                    .padding(.top, 4)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 36)
                .padding(.horizontal, 20)
                .modifier(GlassEffectModifier(cornerRadius: 18))
            } else {
                ForEach(store.bookmarks) { bookmark in
                    bookmarkCard(bookmark)
                }
            }
        }
    }

    private func bookmarkCard(_ bookmark: MumboServerBookmark) -> some View {
        let probe = state.probeModel.resultsByID[bookmark.id]
        let latencyMs = state.probeModel.latencyMs(for: bookmark.id)
        let isProbing = state.probeModel.probingIDs.contains(bookmark.id)
        let failed = state.probeModel.failedIDs.contains(bookmark.id)

        return Button {
            InteractionFeedback.action()
            state.connectToBookmark(bookmark, using: store)
        } label: {
            HStack(spacing: 14) {
                WelcomeStatusDot(probeModel: state.probeModel, bookmarkID: bookmark.id)
                    .scaleEffect(1.2)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(bookmark.name)
                            .font(.headline)
                            .foregroundStyle(.primary)
                        if bookmark.authMode == .account {
                            Text("Account")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(Color.accentColor.opacity(0.14), in: Capsule())
                                .foregroundStyle(Color.accentColor)
                        }
                    }
                    let label = MumboResolvedIdentitySummary.resolveDisplayLabel(
                        displayName: bookmark.displayName,
                        username: bookmark.savedUsername,
                        userID: bookmark.identity,
                        isGuest: bookmark.authMode == .guest
                    )
                    let handle = MumboResolvedIdentitySummary.resolveHandle(
                        username: bookmark.savedUsername,
                        userID: bookmark.identity
                    )
                    let identityText = handle.map { "\(label) (@\($0))" } ?? label
                    Text("\(identityText) · \(bookmark.baseURLString)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 8)

                if isProbing && latencyMs == nil {
                    ProgressView()
                        .controlSize(.small)
                } else if let latencyMs {
                    HStack(spacing: 8) {
                        ServerOnlineUsersPill(
                            status: probe?.status,
                            iconFontSize: 9.5,
                            textFontSize: 11,
                            showCapsuleBackground: true
                        )
                        Text("\(latencyMs) ms")
                            .font(.caption.monospacedDigit().weight(.medium))
                            .foregroundStyle(.green)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                } else if failed {
                    Text(ServerStatusLocalization.localized("Offline"))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.red)
                }

                Image(systemName: "chevron.right")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
            .modifier(GlassEffectModifier(cornerRadius: 16))
        }
        .buttonStyle(.plain)
        .disabled(store.isLoading)
        .contextMenu {
            Button {
                state.connectToBookmark(bookmark, using: store)
            } label: {
                Label("Connect", systemImage: "arrow.right.circle")
            }
            Button {
                state.probeModel.probeBookmark(bookmark)
            } label: {
                Label("Ping", systemImage: "network")
            }
            Button {
                state.editingBookmark = bookmark
            } label: {
                Label("Edit…", systemImage: "pencil")
            }
            Divider()
            Button(role: .destructive) {
                state.bookmarkPendingDelete = bookmark
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
    }

    private var preferencesShortcutCard: some View {
        Button {
            openPreferences()
        } label: {
            HStack(spacing: 14) {
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(.secondary)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Open Full Preferences")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text("Configure audio devices, plugins, appearance, and notifications.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
            .modifier(GlassEffectModifier(cornerRadius: 16))
        }
        .buttonStyle(.plain)
    }
}

private struct WelcomeStatusDot: View {
    @ObservedObject var probeModel: FavouriteServerProbeViewModel
    let bookmarkID: UUID

    var body: some View {
        let color: Color = {
            if probeModel.probingIDs.contains(bookmarkID) { return .secondary }
            if probeModel.latencyMs(for: bookmarkID) != nil { return .green }
            if probeModel.failedIDs.contains(bookmarkID) { return .red }
            return .secondary.opacity(0.45)
        }()
        Circle()
            .fill(color)
            .frame(width: 8, height: 8)
    }
}

// MARK: - Compact-Width Layout (iPhone & Narrow iPad Windows)

private struct WelcomeCompactScrollView: View {
    @ObservedObject var store: MumboSessionStore
    @ObservedObject var preferences: MumboPreferencesStore
    @ObservedObject var state: WelcomeHubState
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                VStack(spacing: 6) {
                    Text("Connect to Server")
                        .font(.system(.title, design: .rounded, weight: .bold))
                        .foregroundStyle(.primary)

                    Text("Choose a favourite server or connect below.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.top, 8)
                .padding(.bottom, 4)

                Button {
                    InteractionFeedback.action()
                    state.showingFavouriteServers = true
                } label: {
                    HStack(spacing: 16) {
                        Image(systemName: "star.fill")
                            .font(.system(size: 22))
                            .foregroundStyle(.yellow)
                            .frame(width: 30)

                        VStack(alignment: .leading, spacing: 3) {
                            Text("Favourite Servers")
                                .font(.headline)
                                .foregroundStyle(.primary)
                            Text("\(store.bookmarks.count) saved server\(store.bookmarks.count == 1 ? "" : "s")")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }

                        Spacer()

                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.indigo)
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 16)
                    .contentShape(Rectangle())
                    .modifier(GlassEffectModifier(cornerRadius: 27))
                }
                .buttonStyle(.plain)

                WelcomeVADCardButton(preferences: preferences, state: state)
                if store.resolvedIdentity != nil || store.isCredentialStoreLocked {
                    WelcomeIdentitySummaryCard(store: store, state: state)
                }
                WelcomeRecentSection(store: store, state: state, limit: nil)
                WelcomeQuickConnectCard(store: store, state: state)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 20)
            .frame(maxWidth: 680)
            .frame(maxWidth: .infinity)
        }
        .mumboScrollEdgeEffect(edges: [.top, .bottom], style: .soft)
        .background(Color.secondarySystemBackground)
        .onAppear {
            store.hydrateSavedIdentities()
            state.surfaceDidAppear("compact", store: store, isSceneActive: scenePhase == .active)
        }
        .onDisappear {
            state.surfaceDidDisappear("compact")
        }
        .onChange(of: scenePhase) { _, newPhase in
            state.scenePhaseDidChange(to: newPhase == .active, store: store)
        }
        .onChange(of: store.isLoading) { _, isLoading in
            state.connectionLoadingDidChange(isLoading, store: store)
        }
        .onChange(of: store.bookmarks) { _, updated in
            state.probeModel.syncBookmarks(updated)
        }
        .onChange(of: store.recentServers) { _, updated in
            state.probeModel.syncRecentServers(updated)
        }
    }
}

// MARK: - Shared Cards

private struct WelcomeIdentitySummaryCard: View {
    @ObservedObject var store: MumboSessionStore
    @ObservedObject var state: WelcomeHubState

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Current Identity", systemImage: "person.crop.circle")
                    .font(.headline)
                Spacer()
                if let identity = store.resolvedIdentity {
                    Text(identity.identityTypeLabel)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            (identity.isGuest ? Color.secondary : Color.accentColor).opacity(0.14),
                            in: Capsule()
                        )
                        .foregroundStyle(identity.isGuest ? Color.secondary : Color.accentColor)
                }
            }

            if store.isCredentialStoreLocked {
                Label("Keychain is locked — reconnect is paused to preserve your identity.", systemImage: "lock.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            if let identity = store.resolvedIdentity {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(identity.preferredDisplayLabel)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if let handle = identity.preferredHandle,
                           handle != identity.preferredDisplayLabel {
                            Text("@\(handle)")
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Text("Provider: \(identity.providerLabel) · Roles: \(identity.roles.isEmpty ? "None" : identity.roles.joined(separator: ", "))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(identity.canonicalServerURL)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            HStack {
                Spacer()
                Button(role: .destructive) {
                    state.showingLogoutConfirmation = true
                } label: {
                    Label("Log Out & Clear Credentials", systemImage: "rectangle.portrait.and.arrow.right")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(16)
        .modifier(GlassEffectModifier(cornerRadius: 18))
    }
}

private struct WelcomeVADCardButton: View {
    @ObservedObject var preferences: MumboPreferencesStore
    @ObservedObject var state: WelcomeHubState

    var body: some View {
        Button {
            InteractionFeedback.action()
            state.showingVADOnboarding = true
        } label: {
            HStack(spacing: 14) {
                Image(systemName: "waveform.badge.mic")
                    .font(.system(size: 18))
                    .foregroundStyle(.indigo)
                    .frame(width: 28)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text(preferences.hasCompletedVADOnboarding ? "Show VAD Tutorial Again" : "Set Up Microphone")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        if !preferences.hasCompletedVADOnboarding {
                            Text("Recommended")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.indigo)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.indigo.opacity(0.14), in: Capsule())
                        }
                    }
                    Text("Calibrate voice activation thresholds and microphone gain.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                Spacer()

                Image(systemName: "chevron.right")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
            .modifier(GlassEffectModifier(cornerRadius: 16))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(preferences.hasCompletedVADOnboarding ? "Show VAD Tutorial Again" : "Set Up Microphone")
    }
}

private struct WelcomeRecentSection: View {
    @ObservedObject var store: MumboSessionStore
    @ObservedObject var state: WelcomeHubState
    let limit: Int?

    var body: some View {
        let items = limit.map { Array(store.recentServers.prefix($0)) } ?? store.recentServers
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Recent Connections", systemImage: "clock.fill")
                    .font(.headline)
                    .foregroundStyle(.primary)
                Spacer()
                if !items.isEmpty {
                    Button {
                        state.refreshAllServers(using: store)
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .disabled(store.isLoading)
                    .help(ServerStatusLocalization.localized("Refresh server ping"))
                    .accessibilityLabel(ServerStatusLocalization.localized("Refresh server ping"))
                }
            }

            if items.isEmpty {
                Text("No recent connections yet.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 16)
            } else {
                VStack(spacing: 8) {
                    ForEach(items) { recent in
                        recentRow(recent)
                    }
                }
            }
        }
        .padding(16)
        .modifier(GlassEffectModifier(cornerRadius: 18))
    }

    private func recentRow(_ recent: MumboRecentServer) -> some View {
        let probe = state.probeModel.probeResult(for: recent)
        let latencyMs = state.probeModel.latencyMs(for: recent)
        let isProbing = state.probeModel.isProbing(for: recent)
        let failed = state.probeModel.isFailed(for: recent)

        return Button {
            InteractionFeedback.action()
            Task { await store.connect(to: recent.asBookmark()) }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 16))
                    .foregroundStyle(.blue)
                    .frame(width: 24)

                VStack(alignment: .leading, spacing: 2) {
                    Text(recent.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    let recentLabel = MumboResolvedIdentitySummary.resolveDisplayLabel(
                        displayName: recent.displayName,
                        username: nil,
                        userID: recent.identity,
                        isGuest: !recent.identity.hasPrefix("usr_")
                    )
                    let recentHandle = MumboResolvedIdentitySummary.resolveHandle(
                        username: nil,
                        userID: recent.identity
                    )
                    let identityText = recentHandle.map { "\(recentLabel) (@\($0))" } ?? recentLabel
                    Text("\(identityText) · \(recent.baseURLString)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                if isProbing && latencyMs == nil {
                    ProgressView()
                        .controlSize(.small)
                } else if let latencyMs {
                    HStack(spacing: 6) {
                        ServerOnlineUsersPill(
                            status: probe?.status,
                            iconFontSize: 9,
                            textFontSize: 11,
                            showCapsuleBackground: true
                        )
                        Text("\(latencyMs) ms")
                            .font(.caption2.monospacedDigit().weight(.medium))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                } else if failed {
                    Text(ServerStatusLocalization.localized("Offline"))
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: true, vertical: false)
                }

                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
            .background(Color.systemGray5, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(store.isLoading)
        .contextMenu {
            Button {
                Task { await store.connect(to: recent.asBookmark()) }
            } label: {
                Label("Connect", systemImage: "arrow.right.circle")
            }
            Button {
                state.probeModel.probeRecent(recent)
            } label: {
                Label("Ping", systemImage: "network")
            }
            Divider()
            Button(role: .destructive) {
                InteractionFeedback.cancel()
                store.deleteRecentServer(id: recent.id)
                state.probeModel.syncRecentServers(store.recentServers)
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
    }
}

private struct WelcomeQuickConnectCard: View {
    @ObservedObject var store: MumboSessionStore
    @ObservedObject var state: WelcomeHubState

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Label("Quick Connect", systemImage: "bolt.horizontal.fill")
                    .font(.headline)
                Spacer(minLength: 8)
                if let ms = state.quickLatencyMs {
                    HStack(spacing: 8) {
                        ServerOnlineUsersPill(
                            status: state.quickPublicStatus,
                            iconFontSize: 9.5,
                            textFontSize: 11,
                            showCapsuleBackground: true
                        )
                        Label("\(ms) ms", systemImage: "checkmark.circle.fill")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.green)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                } else if state.pingFailed {
                    Label("Unreachable", systemImage: "xmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }

            VStack(spacing: 10) {
                HStack(spacing: 8) {
                    TextField("http://127.0.0.1:8080", text: $state.quickURLString)
                        .textFieldStyle(.roundedBorder)
                        #if os(iOS)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()

                    Button {
                        state.checkLatency(using: store)
                    } label: {
                        if state.isPinging {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Label("Ping", systemImage: "network")
                        }
                    }
                    .disabled(state.isPinging || !WelcomeHubState.isValidProbeURLString(state.quickURLString))
                }

                Picker("Mode", selection: $state.quickAuthMode) {
                    ForEach(MumboBookmarkAuthMode.allCases) { mode in
                        Text(mode.displayTitle).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityLabel("Connection Mode")
                .onChange(of: state.quickAuthMode) { _, newMode in
                    if newMode == .guest {
                        state.clearQuickPassword()
                        state.quickRememberPassword = false
                    }
                }

                if state.quickAuthMode == .account {
                    HStack(spacing: 10) {
                        TextField("Username", text: $state.quickIdentity)
                            .textFieldStyle(.roundedBorder)
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            .textContentType(.username)
                            #endif
                            .autocorrectionDisabled()
                            .accessibilityLabel("Username")

                        SecureField("Password", text: $state.quickPassword)
                            .textFieldStyle(.roundedBorder)
                            #if os(iOS)
                            .textContentType(.password)
                            #endif
                            .accessibilityLabel("Password")
                    }

                    HStack(spacing: 10) {
                        TextField("Display Name (Optional)", text: $state.quickDisplayName)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel("Display Name (Optional)")

                        Toggle("Remember account & password", isOn: $state.quickRememberPassword)
                            .font(.caption)
                            .accessibilityLabel("Remember account & password")
                    }
                } else {
                    HStack(spacing: 10) {
                        TextField("Username / Identity", text: $state.quickIdentity)
                            .textFieldStyle(.roundedBorder)
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                            .autocorrectionDisabled()

                        TextField("Display Name", text: $state.quickDisplayName)
                            .textFieldStyle(.roundedBorder)
                    }
                }
            }

            HStack {
                Button {
                    let bookmark = state.makeQuickBookmark()
                    let password = bookmark.authMode == .account ? state.consumeQuickPassword() : ""
                    if bookmark.authMode == .guest {
                        state.clearQuickPassword()
                    }
                    store.addBookmark(bookmark)
                    if bookmark.authMode == .account, bookmark.rememberPassword, !password.isEmpty {
                        store.saveAccountPasswordWithWarning(
                            password,
                            forServerURL: bookmark.baseURLString,
                            username: bookmark.savedUsername ?? bookmark.identity
                        )
                    }
                    state.probeModel.probeBookmark(bookmark)
                    store.showToast("Saved \"\(bookmark.name)\" to Favourites", type: .success)
                } label: {
                    Label("Save to Favourites", systemImage: "star")
                }
                .disabled(state.quickURLString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                Spacer()

                Button {
                    let bookmark = state.makeQuickBookmark()
                    let password = bookmark.authMode == .account ? state.consumeQuickPassword() : nil
                    let remember: Bool? = bookmark.authMode == .account ? state.quickRememberPassword : nil
                    if bookmark.authMode == .guest {
                        state.clearQuickPassword()
                    }
                    InteractionFeedback.action()
                    Task {
                        await store.connect(
                            to: bookmark,
                            accountPassword: password,
                            rememberPassword: remember
                        )
                    }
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
                .disabled(
                    store.isLoading
                        || state.quickIdentity.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || (state.quickAuthMode == .account
                            && state.quickPassword.isEmpty
                            && !store.hasStoredAuthOrPassword(
                                forServerURL: state.quickURLString,
                                expectedUsername: state.quickIdentity
                            ))
                )
            }
        }
        .padding(16)
        .modifier(GlassEffectModifier(cornerRadius: 18))
        .onDisappear {
            state.clearQuickPassword()
        }
    }
}

private struct WelcomeAccountPasswordPromptSheet: View {
    let bookmark: MumboServerBookmark
    @ObservedObject var store: MumboSessionStore
    @Binding var password: String
    @Binding var rememberPassword: Bool
    let onCancel: () -> Void
    let onSubmit: () -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Server") {
                        Text(bookmark.name)
                            .foregroundStyle(.secondary)
                    }
                    LabeledContent("Username") {
                        Text(bookmark.savedUsername ?? bookmark.identity)
                            .font(.caption.monospaced())
                    }
                    SecureField("Password", text: $password)
                        #if os(iOS)
                        .textContentType(.password)
                        #endif
                        .accessibilityLabel("Password")
                    Toggle("Remember account & password", isOn: $rememberPassword)
                        .accessibilityLabel("Remember account & password")
                } footer: {
                    Text("Enter your password to sign in to this account.")
                        .font(.caption2)
                }
            }
            #if os(macOS)
            .formStyle(.grouped)
            .frame(minWidth: 380, minHeight: 220)
            #endif
            .navigationTitle("Sign In")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        password = ""
                        rememberPassword = false
                        onCancel()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Sign In") {
                        onSubmit()
                    }
                    .disabled(password.isEmpty || store.isLoading)
                }
            }
            .onDisappear {
                password = ""
                rememberPassword = false
            }
        }
    }
}
