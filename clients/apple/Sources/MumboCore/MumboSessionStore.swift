import Combine
import Foundation

@MainActor
public final class MumboSessionStore: ObservableObject {
    nonisolated public static let defaultBookmarksStorageKey = "mumbo.server.bookmarks.v1"

    // MARK: - Published State

    @Published public var bookmarks: [MumboServerBookmark]
    @Published public private(set) var activeBookmark: MumboServerBookmark?
    @Published public private(set) var serverInfo: MumboServerInfo?
    @Published public private(set) var channels: [MumboChannel] = []
    @Published public private(set) var serverParticipants: [PresenceParticipant] = []
    @Published public private(set) var activeChannelID: String?
    @Published public private(set) var connectionState: VoiceConnectionState = .disconnected
    @Published public private(set) var liveParticipants: [MumboParticipant] = []
    @Published public private(set) var isMuted: Bool = false
    @Published public private(set) var isDeafened: Bool = false
    @Published public var transmitMode: MumboTransmitMode = .vad
    @Published public var showPTTButton: Bool = false
    @Published public var channelFilterText: String = ""
    @Published public var toast: MumboToast?
    @Published public private(set) var isLoading: Bool = false
    @Published public private(set) var serverLatencyMs: Int?

    public var isConnectedToServer: Bool {
        activeBookmark != nil && serverInfo != nil
    }

    // MARK: - Dependencies

    public let voiceTransport: VoiceTransport
    private let userDefaults: UserDefaults
    private let bookmarksStorageKey: String
    private let apiClientFactory: @Sendable (URL) -> MumboAPIClient
    private let presencePollInterval: Duration
    private var apiClient: MumboAPIClient?
    private var presencePollTask: Task<Void, Never>?
    private var toastDismissTask: Task<Void, Never>?

    // MARK: - Initialization

    public init(
        voiceTransport: VoiceTransport? = nil,
        userDefaults: UserDefaults = .standard,
        bookmarksStorageKey: String = MumboSessionStore.defaultBookmarksStorageKey,
        presencePollInterval: Duration = .seconds(5),
        apiClientFactory: @escaping @Sendable (URL) -> MumboAPIClient = { MumboAPIClient(baseURL: $0) }
    ) {
        self.voiceTransport = voiceTransport ?? MockVoiceTransport()
        self.userDefaults = userDefaults
        self.bookmarksStorageKey = bookmarksStorageKey
        self.presencePollInterval = presencePollInterval
        self.apiClientFactory = apiClientFactory
        self.bookmarks = Self.loadBookmarks(from: userDefaults, key: bookmarksStorageKey)

        self.voiceTransport.onStateChange = { [weak self] in
            self?.syncFromTransport()
        }
        syncFromTransport()
    }

    deinit {
        presencePollTask?.cancel()
        toastDismissTask?.cancel()
    }

    // MARK: - Computed Channel Tree & Presence Merging

    public var participantsByChannel: [String: [MumboParticipant]] {
        var grouped: [String: [MumboParticipant]] = [:]

        let hasLiveRoom: Bool = {
            if case .connected = connectionState, activeChannelID != nil {
                return true
            }
            return false
        }()

        for participant in serverParticipants {
            if hasLiveRoom, participant.channelID == activeChannelID {
                continue
            }
            grouped[participant.channelID, default: []].append(
                MumboParticipant(
                    id: participant.identity,
                    displayName: participant.displayName,
                    channelID: participant.channelID,
                    isMuted: participant.isMuted,
                    isDeafened: false,
                    talkingState: .passive
                )
            )
        }

        if hasLiveRoom, let activeChannelID {
            grouped[activeChannelID] = liveParticipants.map { participant in
                var copy = participant
                if copy.channelID.isEmpty {
                    copy = MumboParticipant(
                        id: copy.id,
                        displayName: copy.displayName,
                        channelID: activeChannelID,
                        isMuted: copy.isMuted,
                        isDeafened: copy.isDeafened,
                        talkingState: copy.talkingState
                    )
                }
                return copy
            }
        }

        for key in grouped.keys {
            grouped[key]?.sort { lhs, rhs in
                let cmp = lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName)
                if cmp != .orderedSame { return cmp == .orderedAscending }
                return lhs.id < rhs.id
            }
        }

        return grouped
    }

    public var channelTree: [MumboChannelNode] {
        MumboChannelNode.buildTree(from: channels)
    }

    public var filteredChannelTree: [MumboChannelNode] {
        MumboChannelNode.filter(
            channelTree,
            participantsByChannel: participantsByChannel,
            query: channelFilterText
        )
    }

    public func activeChannel() -> MumboChannel? {
        guard let activeChannelID else { return nil }
        return channels.first(where: { $0.id == activeChannelID })
    }

    public func childCount(of channelID: String) -> Int {
        channels.filter { $0.parentID == channelID }.count
    }

    // MARK: - Server Connection & Health

    public func pingServer(baseURL: URL) async -> Int? {
        let client = apiClientFactory(baseURL)
        let clock = ContinuousClock()
        let start = clock.now
        do {
            _ = try await client.healthz()
            let elapsed = start.duration(to: clock.now)
            let ms = Int(
                elapsed.components.seconds * 1000
                    + elapsed.components.attoseconds / 1_000_000_000_000_000
            )
            serverLatencyMs = max(0, ms)
            return serverLatencyMs
        } catch {
            serverLatencyMs = nil
            return nil
        }
    }

    public func connect(to bookmark: MumboServerBookmark) async {
        let trimmedURL = bookmark.baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmedURL),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil else {
            showToast("Invalid server URL: \(bookmark.baseURLString)", type: .error)
            return
        }

        let trimmedIdentity = bookmark.identity.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedIdentity.isEmpty else {
            showToast("Username / identity is required.", type: .error)
            return
        }

        let trimmedDisplayName = bookmark.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedBookmark = MumboServerBookmark(
            id: bookmark.id,
            name: bookmark.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? (url.host ?? "Mumbo Server")
                : bookmark.name.trimmingCharacters(in: .whitespacesAndNewlines),
            baseURLString: trimmedURL,
            identity: trimmedIdentity,
            displayName: trimmedDisplayName.isEmpty ? trimmedIdentity : trimmedDisplayName
        )

        isLoading = true
        defer { isLoading = false }

        let client = apiClientFactory(url)
        let clock = ContinuousClock()
        let start = clock.now

        do {
            async let infoTask = client.fetchServerInfo()
            async let channelsTask = client.listChannels()
            async let presenceTask = client.fetchPresence()

            let (info, fetchedChannels, fetchedPresence) = try await (infoTask, channelsTask, presenceTask)
            let elapsed = start.duration(to: clock.now)
            serverLatencyMs = max(
                0,
                Int(
                    elapsed.components.seconds * 1000
                        + elapsed.components.attoseconds / 1_000_000_000_000_000
                )
            )

            // Disconnect any previous voice room without touching microphone on Welcome -> Server transition.
            if activeChannelID != nil || connectionState != .disconnected {
                await voiceTransport.disconnect()
                activeChannelID = nil
            }

            apiClient = client
            activeBookmark = normalizedBookmark
            serverInfo = info
            channels = fetchedChannels
            serverParticipants = fetchedPresence
            channelFilterText = ""
            startPresencePolling()
            showToast("Connected to \(info.name)", type: .success)
        } catch {
            showToast("Failed to connect: \(error.localizedDescription)", type: .error)
        }
    }

    public func refreshChannelsAndPresence() async {
        guard let apiClient else { return }
        do {
            async let channelsTask = apiClient.listChannels()
            async let presenceTask = apiClient.fetchPresence()
            let (fetchedChannels, fetchedPresence) = try await (channelsTask, presenceTask)
            channels = fetchedChannels
            serverParticipants = fetchedPresence
        } catch {
            showToast("Refresh failed: \(error.localizedDescription)", type: .error)
        }
    }

    public func disconnectFromServer() async {
        stopPresencePolling()
        await voiceTransport.disconnect()
        apiClient = nil
        activeBookmark = nil
        serverInfo = nil
        channels = []
        serverParticipants = []
        activeChannelID = nil
        liveParticipants = []
        connectionState = .disconnected
        channelFilterText = ""
        showToast("Disconnected from server", type: .info)
    }

    // MARK: - Voice Channel Actions

    public func joinChannel(_ channel: MumboChannel) async {
        guard let apiClient, let activeBookmark else {
            showToast("Not connected to a Mumbo server.", type: .error)
            return
        }

        isLoading = true
        defer { isLoading = false }

        do {
            let tokenResponse = try await apiClient.requestJoinToken(
                channelID: channel.id,
                request: JoinTokenRequest(
                    identity: activeBookmark.identity,
                    displayName: activeBookmark.displayName
                )
            )

            if activeChannelID != nil && activeChannelID != channel.id {
                await voiceTransport.disconnect()
            }

            activeChannelID = channel.id
            if transmitMode == .ptt {
                isMuted = true
            }

            try await voiceTransport.connect(using: tokenResponse)
            try await voiceTransport.setDeafened(isDeafened)
            if !isDeafened {
                try await voiceTransport.setMuted(isMuted)
            }
            syncFromTransport()
            await refreshChannelsAndPresence()
            showToast("Joined \(channel.name)", type: .success)
        } catch {
            if case .connected = voiceTransport.connectionState {
                // Keep current room state if voice transport stayed connected.
            } else {
                activeChannelID = nil
            }
            syncFromTransport()
            showToast("Could not join \(channel.name): \(error.localizedDescription)", type: .error)
        }
    }

    public func leaveChannel() async {
        guard activeChannelID != nil || connectionState != .disconnected else { return }
        await voiceTransport.disconnect()
        activeChannelID = nil
        syncFromTransport()
        await refreshChannelsAndPresence()
        showToast("Left voice channel", type: .info)
    }

    // MARK: - Channel Management

    public func createChannel(
        parentID: String,
        name: String,
        description: String = "",
        position: Int = 0,
        maxUsers: Int = 0
    ) async -> Bool {
        guard let apiClient else {
            showToast("Not connected to a Mumbo server.", type: .error)
            return false
        }

        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            showToast("Channel name is required.", type: .error)
            return false
        }

        isLoading = true
        defer { isLoading = false }

        do {
            let created = try await apiClient.createChannel(
                CreateChannelRequest(
                    parentID: parentID,
                    name: trimmedName,
                    description: description.trimmingCharacters(in: .whitespacesAndNewlines),
                    position: position,
                    maxUsers: maxUsers
                )
            )
            await refreshChannelsAndPresence()
            showToast("Created channel \"\(created.name)\"", type: .success)
            return true
        } catch {
            showToast("Failed to create channel: \(error.localizedDescription)", type: .error)
            return false
        }
    }

    public func deleteChannel(id: String) async -> Bool {
        guard let apiClient else {
            showToast("Not connected to a Mumbo server.", type: .error)
            return false
        }

        isLoading = true
        defer { isLoading = false }

        if activeChannelID == id {
            await voiceTransport.disconnect()
            activeChannelID = nil
            syncFromTransport()
        }

        do {
            try await apiClient.deleteChannel(id: id)
            await refreshChannelsAndPresence()
            showToast("Channel deleted", type: .info)
            return true
        } catch {
            showToast("Failed to delete channel: \(error.localizedDescription)", type: .error)
            return false
        }
    }

    // MARK: - Audio Controls

    public func toggleMute() async {
        let nextMuted = !isMuted
        isMuted = nextMuted
        if !nextMuted && isDeafened {
            isDeafened = false
        }
        await applyAudioStateToTransport()
    }

    public func toggleDeafen() async {
        let nextDeafened = !isDeafened
        isDeafened = nextDeafened
        if nextDeafened {
            isMuted = true
        }
        await applyAudioStateToTransport()
    }

    public func setPushToTalkTransmitting(_ transmitting: Bool) async {
        guard transmitMode == .ptt else { return }
        if transmitting && isDeafened { return }
        let nextMuted = !transmitting
        guard nextMuted != isMuted else { return }
        isMuted = nextMuted
        await applyAudioStateToTransport()
    }

    private func applyAudioStateToTransport() async {
        guard case .connected = voiceTransport.connectionState else { return }
        do {
            try await voiceTransport.setDeafened(isDeafened)
            if !isDeafened {
                try await voiceTransport.setMuted(isMuted)
            }
            syncFromTransport()
        } catch {
            showToast("Audio update failed: \(error.localizedDescription)", type: .error)
        }
    }

    private func syncFromTransport() {
        connectionState = voiceTransport.connectionState
        liveParticipants = voiceTransport.participants
        if case .disconnected = voiceTransport.connectionState {
            if activeChannelID != nil {
                activeChannelID = nil
            }
        }
    }

    // MARK: - Bookmarks Persistence

    public func addBookmark(_ bookmark: MumboServerBookmark) {
        bookmarks.append(bookmark)
        persistBookmarks()
    }

    public func updateBookmark(_ bookmark: MumboServerBookmark) {
        guard let index = bookmarks.firstIndex(where: { $0.id == bookmark.id }) else { return }
        bookmarks[index] = bookmark
        persistBookmarks()
    }

    public func deleteBookmark(id: UUID) {
        bookmarks.removeAll { $0.id == id }
        persistBookmarks()
    }

    private func persistBookmarks() {
        if let data = try? JSONEncoder().encode(bookmarks) {
            userDefaults.set(data, forKey: bookmarksStorageKey)
        }
    }

    private static func loadBookmarks(from userDefaults: UserDefaults, key: String) -> [MumboServerBookmark] {
        guard let data = userDefaults.data(forKey: key),
              let decoded = try? JSONDecoder().decode([MumboServerBookmark].self, from: data) else {
            return [.localDevDefault]
        }
        return decoded
    }

    // MARK: - Toast

    public func showToast(_ message: String, type: MumboToastType = .info) {
        toastDismissTask?.cancel()
        let next = MumboToast(type: type, message: message)
        toast = next
        toastDismissTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(3500))
            guard !Task.isCancelled else { return }
            if self?.toast?.id == next.id {
                self?.toast = nil
            }
        }
    }

    // MARK: - Presence Polling

    private func startPresencePolling() {
        stopPresencePolling()
        let interval = presencePollInterval
        presencePollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { break }
                guard let client = self.apiClient else { break }
                if let fetched = try? await client.fetchPresence() {
                    self.serverParticipants = fetched
                }
            }
        }
    }

    private func stopPresencePolling() {
        presencePollTask?.cancel()
        presencePollTask = nil
    }
}
