import MumboCore
@testable import MumboUI
import SwiftUI
import XCTest

#if canImport(AppKit)
import AppKit
#endif

@MainActor
final class MessageActionsUITests: XCTestCase {
    func testQuoteResolutionFindsDeletedAndMissingOriginals() {
        let original = MumboChatMessage(
            serverMessageID: "m-orig",
            senderID: "maya",
            senderName: "Maya",
            channelID: "studio",
            body: "Sound check at 3pm?"
        )
        let deleted = MumboChatMessage(
            serverMessageID: "m-del",
            senderID: "sam",
            senderName: "Sam",
            channelID: "studio",
            body: "",
            deletedAt: Date()
        )
        let list = [original, deleted]

        XCTAssertEqual(MumboQuoteResolution.resolve(replyToID: "m-orig", in: list), .found(original))
        XCTAssertEqual(MumboQuoteResolution.resolve(replyToID: "m-del", in: list), .deleted(deleted))
        XCTAssertEqual(MumboQuoteResolution.resolve(replyToID: "m-expired", in: list), .unavailable)
        XCTAssertEqual(MumboQuoteResolution.resolve(replyToID: nil, in: list), .unavailable)
    }

    func testStyleTokensAndQuickEmojis() {
        XCTAssertEqual(MumboReactionPolicy.quickEmojis.count, 6)
        XCTAssertEqual(MumboMessageActionsStyle.replyBarWidth, 2.5)
        XCTAssertEqual(MumboMessageActionsStyle.reactionPillMinHeight, 24)
        XCTAssertEqual(MumboMessageActionsStyle.composerBannerCornerRadius, 12)
    }

    func testPreviewTextHandlesBodyPhotosAndTombstone() {
        let textMsg = MumboChatMessage(
            serverMessageID: "m1", senderID: "alex", senderName: "Alex",
            channelID: "studio", body: "Line 1\nLine 2"
        )
        XCTAssertEqual(MumboMessageActionsStyle.previewText(for: textMsg), "Line 1 Line 2")

        let deletedMsg = textMsg.applyingDeletion()
        XCTAssertEqual(MumboMessageActionsStyle.previewText(for: deletedMsg), "Original message was deleted")

        let singlePhoto = MumboChatMessage(
            serverMessageID: "m2", senderID: "alex", senderName: "Alex",
            channelID: "studio", body: "", attachmentIDs: ["a1"]
        )
        XCTAssertEqual(MumboMessageActionsStyle.previewText(for: singlePhoto), "Photo")

        let multiPhoto = MumboChatMessage(
            serverMessageID: "m3", senderID: "alex", senderName: "Alex",
            channelID: "studio", body: "", attachmentIDs: ["a1", "a2", "a3"]
        )
        XCTAssertFalse(MumboMessageActionsStyle.previewText(for: multiPhoto).isEmpty)
    }

    #if os(macOS)
    func testGenerateMessageActionsReferenceScreenshotsWhenRequested() throws {
        guard ProcessInfo.processInfo.environment["MUMBO_CAPTURE_MESSAGE_ACTIONS_SCREENSHOTS"] == "1" else {
            return
        }

        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let outDir = repoRoot
            .appendingPathComponent("docs")
            .appendingPathComponent("ui-reference")
            .appendingPathComponent("message-actions")
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        let baseDate = Date(timeIntervalSince1970: 1_735_286_400)
        let channel = MumboChannel(
            id: "studio-lobby",
            parentID: "root",
            name: "Studio-Lobby",
            roomName: "mumbo-studio-lobby",
            createdAt: "2026-12-27T00:00:00Z",
            myPermissions: EffectivePermissions(manageMessages: true)
        )

        let messages: [MumboChatMessage] = [
            MumboChatMessage(
                serverMessageID: "msg-1",
                seq: 1,
                senderID: "maya",
                senderName: "Maya",
                channelID: channel.id,
                body: "Are we still on for the acoustic mix review at 3pm?",
                sentAt: baseDate
            ),
            MumboChatMessage(
                serverMessageID: "msg-2",
                seq: 2,
                senderID: "alex",
                senderName: "Alex",
                channelID: channel.id,
                body: "Yes! Updated the bounce with softer compression on the intro.",
                sentAt: baseDate.addingTimeInterval(45),
                replyToID: "msg-1",
                editedAt: baseDate.addingTimeInterval(70),
                reactions: [
                    MumboReactionSummary(emoji: "👍", count: 3, reactedByMe: true),
                    MumboReactionSummary(emoji: "🎉", count: 1, reactedByMe: false)
                ]
            ),
            MumboChatMessage(
                serverMessageID: "msg-3",
                seq: 3,
                senderID: "sam",
                senderName: "Sam",
                channelID: channel.id,
                body: "",
                sentAt: baseDate.addingTimeInterval(90),
                deletedAt: baseDate.addingTimeInterval(110)
            ),
            MumboChatMessage(
                serverMessageID: "msg-4",
                seq: 4,
                senderID: "pat",
                senderName: "Pat",
                channelID: channel.id,
                body: "Got it, hopping into voice now.",
                sentAt: baseDate.addingTimeInterval(125),
                replyToID: "msg-3",
                reactions: [
                    MumboReactionSummary(emoji: "❤️", count: 2, reactedByMe: false)
                ]
            )
        ]

        func savePNG<V: View>(_ view: V, width: CGFloat, height: CGFloat, name: String, scheme: ColorScheme) throws {
            let bg = scheme == .dark
                ? Color(red: 0.11, green: 0.11, blue: 0.12)
                : Color(red: 0.96, green: 0.96, blue: 0.97)
            let framed = view
                .frame(width: width, height: height)
                .background(bg)
                .environment(\.colorScheme, scheme)
            let appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            let hosting = NSHostingView(rootView: framed)
            hosting.appearance = appearance
            let window = NSWindow(
                contentRect: NSRect(x: 120, y: 120, width: width, height: height),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.appearance = appearance
            window.backgroundColor = scheme == .dark
                ? NSColor(calibratedRed: 0.11, green: 0.11, blue: 0.12, alpha: 1.0)
                : NSColor(calibratedRed: 0.96, green: 0.96, blue: 0.97, alpha: 1.0)
            window.contentView = hosting
            window.setContentSize(NSSize(width: width, height: height))
            window.orderFront(nil)
            window.display()
            hosting.layoutSubtreeIfNeeded()
            for _ in 0..<8 {
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                hosting.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
            }
            defer { window.orderOut(nil) }

            let destURL = outDir.appendingPathComponent(name)
            // Prefer real WindowServer capture so NSTextView / ScrollView / Dark Mode layers match onscreen rendering.
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            process.arguments = ["-x", "-o", "-l", String(window.windowNumber), destURL.path]
            try? process.run()
            process.waitUntilExit()
            if process.terminationStatus == 0,
               let attrs = try? FileManager.default.attributesOfItem(atPath: destURL.path),
               let size = attrs[.size] as? Int, size > 2048 {
                return
            }

            let bounds = hosting.bounds
            let scale: CGFloat = 2.0
            let rep = try XCTUnwrap(
                NSBitmapImageRep(
                    bitmapDataPlanes: nil,
                    pixelsWide: Int(bounds.width * scale),
                    pixelsHigh: Int(bounds.height * scale),
                    bitsPerSample: 8,
                    samplesPerPixel: 4,
                    hasAlpha: true,
                    isPlanar: false,
                    colorSpaceName: .deviceRGB,
                    bytesPerRow: 0,
                    bitsPerPixel: 0
                )
            )
            rep.size = bounds.size
            appearance?.performAsCurrentDrawingAppearance {
                hosting.cacheDisplay(in: bounds, to: rep)
            }
            let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            try png.write(to: destURL)
        }

        for scheme in [ColorScheme.light, ColorScheme.dark] {
            let suffix = scheme == .dark ? "dark" : "light"

            let timelineView = MessagesView(
                channel: channel,
                messages: messages,
                isJoined: true,
                localIdentity: "alex",
                onSendMessage: { _ in true },
                canManageMessages: true,
                onEditMessage: { _, _, _, _ in true },
                onDeleteMessage: { _ in true },
                onToggleReaction: { _, _ in true }
            )
            try savePNG(timelineView, width: 640, height: 520, name: "message-actions-timeline-\(suffix).png", scheme: scheme)

            let statesShowcase = VStack(alignment: .leading, spacing: 14) {
                Text("Message Action States")
                    .font(.headline)
                    .foregroundStyle(.primary)

                VStack(alignment: .leading, spacing: 6) {
                    Text("Composer — Reply Banner")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    MumboComposerActionBannerView(
                        mode: .reply(senderName: "Maya", preview: "Are we still on for the acoustic mix review at 3pm?"),
                        onCancel: {}
                    )
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("Composer — Edit Banner")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    MumboComposerActionBannerView(
                        mode: .edit(preview: "Updated the bounce with softer compression on the intro."),
                        onCancel: {}
                    )
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("Reaction Pills — Active & Inactive")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    MumboReactionPillsView(
                        reactions: [
                            MumboReactionSummary(emoji: "👍", count: 4, reactedByMe: true),
                            MumboReactionSummary(emoji: "❤️", count: 2, reactedByMe: false),
                            MumboReactionSummary(emoji: "🎉", count: 1, reactedByMe: true),
                            MumboReactionSummary(emoji: "😂", count: 5, reactedByMe: false)
                        ],
                        alignment: .leading,
                        onToggle: { _ in },
                        onAddReaction: {}
                    )
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("Quick Reaction Picker")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    MumboQuickReactionPickerView(
                        activeEmojis: ["👍"],
                        onSelectEmoji: { _ in }
                    )
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(scheme == .dark ? Color.white.opacity(0.08) : Color.white)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(scheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.10), lineWidth: 1)
                    )
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("Quoted Reply — Deleted Original & Tombstone")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    MumboQuotedReplyHeaderView(resolution: .deleted(messages[2]), isOutgoing: false, onTap: {})
                    MumboDeletedMessageBubbleView()
                }
            }
            .padding(20)
            try savePNG(statesShowcase, width: 520, height: 500, name: "message-actions-states-\(suffix).png", scheme: scheme)
        }
    }
    #endif
}
