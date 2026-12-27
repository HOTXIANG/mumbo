import Foundation
import MumboCore
import UserNotifications
#if os(macOS)
import AppKit
#endif

/// Keys stored in `UNNotificationContent.userInfo` for routing notification activations back to the app.
public enum MumboNotificationPayloadKey {
    public static let kind = "mumbo_kind"
    public static let channelID = "mumbo_channel_id"
    public static let peerIdentity = "mumbo_peer_identity"
    public static let senderName = "mumbo_sender_name"
}

/// Kind discriminant stored in notification payloads.
public enum MumboNotificationKind: String, Equatable, Sendable {
    case mention
    case directMessage = "direct_message"
}

/// Platform-neutral value type describing a native local notification request.
/// Message bodies are never logged by the presenter.
public struct MumboNotificationRequest: Equatable, Sendable {
    public let identifier: String
    public let threadIdentifier: String
    public let title: String
    public let subtitle: String
    public let body: String
    public let userInfo: [String: String]
    public let badgeCount: Int?
    public let usesDefaultSound: Bool

    public init(
        identifier: String,
        threadIdentifier: String,
        title: String,
        subtitle: String,
        body: String,
        userInfo: [String: String],
        badgeCount: Int? = nil,
        usesDefaultSound: Bool = true
    ) {
        self.identifier = identifier
        self.threadIdentifier = threadIdentifier
        self.title = title
        self.subtitle = subtitle
        self.body = body
        self.userInfo = userInfo
        self.badgeCount = badgeCount
        self.usesDefaultSound = usesDefaultSound
    }

    public static func channelThreadIdentifier(for channelID: String) -> String {
        "channel:\(channelID)"
    }

    public static func directThreadIdentifier(for peerIdentity: String) -> String {
        "dm:\(peerIdentity)"
    }

    public static func destination(from userInfo: [AnyHashable: Any]) -> MumboNotificationDestination? {
        guard let rawKind = userInfo[MumboNotificationPayloadKey.kind] as? String,
              let kind = MumboNotificationKind(rawValue: rawKind) else {
            return nil
        }
        switch kind {
        case .mention:
            guard let rawChannelID = userInfo[MumboNotificationPayloadKey.channelID] as? String else {
                return nil
            }
            let channelID = rawChannelID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !channelID.isEmpty else { return nil }
            return .channel(channelID: channelID)
        case .directMessage:
            guard let rawPeerID = userInfo[MumboNotificationPayloadKey.peerIdentity] as? String else {
                return nil
            }
            let peerID = rawPeerID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !peerID.isEmpty else { return nil }
            let rawSender = (userInfo[MumboNotificationPayloadKey.senderName] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let displayName = (rawSender?.isEmpty == false ? rawSender : nil) ?? peerID
            return .directMessage(peerIdentity: peerID, displayName: displayName)
        }
    }
}

/// Testable abstraction over `UNUserNotificationCenter` and Dock/app badge updates.
@MainActor
public protocol MumboNotificationCenterClient: AnyObject {
    func setDelegate(_ delegate: (any UNUserNotificationCenterDelegate)?)
    func add(_ request: MumboNotificationRequest) async
    func deliveredNotificationIdentifiers(forThreadIdentifier threadIdentifier: String) async -> [String]
    func removeDeliveredNotifications(withIdentifiers identifiers: [String])
    func setBadgeCount(_ count: Int) async
}

/// No-op client used when running unbundled (`swift run`) or under `swift test`.
@MainActor
public final class MumboNoOpNotificationCenterClient: MumboNotificationCenterClient {
    public init() {}

    public func setDelegate(_ delegate: (any UNUserNotificationCenterDelegate)?) {}

    public func add(_ request: MumboNotificationRequest) async {}

    public func deliveredNotificationIdentifiers(forThreadIdentifier threadIdentifier: String) async -> [String] {
        []
    }

    public func removeDeliveredNotifications(withIdentifiers identifiers: [String]) {}

    public func setBadgeCount(_ count: Int) async {}
}

/// Production `UNUserNotificationCenter` wrapper guarded by `.app` bundle availability.
@MainActor
public final class MumboSystemNotificationCenterClient: MumboNotificationCenterClient {
    public init() {}

    public func setDelegate(_ delegate: (any UNUserNotificationCenterDelegate)?) {
        guard MumboNotificationPresenter.isSystemNotificationCenterAvailable else { return }
        UNUserNotificationCenter.current().delegate = delegate
    }

    public func add(_ request: MumboNotificationRequest) async {
        guard MumboNotificationPresenter.isSystemNotificationCenterAvailable else { return }
        let content = UNMutableNotificationContent()
        content.title = request.title
        content.subtitle = request.subtitle
        content.body = request.body
        content.threadIdentifier = request.threadIdentifier
        content.userInfo = request.userInfo
        if request.usesDefaultSound {
            content.sound = .default
        }
        if let badgeCount = request.badgeCount {
            content.badge = NSNumber(value: max(0, badgeCount))
        }
        let unRequest = UNNotificationRequest(
            identifier: request.identifier,
            content: content,
            trigger: nil
        )
        do {
            try await UNUserNotificationCenter.current().add(unRequest)
        } catch {
            // Never log notification content or message bodies.
        }
    }

    public func deliveredNotificationIdentifiers(forThreadIdentifier threadIdentifier: String) async -> [String] {
        guard MumboNotificationPresenter.isSystemNotificationCenterAvailable else { return [] }
        let center = UNUserNotificationCenter.current()
        return await withCheckedContinuation { continuation in
            center.getDeliveredNotifications { notifications in
                let matching = notifications
                    .filter { $0.request.content.threadIdentifier == threadIdentifier }
                    .map { $0.request.identifier }
                continuation.resume(returning: matching)
            }
        }
    }

    public func removeDeliveredNotifications(withIdentifiers identifiers: [String]) {
        guard MumboNotificationPresenter.isSystemNotificationCenterAvailable, !identifiers.isEmpty else { return }
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: identifiers)
    }

    public func setBadgeCount(_ count: Int) async {
        let clamped = max(0, count)
        #if os(macOS)
        if NSApp != nil {
            NSApp.dockTile.badgeLabel = clamped > 0 ? String(clamped) : nil
        }
        #endif
        guard MumboNotificationPresenter.isSystemNotificationCenterAvailable else { return }
        try? await UNUserNotificationCenter.current().setBadgeCount(clamped)
    }
}

/// Bridges `MumboSessionStore` notification hooks, read clearing, Dock badge sync,
/// and `UNUserNotificationCenterDelegate` activation callbacks.
@MainActor
public final class MumboNotificationPresenter: NSObject, UNUserNotificationCenterDelegate {
    /// Returns `true` only inside a real `.app` bundle with a bundle identifier.
    /// Unbundled `swift run` executables and `xctest` hosts crash if `UNUserNotificationCenter.current()` is touched.
    public static var isSystemNotificationCenterAvailable: Bool {
        guard Bundle.main.bundleIdentifier != nil else { return false }
        return Bundle.main.bundleURL.pathExtension == "app"
    }

    private let center: any MumboNotificationCenterClient
    private var postedIdentifiersByThread: [String: Set<String>] = [:]
    private var lastSyncedBadgeCount: Int?

    public var onActivateDestination: ((MumboNotificationDestination) -> Void)?

    public init(center: (any MumboNotificationCenterClient)? = nil) {
        if let center {
            self.center = center
        } else if Self.isSystemNotificationCenterAvailable {
            self.center = MumboSystemNotificationCenterClient()
        } else {
            self.center = MumboNoOpNotificationCenterClient()
        }
        super.init()
    }

    public func installDelegate() {
        center.setDelegate(self)
    }

    public func makeMentionRequest(
        message: MumboChatMessage,
        channelID: String,
        channelName: String,
        hideMessageText: Bool,
        badgeCount: Int?,
        attachmentFallbackText: String? = nil
    ) -> MumboNotificationRequest {
        let senderName = Self.resolvedSenderName(from: message, fallback: message.senderID)
        let conversationName = Self.formattedChannelName(channelName, fallbackID: channelID)
        let body = Self.resolvedBody(
            for: message,
            hideMessageText: hideMessageText,
            attachmentFallbackText: attachmentFallbackText ?? Self.localized("Sent an attachment")
        )
        let threadID = MumboNotificationRequest.channelThreadIdentifier(for: channelID)
        let messageKey = message.serverMessageID ?? message.clientMsgID
        return MumboNotificationRequest(
            identifier: "mumbo.mention.\(channelID).\(messageKey)",
            threadIdentifier: threadID,
            title: senderName,
            subtitle: conversationName,
            body: body,
            userInfo: [
                MumboNotificationPayloadKey.kind: MumboNotificationKind.mention.rawValue,
                MumboNotificationPayloadKey.channelID: channelID,
                MumboNotificationPayloadKey.senderName: senderName
            ],
            badgeCount: badgeCount.map { max(0, $0) },
            usesDefaultSound: true
        )
    }

    public func makeDirectMessageRequest(
        message: MumboChatMessage,
        peerIdentity: String,
        hideMessageText: Bool,
        badgeCount: Int?,
        conversationLabel: String? = nil,
        attachmentFallbackText: String? = nil
    ) -> MumboNotificationRequest {
        let senderName = Self.resolvedSenderName(from: message, fallback: peerIdentity)
        let subtitle = conversationLabel ?? Self.localized("Direct Message")
        let body = Self.resolvedBody(
            for: message,
            hideMessageText: hideMessageText,
            attachmentFallbackText: attachmentFallbackText ?? Self.localized("Sent an attachment")
        )
        let threadID = MumboNotificationRequest.directThreadIdentifier(for: peerIdentity)
        let messageKey = message.serverMessageID ?? message.clientMsgID
        return MumboNotificationRequest(
            identifier: "mumbo.dm.\(peerIdentity).\(messageKey)",
            threadIdentifier: threadID,
            title: senderName,
            subtitle: subtitle,
            body: body,
            userInfo: [
                MumboNotificationPayloadKey.kind: MumboNotificationKind.directMessage.rawValue,
                MumboNotificationPayloadKey.peerIdentity: peerIdentity,
                MumboNotificationPayloadKey.senderName: senderName
            ],
            badgeCount: badgeCount.map { max(0, $0) },
            usesDefaultSound: true
        )
    }

    public func postMention(
        message: MumboChatMessage,
        channelID: String,
        channelName: String,
        hideMessageText: Bool,
        badgeCount: Int?,
        attachmentFallbackText: String? = nil
    ) async {
        let request = makeMentionRequest(
            message: message,
            channelID: channelID,
            channelName: channelName,
            hideMessageText: hideMessageText,
            badgeCount: badgeCount,
            attachmentFallbackText: attachmentFallbackText
        )
        postedIdentifiersByThread[request.threadIdentifier, default: []].insert(request.identifier)
        await center.add(request)
        if let badgeCount {
            await syncBadgeCount(badgeCount)
        }
    }

    public func postDirectMessage(
        message: MumboChatMessage,
        peerIdentity: String,
        hideMessageText: Bool,
        badgeCount: Int?,
        conversationLabel: String? = nil,
        attachmentFallbackText: String? = nil
    ) async {
        let request = makeDirectMessageRequest(
            message: message,
            peerIdentity: peerIdentity,
            hideMessageText: hideMessageText,
            badgeCount: badgeCount,
            conversationLabel: conversationLabel,
            attachmentFallbackText: attachmentFallbackText
        )
        postedIdentifiersByThread[request.threadIdentifier, default: []].insert(request.identifier)
        await center.add(request)
        if let badgeCount {
            await syncBadgeCount(badgeCount)
        }
    }

    public func clearDeliveredNotifications(forChannel channelID: String) async {
        let threadID = MumboNotificationRequest.channelThreadIdentifier(for: channelID)
        await clearDeliveredNotifications(forThreadIdentifier: threadID)
    }

    public func clearDeliveredNotifications(forDirectPeer peerIdentity: String) async {
        let threadID = MumboNotificationRequest.directThreadIdentifier(for: peerIdentity)
        await clearDeliveredNotifications(forThreadIdentifier: threadID)
    }

    private func clearDeliveredNotifications(forThreadIdentifier threadID: String) async {
        let tracked = postedIdentifiersByThread.removeValue(forKey: threadID) ?? []
        let delivered = await center.deliveredNotificationIdentifiers(forThreadIdentifier: threadID)
        let allIDs = Array(tracked.union(delivered))
        if !allIDs.isEmpty {
            center.removeDeliveredNotifications(withIdentifiers: allIDs)
        }
    }

    public func syncBadgeCount(_ count: Int, force: Bool = false) async {
        let clamped = max(0, count)
        if !force, lastSyncedBadgeCount == clamped {
            return
        }
        lastSyncedBadgeCount = clamped
        await center.setBadgeCount(clamped)
    }

    @discardableResult
    public func handleNotificationResponse(userInfo: [AnyHashable: Any]) -> Bool {
        guard let destination = MumboNotificationRequest.destination(from: userInfo) else {
            return false
        }
        onActivateDestination?(destination)
        return true
    }

    /// Convenience helper binding a `MumboSessionStore`'s mention/DM notification hooks
    /// and read-clearing hooks directly to this presenter.
    public func bind(
        to store: MumboSessionStore,
        onBeforeActivate: (() -> Void)? = nil
    ) {
        installDelegate()
        onActivateDestination = { [weak store] destination in
            onBeforeActivate?()
            store?.requestOpenNotificationDestination(destination)
        }
        store.onMentionNotification = { [weak self, weak store] message, channelID in
            guard let self, let store else { return }
            let channelName = store.channels.first(where: { $0.id == channelID })?.name ?? channelID
            let hideBody = store.preferences.notificationPreferences.hideMessageText
            let badge = store.totalUnreadBadgeCount
            Task { @MainActor [weak self] in
                await self?.postMention(
                    message: message,
                    channelID: channelID,
                    channelName: channelName,
                    hideMessageText: hideBody,
                    badgeCount: badge
                )
            }
        }
        store.onDirectMessageNotification = { [weak self, weak store] message, peerIdentity in
            guard let self, let store else { return }
            let hideBody = store.preferences.notificationPreferences.hideMessageText
            let badge = store.totalUnreadBadgeCount
            Task { @MainActor [weak self] in
                await self?.postDirectMessage(
                    message: message,
                    peerIdentity: peerIdentity,
                    hideMessageText: hideBody,
                    badgeCount: badge
                )
            }
        }
        store.onChannelConversationRead = { [weak self, weak store] channelID in
            guard let self else { return }
            let badge = store?.totalUnreadBadgeCount ?? 0
            Task { @MainActor [weak self] in
                await self?.clearDeliveredNotifications(forChannel: channelID)
                await self?.syncBadgeCount(badge)
            }
        }
        store.onDirectConversationRead = { [weak self, weak store] peerIdentity in
            guard let self else { return }
            let badge = store?.totalUnreadBadgeCount ?? 0
            Task { @MainActor [weak self] in
                await self?.clearDeliveredNotifications(forDirectPeer: peerIdentity)
                await self?.syncBadgeCount(badge)
            }
        }
        let initialBadge = store.totalUnreadBadgeCount
        Task { @MainActor [weak self] in
            await self?.syncBadgeCount(initialBadge, force: true)
        }
    }

    // MARK: - UNUserNotificationCenterDelegate

    nonisolated public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound, .list])
    }

    nonisolated public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let userInfo = response.notification.request.content.userInfo
        Task { @MainActor [weak self] in
            _ = self?.handleNotificationResponse(userInfo: userInfo)
            completionHandler()
        }
    }

    // MARK: - Formatting Helpers

    private static func localized(_ key: String) -> String {
        NSLocalizedString(
            key,
            tableName: nil,
            bundle: MumboAssets.localizationBundle,
            value: key,
            comment: ""
        )
    }

    private static func resolvedSenderName(from message: MumboChatMessage, fallback: String) -> String {
        let trimmed = message.senderName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed
        }
        let fallbackTrimmed = fallback.trimmingCharacters(in: .whitespacesAndNewlines)
        return fallbackTrimmed.isEmpty ? "Mumbo" : fallbackTrimmed
    }

    private static func formattedChannelName(_ name: String, fallbackID: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = trimmed.isEmpty ? fallbackID : trimmed
        return base.hasPrefix("#") ? base : "#\(base)"
    }

    private static func resolvedBody(
        for message: MumboChatMessage,
        hideMessageText: Bool,
        attachmentFallbackText: String
    ) -> String {
        guard !hideMessageText else {
            return ""
        }
        let trimmed = message.body.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed
        }
        if !message.attachmentIDs.isEmpty {
            return attachmentFallbackText
        }
        return ""
    }
}
