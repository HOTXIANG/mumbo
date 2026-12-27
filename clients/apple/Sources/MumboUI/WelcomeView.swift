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
    @Published var selectedSection: WelcomeSection = .quickConnect
    @Published var quickURLString: String = MumboServerBookmark.localDevDefault.baseURLString
    @Published var quickIdentity: String = MumboServerBookmark.localDevDefault.identity
    @Published var quickDisplayName: String = MumboServerBookmark.localDevDefault.displayName
    @Published var isPinging: Bool = false
    @Published var quickLatencyMs: Int?
    @Published var pingFailed: Bool = false
    @Published var showingFavouriteServers = false
    @Published var showingAddBookmark = false
    @Published var editingBookmark: MumboServerBookmark?
    @Published var bookmarkPendingDelete: MumboServerBookmark?
    @Published var showingVADOnboarding = false
    @Published var showingLogoutConfirmation = false
    @Published private var didSeedInitialSection = false

    let probeModel: FavouriteServerProbeViewModel = {
        #if os(macOS) && DEBUG
        if ProcessInfo.processInfo.environment[MumboUIReferenceCaptureParser.enableEnvKey] == "1" {
            return FavouriteServerProbeViewModel { url in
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
            }
        }
        #endif
        return FavouriteServerProbeViewModel()
    }()

    private var probeModelCancellable: AnyCancellable?

    init() {
        probeModelCancellable = probeModel.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
    }

    func seedInitialSectionIfNeeded(hasBookmarks: Bool) {
        guard !didSeedInitialSection else { return }
        didSeedInitialSection = true
        selectedSection = hasBookmarks ? .favourites : .quickConnect
    }

    func makeQuickBookmark() -> MumboServerBookmark {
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

    func checkLatency(using store: MumboSessionStore) {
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
                ServerBookmarkEditorView { created in
                    store.addBookmark(created)
                    state.probeModel.probeBookmark(created)
                    store.showToast("Saved \"\(created.name)\"", type: .success)
                }
            }
            .sheet(item: $state.editingBookmark) { existing in
                ServerBookmarkEditorView(bookmark: existing) { updated in
                    store.updateBookmark(updated)
                    state.probeModel.probeBookmark(updated)
                    store.showToast("Updated \"\(updated.name)\"", type: .success)
                }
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
                Text("This revokes your active refresh token and removes stored Keychain credentials for this server.")
            }
    }
}

// MARK: - Persistent Split-View Components (macOS & Regular-Width iPadOS)

struct WelcomeSidebarContent: View {
    @ObservedObject var store: MumboSessionStore
    @ObservedObject var preferences: MumboPreferencesStore
    @ObservedObject var state: WelcomeHubState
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
            state.seedInitialSectionIfNeeded(hasBookmarks: !store.bookmarks.isEmpty)
            state.probeModel.probeAll(bookmarks: store.bookmarks)
        }
        .onChange(of: store.bookmarks.count) { _, _ in
            state.probeModel.syncBookmarks(store.bookmarks)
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
            Task { await store.connect(to: bookmark) }
        } label: {
            HStack(spacing: 8) {
                WelcomeStatusDot(probeModel: state.probeModel, bookmarkID: bookmark.id)
                VStack(alignment: .leading, spacing: 1) {
                    Text(bookmark.name)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if let ms = state.probeModel.resultsByID[bookmark.id]?.rttMs {
                        Text("\(ms) ms")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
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
                Task { await store.connect(to: bookmark) }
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
                    Text(identity.userID)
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
                    state.probeModel.probeAll(bookmarks: store.bookmarks)
                } label: {
                    Label("Refresh Ping", systemImage: "arrow.clockwise")
                }
                .help("Refresh server ping")

                Button {
                    state.showingAddBookmark = true
                } label: {
                    Label("Add Server", systemImage: "plus")
                }
                .help("Add a favourite server")
            }
        }
    }
}

struct WelcomeDetailContent: View {
    @ObservedObject var store: MumboSessionStore
    @ObservedObject var preferences: MumboPreferencesStore
    @ObservedObject var state: WelcomeHubState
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
                            WelcomeRecentSection(store: store, limit: 3)
                        }
                    }
                case .recent:
                    WelcomeRecentSection(store: store, limit: nil)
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
        .onDisappear {
            state.probeModel.cancelAll()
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
        let isProbing = state.probeModel.probingIDs.contains(bookmark.id)
        let failed = state.probeModel.failedIDs.contains(bookmark.id)

        return Button {
            InteractionFeedback.action()
            Task { await store.connect(to: bookmark) }
        } label: {
            HStack(spacing: 14) {
                WelcomeStatusDot(probeModel: state.probeModel, bookmarkID: bookmark.id)
                    .scaleEffect(1.2)

                VStack(alignment: .leading, spacing: 3) {
                    Text(bookmark.name)
                        .font(.headline)
                        .foregroundStyle(.primary)
                    Text("\(bookmark.displayName) (@\(bookmark.identity)) · \(bookmark.baseURLString)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 8)

                if isProbing {
                    ProgressView()
                        .controlSize(.small)
                } else if let ms = probe?.rttMs {
                    Text("\(ms) ms")
                        .font(.caption.monospacedDigit().weight(.medium))
                        .foregroundStyle(.green)
                } else if failed {
                    Text("Offline")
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
                Task { await store.connect(to: bookmark) }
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
            if probeModel.resultsByID[bookmarkID] != nil { return .green }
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
                WelcomeRecentSection(store: store, limit: nil)
                WelcomeQuickConnectCard(store: store, state: state)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 20)
            .frame(maxWidth: 680)
            .frame(maxWidth: .infinity)
        }
        .mumboScrollEdgeEffect(edges: [.top, .bottom], style: .soft)
        .background(Color.secondarySystemBackground)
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
                    Text("User ID: \(identity.userID)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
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
    let limit: Int?

    var body: some View {
        let items = limit.map { Array(store.recentServers.prefix($0)) } ?? store.recentServers
        VStack(alignment: .leading, spacing: 10) {
            Label("Recent Connections", systemImage: "clock.fill")
                .font(.headline)
                .foregroundStyle(.primary)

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
        Button {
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
                    Text("\(recent.displayName) (@\(recent.identity)) · \(recent.baseURLString)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer()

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
            Divider()
            Button(role: .destructive) {
                InteractionFeedback.cancel()
                store.deleteRecentServer(id: recent.id)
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
            HStack {
                Label("Quick Connect", systemImage: "bolt.horizontal.fill")
                    .font(.headline)
                Spacer()
                if let ms = state.quickLatencyMs {
                    Label("\(ms) ms", systemImage: "checkmark.circle.fill")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.green)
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
                    .disabled(state.isPinging || URL(string: state.quickURLString.trimmingCharacters(in: .whitespacesAndNewlines)) == nil)
                }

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

            HStack {
                Button {
                    let bookmark = state.makeQuickBookmark()
                    store.addBookmark(bookmark)
                    state.probeModel.probeBookmark(bookmark)
                    store.showToast("Saved \"\(bookmark.name)\" to Favourites", type: .success)
                } label: {
                    Label("Save to Favourites", systemImage: "star")
                }
                .disabled(state.quickURLString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                Spacer()

                Button {
                    let bookmark = state.makeQuickBookmark()
                    InteractionFeedback.action()
                    Task { await store.connect(to: bookmark) }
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
                .disabled(store.isLoading || state.quickIdentity.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(16)
        .modifier(GlassEffectModifier(cornerRadius: 18))
    }
}
