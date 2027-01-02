import Foundation

// MARK: - App Window & Tray Focus Notifications

public extension Notification.Name {
    static let mumboFocusMainWindow = Notification.Name("com.mumbo.apple.focusMainWindow")
    static let mumboOpenPreferences = Notification.Name("com.mumbo.apple.openPreferences")
    static let mumboOpenAudioSettings = Notification.Name("com.mumbo.apple.openAudioSettings")
    static let mumboOpenAudioMixer = Notification.Name("com.mumbo.apple.openAudioMixer")
    static let mumboSelectAudioMixerTrack = Notification.Name("com.mumbo.apple.selectAudioMixerTrack")
    static let mumboOpenConnectionStats = Notification.Name("com.mumbo.apple.openConnectionStats")
    static let mumboOpenAdminAuth = Notification.Name("com.mumbo.apple.openAdminAuth")
    static let mumboOpenBanList = Notification.Name("com.mumbo.apple.openBanList")
    static let mumboOpenRegisteredUsers = Notification.Name("com.mumbo.apple.openRegisteredUsers")
    static let mumboCreateChannel = Notification.Name("com.mumbo.apple.createChannel")
    static let mumboFocusSidebarSearch = Notification.Name("com.mumbo.apple.focusSidebarSearch")
    static let mumboCheckForUpdates = Notification.Name("com.mumbo.apple.checkForUpdates")
}

/// Stable SwiftUI scene window identifiers shared across `MumboApp` and `MumboUI`.
public enum MumboWindowID {
    public static let audioMixer = "audio-mixer"
}

// MARK: - macOS 5-State Menu Bar Tray Model & Reducer

/// Semantic tint color for the 5-state macOS menu bar icon.
public enum MumboTrayIconColor: String, Equatable, Hashable, Sendable {
    case red
    case orange
    case green
    case gray
    case translucent

    /// Canonical sRGB hex value for non-template semantic states (`nil` for adaptive template states).
    public var hexRGB: String? {
        switch self {
        case .red: return "#FF3B30"
        case .orange: return "#FF9500"
        case .green: return "#34C759"
        case .gray, .translucent: return nil
        }
    }
}

/// Color-blind-safe bottom-right badge descriptor overlaid on the menu bar person silhouette.
public enum MumboTrayIconBadge: String, Equatable, Hashable, Sendable {
    case none
    case muted
    case deafened

    public var symbolName: String? {
        switch self {
        case .none: return nil
        case .muted: return "mic.slash.fill"
        case .deafened: return "speaker.slash.fill"
        }
    }
}

/// 5-state menu bar icon precedence:
/// `deafened` (red) > `muted` (orange) > `talking` (green glow) > `idle` (template) > `disconnected` (translucent template).
public enum MumboTrayIconState: String, CaseIterable, Equatable, Hashable, Sendable {
    public static let baseSymbolName = "person.fill"
    public static let disconnectedAlpha: Double = 0.45

    case deafened
    case muted
    case talking
    case idle
    case disconnected

    public var color: MumboTrayIconColor {
        switch self {
        case .deafened: return .red
        case .muted: return .orange
        case .talking: return .green
        case .idle: return .gray
        case .disconnected: return .translucent
        }
    }

    /// Canonical bare person silhouette shared across all 5 states (matching `MumboTalkingAvatarStyle`).
    public var symbolName: String {
        Self.baseSymbolName
    }

    /// Adaptive Light/Dark menu bar template rendering is enabled only for neutral states.
    public var usesTemplateRendering: Bool {
        switch self {
        case .idle, .disconnected: return true
        case .deafened, .muted, .talking: return false
        }
    }

    /// Soft green outer glow is enabled exclusively while the local user is actively speaking.
    public var hasSpeakingGlow: Bool {
        self == .talking
    }

    /// Base alpha applied to the status bar button (`0.45` for `.disconnected`, `1.0` otherwise).
    public var baseAlpha: Double {
        self == .disconnected ? Self.disconnectedAlpha : 1.0
    }

    /// Color-blind-safe bottom-right slash badge distinguishing muted and deafened states by shape.
    public var badge: MumboTrayIconBadge {
        switch self {
        case .deafened: return .deafened
        case .muted: return .muted
        case .talking, .idle, .disconnected: return .none
        }
    }

    public var badgeSymbolName: String? {
        badge.symbolName
    }

    public var isTranslucent: Bool {
        self == .disconnected
    }

    public var statusTitle: String {
        switch self {
        case .deafened: return "Deafened"
        case .muted: return "Muted"
        case .talking: return "Talking"
        case .idle: return "Connected"
        case .disconnected: return "Disconnected"
        }
    }

    public var accessibilityLabel: String {
        switch self {
        case .deafened: return "Mumbo — Deafened"
        case .muted: return "Mumbo — Muted"
        case .talking: return "Mumbo — Talking"
        case .idle: return "Mumbo — Connected"
        case .disconnected: return "Mumbo — Disconnected"
        }
    }
}

/// Pure input snapshot used to derive both the 5-state tray icon and context-aware menu.
public struct MumboTrayInput: Equatable, Sendable {
    public var isConnectedToServer: Bool
    public var isVoiceConnected: Bool
    public var isDeafened: Bool
    public var isServerDeafened: Bool
    public var isMuted: Bool
    public var isServerMuted: Bool
    public var isTalking: Bool
    public var serverName: String?
    public var activeChannelName: String?

    public init(
        isConnectedToServer: Bool = false,
        isVoiceConnected: Bool = false,
        isDeafened: Bool = false,
        isServerDeafened: Bool = false,
        isMuted: Bool = false,
        isServerMuted: Bool = false,
        isTalking: Bool = false,
        serverName: String? = nil,
        activeChannelName: String? = nil
    ) {
        self.isConnectedToServer = isConnectedToServer
        self.isVoiceConnected = isVoiceConnected
        self.isDeafened = isDeafened
        self.isServerDeafened = isServerDeafened
        self.isMuted = isMuted
        self.isServerMuted = isServerMuted
        self.isTalking = isTalking
        self.serverName = serverName
        self.activeChannelName = activeChannelName
    }

    public var isOnline: Bool {
        isConnectedToServer || isVoiceConnected
    }
}

public enum MumboTrayMenuAction: String, Equatable, Hashable, Sendable {
    case openMainWindow
    case toggleMute
    case toggleDeafen
    case leaveChannel
    case disconnectFromServer
    case openPreferences
    case quit
}

public struct MumboTrayMenuItem: Equatable, Hashable, Sendable {
    public let action: MumboTrayMenuAction
    public let title: String
    public let isEnabled: Bool
    public let isChecked: Bool
    public let isConnectedOnly: Bool

    public init(
        action: MumboTrayMenuAction,
        title: String,
        isEnabled: Bool = true,
        isChecked: Bool = false,
        isConnectedOnly: Bool = false
    ) {
        self.action = action
        self.title = title
        self.isEnabled = isEnabled
        self.isChecked = isChecked
        self.isConnectedOnly = isConnectedOnly
    }
}

public struct MumboTrayMenuSnapshot: Equatable, Sendable {
    public let iconState: MumboTrayIconState
    public let statusLine: String
    public let items: [MumboTrayMenuItem]

    public init(
        iconState: MumboTrayIconState,
        statusLine: String,
        items: [MumboTrayMenuItem]
    ) {
        self.iconState = iconState
        self.statusLine = statusLine
        self.items = items
    }
}

/// Pure reducer deriving the 5-state tray icon and context-aware menu items.
public enum MumboTrayStatusReducer {
    /// Resolves icon state using strict precedence:
    /// `deafened > muted > talking > idle > disconnected`.
    public static func resolveState(from input: MumboTrayInput) -> MumboTrayIconState {
        guard input.isOnline else {
            return .disconnected
        }
        if input.isDeafened || input.isServerDeafened {
            return .deafened
        }
        if input.isMuted || input.isServerMuted {
            return .muted
        }
        if input.isTalking {
            return .talking
        }
        return .idle
    }

    /// Builds the context-aware tray menu snapshot, hiding connected-only items when offline.
    public static func buildMenu(from input: MumboTrayInput) -> MumboTrayMenuSnapshot {
        let iconState = resolveState(from: input)
        let statusLine = makeStatusLine(from: input, iconState: iconState)

        var items: [MumboTrayMenuItem] = [
            MumboTrayMenuItem(
                action: .openMainWindow,
                title: "Show Mumbo",
                isEnabled: true,
                isChecked: false,
                isConnectedOnly: false
            )
        ]

        if input.isOnline {
            let effectiveDeafened = input.isDeafened || input.isServerDeafened
            let effectiveMuted = input.isMuted || input.isServerMuted || effectiveDeafened

            items.append(
                MumboTrayMenuItem(
                    action: .toggleMute,
                    title: effectiveMuted ? "Unmute" : "Mute",
                    isEnabled: !(input.isServerMuted || input.isServerDeafened),
                    isChecked: effectiveMuted,
                    isConnectedOnly: true
                )
            )
            items.append(
                MumboTrayMenuItem(
                    action: .toggleDeafen,
                    title: effectiveDeafened ? "Undeafen" : "Deafen",
                    isEnabled: !input.isServerDeafened,
                    isChecked: effectiveDeafened,
                    isConnectedOnly: true
                )
            )
            if input.isVoiceConnected {
                let leaveTitle: String
                if let channelName = input.activeChannelName, !channelName.isEmpty {
                    leaveTitle = "Leave #\(channelName)"
                } else {
                    leaveTitle = "Leave Voice Channel"
                }
                items.append(
                    MumboTrayMenuItem(
                        action: .leaveChannel,
                        title: leaveTitle,
                        isEnabled: true,
                        isChecked: false,
                        isConnectedOnly: true
                    )
                )
            }
            if input.isConnectedToServer {
                items.append(
                    MumboTrayMenuItem(
                        action: .disconnectFromServer,
                        title: "Disconnect",
                        isEnabled: true,
                        isChecked: false,
                        isConnectedOnly: true
                    )
                )
            }
        }

        items.append(
            MumboTrayMenuItem(
                action: .openPreferences,
                title: "Settings…",
                isEnabled: true,
                isChecked: false,
                isConnectedOnly: false
            )
        )
        items.append(
            MumboTrayMenuItem(
                action: .quit,
                title: "Quit Mumbo",
                isEnabled: true,
                isChecked: false,
                isConnectedOnly: false
            )
        )

        return MumboTrayMenuSnapshot(
            iconState: iconState,
            statusLine: statusLine,
            items: items
        )
    }

    private static func makeStatusLine(from input: MumboTrayInput, iconState: MumboTrayIconState) -> String {
        guard input.isOnline else {
            return iconState.statusTitle
        }
        let serverPart = input.serverName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let channelPart = input.activeChannelName?.trimmingCharacters(in: .whitespacesAndNewlines)

        switch (serverPart, channelPart) {
        case let (server?, channel?) where !server.isEmpty && !channel.isEmpty:
            return "\(server) · #\(channel) — \(iconState.statusTitle)"
        case let (server?, _) where !server.isEmpty:
            return "\(server) — \(iconState.statusTitle)"
        case let (_, channel?) where !channel.isEmpty:
            return "#\(channel) — \(iconState.statusTitle)"
        default:
            return iconState.statusTitle
        }
    }
}

// MARK: - macOS Quit-on-Main-Window-Close Policy (#472)

public enum MumboWindowCloseAction: Equatable, Sendable {
    case hideToTray
    case closeNormally
}

public enum MumboWindowClosePolicy {
    public static let mainWindowFrameAutosaveName = "MumboMainWindow"
    public static let allowsAutomaticWindowTabbing = false
    public static let shouldTerminateAfterLastWindowClosed = true

    /// Closing the macOS main window cleanly tears down voice/server connections and quits
    /// the entire application instead of hiding to the menu bar tray.
    public static func actionForMainWindowClose(
        isConnectedToServer: Bool,
        isVoiceConnected: Bool,
        isTerminating: Bool
    ) -> MumboWindowCloseAction {
        _ = isConnectedToServer
        _ = isVoiceConnected
        _ = isTerminating
        return .closeNormally
    }
}

/// Canonical macOS Menu Bar action inventory moved out of the simplified server titlebar (#472).
public enum MumboMacMenuBarLayout {
    public enum Menu: String, CaseIterable, Equatable, Sendable {
        case appSettings
        case server
        case channel
        case voice
        case window
    }

    public enum Command: String, CaseIterable, Equatable, Sendable {
        case settings
        case connectionStats
        case refresh
        case moderationOperatorSignIn
        case moderationBanList
        case moderationRegisteredUsers
        case disconnectFromServer
        case createChannel
        case toggleHiddenChannels
        case mute
        case deafen
        case leaveVoiceChannel
        case audioPluginMixer
    }

    public static func commands(in menu: Menu) -> [Command] {
        switch menu {
        case .appSettings:
            return [.settings]
        case .server:
            return [
                .connectionStats,
                .refresh,
                .moderationOperatorSignIn,
                .moderationBanList,
                .moderationRegisteredUsers,
                .disconnectFromServer
            ]
        case .channel:
            return [.createChannel, .toggleHiddenChannels]
        case .voice:
            return [.mute, .deafen, .leaveVoiceChannel]
        case .window:
            return [.audioPluginMixer]
        }
    }

    public static func isCommandEnabled(
        _ command: Command,
        isConnectedToServer: Bool,
        isVoiceActive: Bool,
        isAdminAuthenticated: Bool,
        isServerMuted: Bool = false,
        isServerDeafened: Bool = false
    ) -> Bool {
        switch command {
        case .settings, .audioPluginMixer:
            return true
        case .connectionStats, .refresh, .moderationOperatorSignIn, .disconnectFromServer,
             .createChannel, .toggleHiddenChannels:
            return isConnectedToServer
        case .moderationBanList, .moderationRegisteredUsers:
            return isConnectedToServer && isAdminAuthenticated
        case .mute:
            return isConnectedToServer && !isServerMuted && !isServerDeafened
        case .deafen:
            return isConnectedToServer && !isServerDeafened
        case .leaveVoiceChannel:
            return isVoiceActive
        }
    }
}

// MARK: - iOS 17+ Hardware Mute Sync State Machine (Safe macOS Fallback)

public enum MumboHardwareMuteSyncCommand: Equatable, Sendable {
    case none
    case setHardwareInputMuted(Bool)
}

public enum MumboHardwareMuteIgnoreReason: Equatable, Sendable {
    case inactiveOrUnsupported
    case echoFromAppSync
    case alreadyInSync
}

public enum MumboHardwareMuteSyncReaction: Equatable, Sendable {
    case ignore(reason: MumboHardwareMuteIgnoreReason)
    case reassertHardwareMuted(Bool)
    case applyAppMute(muted: Bool, shouldUndeafen: Bool)
}

/// Pure, platform-agnostic state machine coordinating bidirectional mute sync between Mumbo
/// and iOS 17+ `AVAudioApplication.inputMuteStateChangeNotification` / `setInputMuted(_:)`.
/// On macOS (or unsupported OS versions), `isSupported == false` degrades cleanly to no-ops.
public struct MumboHardwareMuteSyncStateMachine: Equatable, Sendable {
    public let isSupported: Bool
    public private(set) var isCallActive: Bool = false
    public private(set) var lastAppEffectiveMuted: Bool = false
    public private(set) var lastSyncedHardwareMuted: Bool?
    public private(set) var pendingHardwareSyncTarget: Bool?

    public init(isSupported: Bool) {
        self.isSupported = isSupported
    }

    public mutating func setCallActive(_ active: Bool, effectiveMuted: Bool) {
        isCallActive = active
        lastAppEffectiveMuted = effectiveMuted
        pendingHardwareSyncTarget = nil
        if !active {
            lastSyncedHardwareMuted = nil
        }
    }

    /// Computes whether an app-side mute state change should push to `AVAudioApplication.setInputMuted(_:)`.
    public mutating func syncAppToHardware(effectiveMuted: Bool) -> MumboHardwareMuteSyncCommand {
        lastAppEffectiveMuted = effectiveMuted
        guard isSupported, isCallActive else {
            return .none
        }
        if lastSyncedHardwareMuted == effectiveMuted && pendingHardwareSyncTarget == nil {
            return .none
        }
        if pendingHardwareSyncTarget == effectiveMuted {
            return .none
        }
        pendingHardwareSyncTarget = effectiveMuted
        return .setHardwareInputMuted(effectiveMuted)
    }

    /// Records the outcome of calling `AVAudioApplication.shared.setInputMuted(_:)`.
    public mutating func recordHardwareSyncResult(targetMuted: Bool, succeeded: Bool) {
        if succeeded {
            lastSyncedHardwareMuted = targetMuted
        } else if pendingHardwareSyncTarget == targetMuted {
            pendingHardwareSyncTarget = nil
        }
    }

    /// Handles an incoming `AVAudioApplication.inputMuteStateChangeNotification` value.
    public mutating func handleHardwareMuteNotification(
        hardwareMuted: Bool,
        isServerMuted: Bool,
        isServerDeafened: Bool,
        isDeafened: Bool,
        bluetoothLockAccepted: Bool
    ) -> MumboHardwareMuteSyncReaction {
        guard isSupported, isCallActive else {
            return .ignore(reason: .inactiveOrUnsupported)
        }

        lastSyncedHardwareMuted = hardwareMuted

        if pendingHardwareSyncTarget == hardwareMuted {
            pendingHardwareSyncTarget = nil
            return .ignore(reason: .echoFromAppSync)
        }
        pendingHardwareSyncTarget = nil

        if !bluetoothLockAccepted {
            pendingHardwareSyncTarget = lastAppEffectiveMuted
            return .reassertHardwareMuted(lastAppEffectiveMuted)
        }

        if !hardwareMuted && (isServerMuted || isServerDeafened) {
            lastAppEffectiveMuted = true
            pendingHardwareSyncTarget = true
            return .reassertHardwareMuted(true)
        }

        if hardwareMuted == lastAppEffectiveMuted {
            return .ignore(reason: .alreadyInSync)
        }

        let shouldUndeafen = !hardwareMuted && isDeafened
        lastAppEffectiveMuted = hardwareMuted
        return .applyAppMute(muted: hardwareMuted, shouldUndeafen: shouldUndeafen)
    }
}

// MARK: - MumboSessionStore Convenience

public extension MumboSessionStore {
    /// Resolves the authoritative local participant ID for menu bar speaking telemetry.
    /// Matches `MumboSessionStore` self-resolution precedence: trimmed `liveParticipants`
    /// entry marked `isSelf`, falling back to `effectiveLocalIdentity`.
    var localTrayParticipantID: String? {
        if let selfParticipantID = liveParticipants
            .first(where: { $0.isSelf })?
            .id
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !selfParticipantID.isEmpty {
            return selfParticipantID
        }
        if let fallbackID = effectiveLocalIdentity?.trimmingCharacters(in: .whitespacesAndNewlines),
           !fallbackID.isEmpty {
            return fallbackID
        }
        return nil
    }

    /// True only when local voice state allows the tray silhouette to display `.talking`.
    var canLocalTraySpeak: Bool {
        isVoiceActive
            && !isMuted
            && !isDeafened
            && !isServerMuted
            && !isServerDeafened
    }

    var trayInput: MumboTrayInput {
        let localID = localTrayParticipantID
        let localTalking = canLocalTraySpeak
            && (localID.map { audioTelemetry.isSpeaking($0) } ?? false)
        return MumboTrayInput(
            isConnectedToServer: isConnectedToServer,
            isVoiceConnected: isVoiceActive,
            isDeafened: isDeafened,
            isServerDeafened: isServerDeafened,
            isMuted: isMuted,
            isServerMuted: isServerMuted,
            isTalking: localTalking,
            serverName: serverInfo?.name,
            activeChannelName: activeChannel()?.name
        )
    }
}
