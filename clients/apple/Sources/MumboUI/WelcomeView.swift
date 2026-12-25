import MumboCore
import SwiftUI

/// NeoMumble-styled Welcome & Server Selection screen.
/// Strictly obeys the Audio Lifecycle Rule: never activates microphone capture or joins a room here.
public struct WelcomeView: View {
    @ObservedObject var store: MumboSessionStore
    @ObservedObject var preferences: MumboPreferencesStore

    @State private var quickURLString: String = MumboServerBookmark.localDevDefault.baseURLString
    @State private var quickIdentity: String = MumboServerBookmark.localDevDefault.identity
    @State private var quickDisplayName: String = MumboServerBookmark.localDevDefault.displayName
    @State private var isPinging: Bool = false
    @State private var quickLatencyMs: Int?
    @State private var pingFailed: Bool = false

    @State private var showingFavouriteServers = false
    @State private var showingVADOnboarding = false
    @State private var showingLogoutConfirmation = false

    #if os(macOS)
    private let logoSize: CGFloat = 130
    #else
    private let logoSize: CGFloat = 190
    #endif

    public init(store: MumboSessionStore, preferences: MumboPreferencesStore? = nil) {
        self.store = store
        self.preferences = preferences ?? store.preferences
    }

    public var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                headerSection
                favouriteServersCardButton
                vadOnboardingCardButton
                if store.resolvedIdentity != nil || store.isCredentialStoreLocked {
                    identitySummaryCard
                }
                recentConnectionsSection
                quickConnectCard
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 20)
            .frame(maxWidth: 680)
            .frame(maxWidth: .infinity)
        }
        .mumboScrollEdgeEffect(edges: [.top, .bottom], style: .soft)
        .background(Color.secondarySystemBackground)
        .sheet(isPresented: $showingFavouriteServers) {
            FavouriteServerListView(store: store)
        }
        .sheet(isPresented: $showingVADOnboarding) {
            VADOnboardingView(store: store, preferences: preferences)
        }
        .alert("Log Out & Clear Credentials?", isPresented: $showingLogoutConfirmation) {
            Button("Log Out", role: .destructive) {
                Task { await store.logoutAndClearCredentials() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This revokes your active refresh token and removes stored Keychain credentials for this server.")
        }
    }

    private var identitySummaryCard: some View {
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
                    showingLogoutConfirmation = true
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

    private var vadOnboardingCardButton: some View {
        Button {
            InteractionFeedback.action()
            showingVADOnboarding = true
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
                    Text("Tune Voice Activity thresholds, silence hold, and mic gain (mic stays off until opened).")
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
            .padding(.vertical, 10)
            .contentShape(Rectangle())
            .modifier(GlassEffectModifier(cornerRadius: 16))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(preferences.hasCompletedVADOnboarding ? "Show VAD Tutorial Again" : "Set Up Microphone")
    }

    private var headerSection: some View {
        VStack(spacing: 8) {
            MumboLogoView(size: logoSize)
                .padding(.top, 4)

            Text("Join a Server")
                .font(.system(.title2, design: .rounded, weight: .semibold))
                .foregroundStyle(.primary)

            Text("Choose a favourite server or connect quickly to a Mumbo control plane")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
    }

    private var favouriteServersCardButton: some View {
        Button {
            InteractionFeedback.action()
            showingFavouriteServers = true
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
            #if os(macOS)
            .padding(.vertical, 11)
            #else
            .padding(.vertical, 16)
            #endif
            .contentShape(Rectangle())
            #if os(macOS)
            .background(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(Color.primary.opacity(0.06))
            )
            #else
            .modifier(GlassEffectModifier(cornerRadius: 27))
            #endif
        }
        .buttonStyle(.plain)
    }

    private var recentConnectionsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Recent Connections", systemImage: "clock.fill")
                .font(.headline)
                .foregroundStyle(.primary)

            if store.recentServers.isEmpty {
                Text("No recent connections yet.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 12)
            } else {
                VStack(spacing: 8) {
                    ForEach(store.recentServers) { recent in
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
                        .textFieldStyle(.roundedBorder)
                        #if os(iOS)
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
                    Label("Save to Favourites", systemImage: "star")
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
        .padding(16)
        .modifier(GlassEffectModifier(cornerRadius: 18))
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
        store.showToast("Saved \"\(bookmark.name)\" to Favourites", type: .success)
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
