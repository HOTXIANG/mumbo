import Foundation

/// A selectable `@user` or `@all` autocomplete entry for the chat composer.
public struct MumboMentionCandidate: Identifiable, Equatable, Sendable {
    public static let allToken = "all"
    public static let allCandidateID = "__mumbo_all__"

    public let id: String
    public let identity: String
    public let displayName: String
    public let alias: String?
    public let isAll: Bool
    public let isInActiveChannel: Bool
    public let isOnline: Bool
    public let hasAvatar: Bool
    public let avatarETag: String?

    public init(
        id: String? = nil,
        identity: String,
        displayName: String,
        alias: String? = nil,
        isAll: Bool = false,
        isInActiveChannel: Bool = false,
        isOnline: Bool = false,
        hasAvatar: Bool = false,
        avatarETag: String? = nil
    ) {
        self.isAll = isAll
        self.identity = isAll ? Self.allToken : identity.trimmingCharacters(in: .whitespacesAndNewlines)
        self.id = id ?? (isAll ? Self.allCandidateID : self.identity)
        let trimmedDisplay = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        self.displayName = trimmedDisplay.isEmpty ? self.identity : trimmedDisplay
        let trimmedAlias = alias?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.alias = (trimmedAlias?.isEmpty == false) ? trimmedAlias : nil
        self.isInActiveChannel = isInActiveChannel
        self.isOnline = isOnline
        self.hasAvatar = hasAvatar
        self.avatarETag = avatarETag
    }

    public static func allCandidate(displayName: String = "All") -> MumboMentionCandidate {
        MumboMentionCandidate(
            id: allCandidateID,
            identity: allToken,
            displayName: displayName,
            isAll: true,
            isInActiveChannel: true,
            isOnline: true,
            hasAvatar: false,
            avatarETag: nil
        )
    }
}

/// Active `@<query>` token detected at the composer caret position.
public struct MumboActiveMentionQuery: Equatable, Sendable {
    public let query: String
    public let tokenRangeUTF16: NSRange
    public let tokenRange: Range<String.Index>

    public init(query: String, tokenRangeUTF16: NSRange, tokenRange: Range<String.Index>) {
        self.query = query
        self.tokenRangeUTF16 = tokenRangeUTF16
        self.tokenRange = tokenRange
    }
}

/// Structured inline segment produced when splitting a chat message body for pill rendering.
public enum MumboMentionSegment: Equatable, Sendable {
    case text(String)
    case mentionAll(label: String)
    case mentionUser(identity: String, label: String, isSelf: Bool)
}

/// Validated structured mention metadata extracted for `CreateMessageRequest`.
public struct MumboExtractedMentions: Equatable, Sendable {
    public static let maxMentionIdentities = 50
    public static let maxIdentityLength = 128

    public let mentionIdentities: [String]
    public let mentionAll: Bool

    public init(mentionIdentities: [String] = [], mentionAll: Bool = false) {
        self.mentionIdentities = mentionIdentities
        self.mentionAll = mentionAll
    }
}

/// Pure, zero-dependency parser, ranker, and extractor for `@user` and `@all` mentions.
public enum MumboMentionParser {
    private static let allKeywordsLowercased: Set<String> = [
        "all",
        "everyone",
        "所有人",
        "全体"
    ]

    /// Detects an active `@<query>` token ending at `caretUTF16Offset`.
    /// Handles CJK text, punctuation, multi-byte UTF-16 ranges, and spaces cleanly
    /// while refusing to trigger inside email addresses such as `alice@example.com`.
    public static func activeQuery(
        in text: String,
        caretUTF16Offset: Int
    ) -> MumboActiveMentionQuery? {
        let utf16 = text.utf16
        let clampedOffset = max(0, min(caretUTF16Offset, utf16.count))
        guard clampedOffset > 0 else { return nil }

        let endUTF16 = utf16.index(utf16.startIndex, offsetBy: clampedOffset)
        guard let endIndex = String.Index(endUTF16, within: text) else {
            return nil
        }

        var cursor = endIndex
        while cursor > text.startIndex {
            let prev = text.index(before: cursor)
            let ch = text[prev]
            if ch == "@" {
                guard isValidMentionBoundary(beforeAtIn: text, atIndex: prev) else {
                    return nil
                }
                let queryStart = cursor
                let query = String(text[queryStart..<endIndex])
                let range = prev..<endIndex
                let nsRange = NSRange(range, in: text)
                return MumboActiveMentionQuery(
                    query: query,
                    tokenRangeUTF16: nsRange,
                    tokenRange: range
                )
            }
            if ch.isWhitespace || ch.isNewline {
                return nil
            }
            cursor = prev
        }
        return nil
    }

    /// Returns `true` when `@` at `atIndex` is allowed to start a mention token.
    /// Email addresses (`foo@bar.com`, `a.b@c.de`, `user_1@host`) are rejected because
    /// the character immediately preceding `@` is ASCII alphanumeric or email local-part punctuation.
    public static func isValidMentionBoundary(beforeAtIn text: String, atIndex: String.Index) -> Bool {
        guard atIndex > text.startIndex else { return true }
        let prev = text[text.index(before: atIndex)]
        if prev.isWhitespace || prev.isNewline {
            return true
        }
        guard let scalar = prev.unicodeScalars.first, prev.unicodeScalars.count == 1 else {
            // Multi-scalar emoji / grapheme cluster counts as a safe boundary.
            return true
        }
        let v = scalar.value
        // Reject ASCII letters, digits, and common email local-part chars before '@'.
        if (0x30...0x39).contains(v)
            || (0x41...0x5A).contains(v)
            || (0x61...0x7A).contains(v)
            || scalar == "." || scalar == "_" || scalar == "%" || scalar == "+" {
            return false
        }
        return true
    }

    /// Ranks and filters candidates for the composer autocomplete popover.
    /// - Pins `@all` first in channel mode and strictly hides it in DM mode.
    /// - Ranks active channel participants ahead of other online/recent server users.
    /// - Matches case-insensitive `query` against display name, local alias, or `@identity`.
    public static func rankCandidates(
        _ candidates: [MumboMentionCandidate],
        query: String,
        isDirectMessage: Bool,
        allDisplayName: String = "All",
        maxResults: Int = 20
    ) -> [MumboMentionCandidate] {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        // Deduplicate non-@all candidates by canonical lowercased identity.
        var byIdentity: [String: MumboMentionCandidate] = [:]
        var explicitAllCandidate: MumboMentionCandidate?

        for candidate in candidates {
            if candidate.isAll {
                if !isDirectMessage {
                    explicitAllCandidate = candidate
                }
                continue
            }
            let key = candidate.identity.lowercased()
            guard !key.isEmpty else { continue }
            if let existing = byIdentity[key] {
                let prefersNew = (!existing.isInActiveChannel && candidate.isInActiveChannel)
                    || (existing.isInActiveChannel == candidate.isInActiveChannel && !existing.isOnline && candidate.isOnline)
                    || (existing.avatarETag == nil && candidate.avatarETag != nil)
                if prefersNew {
                    byIdentity[key] = candidate
                }
            } else {
                byIdentity[key] = candidate
            }
        }

        var results: [MumboMentionCandidate] = []

        if !isDirectMessage {
            let allCandidate = explicitAllCandidate ?? .allCandidate(displayName: allDisplayName)
            let matchesAll: Bool = {
                guard !trimmedQuery.isEmpty else { return true }
                if allCandidate.identity.lowercased().contains(trimmedQuery)
                    || allCandidate.displayName.lowercased().contains(trimmedQuery) {
                    return true
                }
                return allKeywordsLowercased.contains { $0.contains(trimmedQuery) }
            }()
            if matchesAll {
                results.append(allCandidate)
            }
        }

        let filteredUsers = byIdentity.values.compactMap { candidate -> (MumboMentionCandidate, Int)? in
            if trimmedQuery.isEmpty {
                return (candidate, 0)
            }
            let idLower = candidate.identity.lowercased()
            let displayLower = candidate.displayName.lowercased()
            let aliasLower = candidate.alias?.lowercased() ?? ""
            if idLower.hasPrefix(trimmedQuery) || displayLower.hasPrefix(trimmedQuery) || aliasLower.hasPrefix(trimmedQuery) {
                return (candidate, 0)
            }
            if idLower.contains(trimmedQuery) || displayLower.contains(trimmedQuery) || aliasLower.contains(trimmedQuery) {
                return (candidate, 1)
            }
            return nil
        }

        let sortedUsers = filteredUsers.sorted { lhs, rhs in
            let l = lhs.0
            let r = rhs.0
            if l.isInActiveChannel != r.isInActiveChannel {
                return l.isInActiveChannel && !r.isInActiveChannel
            }
            if l.isOnline != r.isOnline {
                return l.isOnline && !r.isOnline
            }
            if lhs.1 != rhs.1 {
                return lhs.1 < rhs.1
            }
            let nameCmp = l.displayName.localizedCaseInsensitiveCompare(r.displayName)
            if nameCmp != .orderedSame {
                return nameCmp == .orderedAscending
            }
            return l.identity.localizedCaseInsensitiveCompare(r.identity) == .orderedAscending
        }.map(\.0)

        results.append(contentsOf: sortedUsers)
        if maxResults > 0 && results.count > maxResults {
            return Array(results.prefix(maxResults))
        }
        return results
    }

    /// Replaces the active `@<query>` token in `text` with `@<identity>` (plus a trailing space
    /// unless a space already follows), returning the updated string and UTF-16 caret offset.
    public static func replaceActiveQuery(
        _ query: MumboActiveMentionQuery,
        in text: String,
        with candidate: MumboMentionCandidate,
        insertTrailingSpace: Bool = true
    ) -> (text: String, newCaretUTF16Offset: Int) {
        let token = candidate.isAll ? "@\(MumboMentionCandidate.allToken)" : "@\(candidate.identity)"
        let alreadyFollowedBySpace: Bool = {
            guard query.tokenRange.upperBound < text.endIndex else { return false }
            return text[query.tokenRange.upperBound].isWhitespace
        }()
        let suffix = (insertTrailingSpace && !alreadyFollowedBySpace) ? " " : ""
        let replacement = token + suffix

        var updated = text
        updated.replaceSubrange(query.tokenRange, with: replacement)

        let prefixUTF16Count = text[..<query.tokenRange.lowerBound].utf16.count
        let newOffset = prefixUTF16Count + replacement.utf16.count + (alreadyFollowedBySpace && insertTrailingSpace ? 1 : 0)
        return (updated, min(newOffset, updated.utf16.count))
    }

    /// Extracts validated, deduplicated structured mention metadata for sending.
    /// Strictly forces `mentionAll = false` in DM mode and verifies that selected identities
    /// remain present in `text` (preventing phantom mentions after backspace edits).
    public static func extractMentions(
        from text: String,
        selectedIdentities: [String] = [],
        knownCandidates: [MumboMentionCandidate] = [],
        isDirectMessage: Bool
    ) -> MumboExtractedMentions {
        let parsedTokens = scanMentionTokens(in: text)
        guard !parsedTokens.isEmpty else {
            return MumboExtractedMentions()
        }

        var canonicalByLower: [String: String] = [:]
        for candidate in knownCandidates where !candidate.isAll {
            let trimmed = candidate.identity.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                canonicalByLower[trimmed.lowercased()] = trimmed
            }
        }
        for selected in selectedIdentities {
            let trimmed = selected.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && trimmed.lowercased() != MumboMentionCandidate.allToken {
                canonicalByLower[trimmed.lowercased()] = trimmed
            }
        }

        var mentionAll = false
        var identities: [String] = []
        var seen: Set<String> = []

        for token in parsedTokens {
            let lower = token.token.lowercased()
            if allKeywordsLowercased.contains(lower) {
                if !isDirectMessage && (lower == "all" || lower == "所有人") {
                    mentionAll = true
                }
                continue
            }
            if let canonical = canonicalByLower[lower],
               let sanitized = sanitizeIdentity(canonical) {
                let dedupKey = sanitized.lowercased()
                if seen.insert(dedupKey).inserted {
                    identities.append(sanitized)
                    if identities.count >= MumboExtractedMentions.maxMentionIdentities {
                        break
                    }
                }
            }
        }

        return MumboExtractedMentions(
            mentionIdentities: identities,
            mentionAll: isDirectMessage ? false : mentionAll
        )
    }

    /// Normalizes a list of identity strings to match the server OpenAPI contract
    /// (trimmed, deduplicated preserving order, non-empty, no control chars, max 50 items / 128 chars).
    public static func sanitizeIdentities(_ raw: [String]) -> [String] {
        var result: [String] = []
        var seen: Set<String> = []
        for entry in raw {
            guard let clean = sanitizeIdentity(entry) else { continue }
            let key = clean.lowercased()
            if seen.insert(key).inserted {
                result.append(clean)
                if result.count >= MumboExtractedMentions.maxMentionIdentities {
                    break
                }
            }
        }
        return result
    }

    public static func sanitizeIdentity(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= MumboExtractedMentions.maxIdentityLength else {
            return nil
        }
        guard !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            return nil
        }
        return trimmed
    }

    /// Returns `true` when structured mention metadata targets `localIdentity` or `@all`
    /// (never treating `@all` as targeting self on a direct message).
    public static func isMentioning(
        mentionIdentities: [String],
        mentionAll: Bool,
        localIdentity: String?,
        isDirectMessage: Bool = false
    ) -> Bool {
        if !isDirectMessage && mentionAll {
            return true
        }
        guard let local = localIdentity?.trimmingCharacters(in: .whitespacesAndNewlines),
              !local.isEmpty else {
            return false
        }
        let localLower = local.lowercased()
        return mentionIdentities.contains {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == localLower
        }
    }

    public static func isMentioning(message: MumboChatMessage, localIdentity: String?) -> Bool {
        isMentioning(
            mentionIdentities: message.mentionIdentities,
            mentionAll: message.mentionAll,
            localIdentity: localIdentity,
            isDirectMessage: message.kind == .directMessage
        )
    }

    /// Centralized notification gating rule for `@user` and `@all` mentions.
    public static func shouldNotifyMention(
        notificationsEnabled: Bool,
        chatMentionEnabled: Bool,
        isFromSelf: Bool,
        isIgnored: Bool,
        isMentioningSelf: Bool,
        isFocused: Bool = false
    ) -> Bool {
        notificationsEnabled
            && chatMentionEnabled
            && !isFromSelf
            && !isIgnored
            && !isFocused
            && isMentioningSelf
    }

    /// Splits a message body into plain text and structured `@user` / `@all` pill segments.
    /// Email addresses are left untouched as plain text.
    public static func segments(
        for text: String,
        mentionIdentities: [String],
        mentionAll: Bool,
        localIdentity: String?,
        candidateNamesByID: [String: String] = [:],
        isDirectMessage: Bool = false,
        allDisplayLabel: String? = nil
    ) -> [MumboMentionSegment] {
        guard !text.isEmpty else { return [] }
        let tokens = scanMentionTokens(in: text)
        guard !tokens.isEmpty else { return [.text(text)] }

        var canonicalMentions: [String: String] = [:]
        for id in mentionIdentities {
            let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                canonicalMentions[trimmed.lowercased()] = trimmed
            }
        }
        var namesByLower: [String: String] = [:]
        for (id, name) in candidateNamesByID {
            let trimmedID = id.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedID.isEmpty && !trimmedName.isEmpty {
                namesByLower[trimmedID.lowercased()] = trimmedName
            }
        }
        let localLower = localIdentity?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        var segments: [MumboMentionSegment] = []
        var cursor = text.startIndex

        for parsed in tokens {
            let lower = parsed.token.lowercased()
            let replacement: MumboMentionSegment?
            if !isDirectMessage && mentionAll && (lower == "all" || lower == "所有人") {
                let label = (allDisplayLabel?.isEmpty == false) ? "@\(allDisplayLabel!)" : "@\(parsed.token)"
                replacement = .mentionAll(label: label)
            } else if let canonicalID = canonicalMentions[lower] {
                let label = "@\(namesByLower[lower] ?? canonicalID)"
                let isSelf = (localLower != nil && lower == localLower)
                replacement = .mentionUser(identity: canonicalID, label: label, isSelf: isSelf)
            } else {
                replacement = nil
            }

            guard let replacement else { continue }
            if cursor < parsed.range.lowerBound {
                segments.append(.text(String(text[cursor..<parsed.range.lowerBound])))
            }
            segments.append(replacement)
            cursor = parsed.range.upperBound
        }

        if cursor < text.endIndex {
            segments.append(.text(String(text[cursor..<text.endIndex])))
        }
        return segments.isEmpty ? [.text(text)] : segments
    }

    // MARK: - Internal Token Scanner

    private struct ScannedToken {
        let token: String
        let range: Range<String.Index>
    }

    private static func scanMentionTokens(in text: String) -> [ScannedToken] {
        var found: [ScannedToken] = []
        var index = text.startIndex

        while index < text.endIndex {
            if text[index] == "@", isValidMentionBoundary(beforeAtIn: text, atIndex: index) {
                let tokenStart = text.index(after: index)
                var tokenEnd = tokenStart
                while tokenEnd < text.endIndex, isMentionTokenCharacter(text[tokenEnd]) {
                    tokenEnd = text.index(after: tokenEnd)
                }
                if tokenEnd > tokenStart {
                    let token = String(text[tokenStart..<tokenEnd])
                    found.append(ScannedToken(token: token, range: index..<tokenEnd))
                    index = tokenEnd
                    continue
                }
            }
            index = text.index(after: index)
        }
        return found
    }

    private static func isMentionTokenCharacter(_ ch: Character) -> Bool {
        if ch.isWhitespace || ch.isNewline { return false }
        if ch == "@" { return false }
        if ch.isPunctuation {
            return ch == "_" || ch == "-" || ch == "."
        }
        // Reject common CJK/ASCII delimiters and symbols that terminate a mention token.
        if let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 {
            switch scalar.value {
            case 0x3001, 0x3002, 0xFF0C, 0xFF01, 0xFF1F, 0xFF1A, 0xFF1B,
                 0xFF08, 0xFF09, 0x3010, 0x3011, 0x300A, 0x300B, 0x300C, 0x300D,
                 0x300E, 0x300F, 0x002C, 0x003B, 0x003A, 0x0021, 0x003F,
                 0x0028, 0x0029, 0x005B, 0x005D, 0x007B, 0x007D, 0x003C, 0x003E,
                 0x002F, 0x005C, 0x007C, 0x0022, 0x0027, 0x0060:
                return false
            default:
                break
            }
        }
        return true
    }
}
