import MumboCore
import SwiftUI

// MARK: - Operator Authentication Sheet

public struct AdminAuthSheet: View {
    @ObservedObject var store: MumboSessionStore
    @Environment(\.dismiss) private var dismiss

    @State private var tokenInput: String = ""
    @State private var isSubmitting: Bool = false
    @State private var localError: String?

    public init(store: MumboSessionStore) {
        self.store = store
    }

    private var isAdminAPIUnavailable: Bool {
        store.serverInfo?.isAdminAPIExplicitlyUnavailable == true
    }

    public var body: some View {
        NavigationStack {
            Form {
                if let session = store.adminSession {
                    Section(l10n("Active Operator Session")) {
                        LabeledContent(l10n("Subject"), value: session.subject)
                        LabeledContent(l10n("Role")) {
                            Text(session.role.displayName)
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(roleTint(session.role).opacity(0.16), in: Capsule())
                                .foregroundStyle(roleTint(session.role))
                        }
                        LabeledContent(l10n("Auth Method"), value: session.authMethod)
                        if let expiresAt = session.expiresAt, !expiresAt.isEmpty {
                            LabeledContent(l10n("Expires"), value: expiresAt)
                                .font(.caption)
                        }
                    }

                    Section {
                        Button(role: .destructive) {
                            Task {
                                await store.logoutAdmin()
                                dismiss()
                            }
                        } label: {
                            Label(l10n("Sign Out Operator Session"), systemImage: "rectangle.portrait.and.arrow.right")
                        }
                    }
                } else {
                    Section {
                        Label {
                            Text(l10n("An Operator Token (MUMBO_ADMIN_BOOTSTRAP_TOKEN) is for server administration and is separate from a normal user account password."))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } icon: {
                            Image(systemName: "shield.lefthalf.filled")
                                .foregroundStyle(Color.accentColor)
                        }
                    } header: {
                        Text(l10n("About Operator Tokens"))
                    }

                    if isAdminAPIUnavailable {
                        Section {
                            VStack(alignment: .leading, spacing: 8) {
                                Label(l10n("Admin API Unavailable on This Listener"), systemImage: "exclamationmark.shield.fill")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.orange)
                                Text(l10n(MumboAccountAuthCopy.adminAPIUnavailableMessage))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(.vertical, 4)
                            .accessibilityElement(children: .combine)
                        }
                    } else {
                        if let localError {
                            Section {
                                Label(localError, systemImage: "exclamationmark.triangle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.red)
                                    .accessibilityLabel(localError)
                            }
                        }

                        Section {
                            SecureField(l10n("Operator bootstrap or bearer token"), text: $tokenInput)
                                .accessibilityLabel(l10n("Operator Token"))
                        } header: {
                            Text(l10n("Operator Credentials"))
                        } footer: {
                            Text(l10n("Tokens are kept in memory for this connection only and are never written to disk or logs."))
                                .font(.caption2)
                        }
                    }
                }
            }
            #if os(macOS)
            .formStyle(.grouped)
            .frame(minWidth: 440, minHeight: 300)
            #endif
            .navigationTitle(l10n("Moderation Console"))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(l10n("Close")) {
                        tokenInput = ""
                        InteractionFeedback.cancel()
                        dismiss()
                    }
                    .disabled(isSubmitting)
                }
                if !store.isAdminAuthenticated && !isAdminAPIUnavailable {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(l10n("Sign In")) {
                            submit()
                        }
                        .disabled(isSubmitting || tokenInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
            .onDisappear {
                tokenInput = ""
            }
        }
    }

    private func submit() {
        localError = nil
        let secret = tokenInput
        tokenInput = ""
        isSubmitting = true
        Task {
            let ok = await store.authenticateAdmin(token: secret)
            isSubmitting = false
            if ok {
                InteractionFeedback.action()
                dismiss()
            } else {
                localError = store.moderationError.map(l10n) ?? l10n("Authentication failed.")
            }
        }
    }

    private func l10n(_ key: String) -> String {
        NSLocalizedString(
            key,
            tableName: nil,
            bundle: MumboAssets.localizationBundle,
            value: key,
            comment: ""
        )
    }

    private func roleTint(_ role: MumboAdminRole) -> Color {
        switch role {
        case .admin: return .red
        case .moderator: return .orange
        case .viewer: return .blue
        }
    }
}

// MARK: - Participant Kick / Ban Modal

public struct ParticipantModerationTarget: Identifiable, Equatable, Sendable {
    public enum Action: Equatable, Sendable {
        case kick
        case ban
    }

    public let id: String
    public let participant: MumboParticipant
    public let action: Action

    public init(participant: MumboParticipant, action: Action) {
        self.id = "\(action):\(participant.id)"
        self.participant = participant
        self.action = action
    }
}

public struct ParticipantKickBanSheet: View {
    let target: ParticipantModerationTarget
    let onKick: (_ participant: MumboParticipant, _ reason: String?) async -> Bool
    let onBan: (_ participant: MumboParticipant, _ reason: String?, _ expiresAt: String?, _ disconnectActive: Bool) async -> Bool

    @Environment(\.dismiss) private var dismiss

    @State private var reason: String = ""
    @State private var durationPreset: MumboBanDurationPreset = .oneHour
    @State private var disconnectActive: Bool = true
    @State private var isConfirmingDestructive: Bool = false
    @State private var isSubmitting: Bool = false

    public init(
        target: ParticipantModerationTarget,
        onKick: @escaping (_ participant: MumboParticipant, _ reason: String?) async -> Bool,
        onBan: @escaping (_ participant: MumboParticipant, _ reason: String?, _ expiresAt: String?, _ disconnectActive: Bool) async -> Bool
    ) {
        self.target = target
        self.onKick = onKick
        self.onBan = onBan
    }

    private var isBan: Bool {
        target.action == .ban
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section("Participant") {
                    LabeledContent("Display Name", value: target.participant.displayName)
                    LabeledContent("Identity") {
                        Text(target.participant.id)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }

                Section("Reason") {
                    TextField("Optional moderation reason", text: $reason, axis: .vertical)
                        .lineLimit(2...4)
                        .accessibilityLabel("Moderation Reason")
                }

                if isBan {
                    Section("Ban Duration") {
                        Picker("Duration", selection: $durationPreset) {
                            ForEach(MumboBanDurationPreset.allCases) { preset in
                                Text(preset.displayName).tag(preset)
                            }
                        }
                        Toggle("Disconnect active sessions immediately", isOn: $disconnectActive)
                    }
                }
            }
            #if os(macOS)
            .formStyle(.grouped)
            .frame(minWidth: 420, minHeight: isBan ? 340 : 260)
            #endif
            .navigationTitle(isBan ? "Ban Participant" : "Kick Participant")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        InteractionFeedback.cancel()
                        dismiss()
                    }
                    .disabled(isSubmitting)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isBan ? "Ban…" : "Kick…", role: .destructive) {
                        isConfirmingDestructive = true
                    }
                    .disabled(isSubmitting)
                }
            }
            .alert(
                isBan ? "Confirm Ban" : "Confirm Kick",
                isPresented: $isConfirmingDestructive
            ) {
                Button(isBan ? "Ban \(target.participant.displayName)" : "Kick \(target.participant.displayName)", role: .destructive) {
                    executeAction()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                if isBan {
                    Text("Ban \"\(target.participant.displayName)\" (\(durationPreset.displayName))? They will be blocked from rejoining until the ban expires or is removed.")
                } else {
                    Text("Kick \"\(target.participant.displayName)\" from their current channel?")
                }
            }
        }
    }

    private func executeAction() {
        isSubmitting = true
        let trimmedReason = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalReason = trimmedReason.isEmpty ? nil : trimmedReason
        Task {
            let ok: Bool
            if isBan {
                ok = await onBan(
                    target.participant,
                    finalReason,
                    durationPreset.expiresAtISO8601(),
                    disconnectActive
                )
            } else {
                ok = await onKick(target.participant, finalReason)
            }
            isSubmitting = false
            if ok {
                InteractionFeedback.action()
                dismiss()
            }
        }
    }
}

// MARK: - Ban List Management Sheet

public struct BanListSheet: View {
    @ObservedObject var store: MumboSessionStore
    @Environment(\.dismiss) private var dismiss

    @State private var searchText: String = ""
    @State private var includeExpired: Bool = false
    @State private var showingCreateBan: Bool = false
    @State private var editingBan: AdminBan?
    @State private var banPendingDelete: AdminBan?
    @State private var conflictMessage: String?
    @State private var actionError: String?

    public init(store: MumboSessionStore) {
        self.store = store
    }

    private var filteredBans: [AdminBan] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return store.adminBans }
        return store.adminBans.filter { ban in
            (ban.identity?.lowercased().contains(query) ?? false)
                || (ban.ipCIDR?.lowercased().contains(query) ?? false)
                || ban.reason.lowercased().contains(query)
                || ban.id.lowercased().contains(query)
        }
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let conflictMessage {
                    VersionConflictBannerView(message: conflictMessage) {
                        self.conflictMessage = nil
                        Task { await store.refreshBans(includeExpired: includeExpired) }
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
                }

                if let actionError {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                        Text(actionError)
                            .font(.caption)
                            .foregroundStyle(.red)
                        Spacer()
                        Button("Dismiss") { self.actionError = nil }
                            .font(.caption2)
                    }
                    .padding(10)
                    .background(Color.red.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
                }

                HStack(spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .foregroundStyle(.secondary)
                        TextField("Search identity, IPv4/IPv6 CIDR, or reason", text: $searchText)
                            .textFieldStyle(.plain)
                        if !searchText.isEmpty {
                            Button {
                                searchText = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.systemGray5, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                    Toggle("Expired", isOn: $includeExpired)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .fixedSize()
                }
                .padding(12)

                Divider()

                if store.isLoadingBans && store.adminBans.isEmpty {
                    ProgressView("Loading bans…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if filteredBans.isEmpty {
                    ContentUnavailableView(
                        searchText.isEmpty ? "No Active Bans" : "No Matching Bans",
                        systemImage: "hand.raised.slash",
                        description: Text(searchText.isEmpty ? "No ban rules are configured on this server." : "Try a different search query.")
                    )
                } else {
                    List {
                        ForEach(filteredBans) { ban in
                            BanRowView(
                                ban: ban,
                                canEdit: store.canModerateParticipants && (!ban.isIPMasked || store.canManageIPBans),
                                onEdit: { editingBan = ban },
                                onDelete: { banPendingDelete = ban }
                            )
                        }
                    }
                    .mumboScrollEdgeEffect(edges: [.top, .bottom], style: .soft, hasContent: !filteredBans.isEmpty)
                }
            }
            #if os(macOS)
            .frame(minWidth: 620, minHeight: 460)
            #endif
            .navigationTitle("Ban List")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
                ToolbarItemGroup(placement: .automatic) {
                    Button {
                        Task { await store.refreshBans(includeExpired: includeExpired) }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .help("Refresh ban list")

                    if store.canModerateParticipants {
                        Button {
                            showingCreateBan = true
                        } label: {
                            Label("Add Ban", systemImage: "plus")
                        }
                    }
                }
            }
            .task {
                await store.refreshBans(includeExpired: includeExpired)
            }
            .onChange(of: includeExpired) { _, next in
                Task { await store.refreshBans(includeExpired: next) }
            }
            .sheet(isPresented: $showingCreateBan) {
                BanEditorSheet(
                    existingBan: nil,
                    canManageIPBans: store.canManageIPBans,
                    onCreate: { identity, ipCIDR, reason, expiresAt, disconnectActive in
                        await store.createBan(
                            identity: identity,
                            ipCIDR: ipCIDR,
                            reason: reason,
                            expiresAt: expiresAt,
                            disconnectActive: disconnectActive
                        )
                    },
                    onUpdate: nil
                )
            }
            .sheet(item: $editingBan) { ban in
                BanEditorSheet(
                    existingBan: ban,
                    canManageIPBans: store.canManageIPBans,
                    onCreate: nil,
                    onUpdate: { identity, ipCIDR, reason, expiry in
                        let result = await store.updateBan(
                            id: ban.id,
                            identity: identity,
                            ipCIDR: ipCIDR,
                            reason: reason,
                            expiry: expiry,
                            expectedVersion: ban.version
                        )
                        if case let .failure(err) = result, err.isVersionConflict {
                            conflictMessage = err.localizedDescription
                        }
                        return result
                    }
                )
            }
            .alert(
                "Delete Ban Rule?",
                isPresented: Binding(
                    get: { banPendingDelete != nil },
                    set: { if !$0 { banPendingDelete = nil } }
                ),
                presenting: banPendingDelete
            ) { ban in
                Button("Delete Ban", role: .destructive) {
                    let target = ban
                    banPendingDelete = nil
                    Task {
                        let result = await store.deleteBan(id: target.id, expectedVersion: target.version)
                        if case let .failure(err) = result {
                            if err.isVersionConflict {
                                conflictMessage = err.localizedDescription
                            } else {
                                actionError = err.localizedDescription
                            }
                        }
                    }
                }
                Button("Cancel", role: .cancel) {
                    banPendingDelete = nil
                }
            } message: { ban in
                let label = ban.identity ?? ban.ipCIDR ?? ban.id
                Text("Remove ban rule for \"\(label)\"?")
            }
        }
    }
}

private struct BanRowView: View {
    let ban: AdminBan
    let canEdit: Bool
    let onEdit: () -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    if let identity = ban.identity, !identity.isEmpty {
                        Label(identity, systemImage: "person.fill.xmark")
                            .font(.subheadline.weight(.semibold))
                    }
                    if let ipCIDR = ban.ipCIDR, !ipCIDR.isEmpty {
                        HStack(spacing: 3) {
                            Image(systemName: ban.isIPMasked ? "eye.slash.fill" : "network")
                                .font(.caption2)
                            Text(ipCIDR)
                                .font(.caption.monospaced())
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            (ban.isIPMasked ? Color.secondary : Color.orange).opacity(0.14),
                            in: Capsule()
                        )
                        .foregroundStyle(ban.isIPMasked ? Color.secondary : Color.orange)
                        .help(ban.isIPMasked ? "Masked IP/CIDR (admin role required to view full IP)" : "IPv4/IPv6 CIDR")
                    }
                }

                if !ban.reason.isEmpty {
                    Text(ban.reason)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                HStack(spacing: 8) {
                    Text(ban.isPermanent ? "Permanent" : "Expires: \(ban.expiresAt ?? "")")
                        .font(.caption2)
                        .foregroundStyle(ban.isPermanent ? .red : .secondary)
                    Text("v\(ban.version)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }

            Spacer()

            if canEdit {
                HStack(spacing: 6) {
                    Button("Edit", action: onEdit)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    Button(role: .destructive, action: onDelete) {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityLabel("Delete ban")
                }
            }
        }
        .padding(.vertical, 4)
    }
}

public struct BanEditorSheet: View {
    let existingBan: AdminBan?
    let canManageIPBans: Bool
    let onCreate: ((_ identity: String?, _ ipCIDR: String?, _ reason: String, _ expiresAt: String?, _ disconnectActive: Bool) async -> Result<AdminBan, MumboModerationActionError>)?
    let onUpdate: ((_ identity: String?, _ ipCIDR: String?, _ reason: String?, _ expiry: AdminUpdateBanRequest.ExpiryPatch) async -> Result<AdminBan, MumboModerationActionError>)?

    @Environment(\.dismiss) private var dismiss

    @State private var identity: String
    @State private var ipCIDR: String
    @State private var reason: String
    @State private var durationPreset: MumboBanDurationPreset
    @State private var updateExpiry: Bool
    @State private var disconnectActive: Bool = true
    @State private var submissionError: String?
    @State private var isSubmitting: Bool = false

    public init(
        existingBan: AdminBan?,
        canManageIPBans: Bool,
        onCreate: ((_ identity: String?, _ ipCIDR: String?, _ reason: String, _ expiresAt: String?, _ disconnectActive: Bool) async -> Result<AdminBan, MumboModerationActionError>)?,
        onUpdate: ((_ identity: String?, _ ipCIDR: String?, _ reason: String?, _ expiry: AdminUpdateBanRequest.ExpiryPatch) async -> Result<AdminBan, MumboModerationActionError>)?
    ) {
        self.existingBan = existingBan
        self.canManageIPBans = canManageIPBans
        self.onCreate = onCreate
        self.onUpdate = onUpdate
        _identity = State(initialValue: existingBan?.identity ?? "")
        _ipCIDR = State(initialValue: (existingBan?.isIPMasked == true) ? "" : (existingBan?.ipCIDR ?? ""))
        _reason = State(initialValue: existingBan?.reason ?? "")
        _durationPreset = State(initialValue: (existingBan?.isPermanent ?? true) ? .permanent : .oneHour)
        _updateExpiry = State(initialValue: existingBan == nil)
    }

    private var cidrValidation: Result<MumboValidatedCIDR, MumboCIDRValidationError>? {
        let trimmed = ipCIDR.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return MumboCIDRValidator.validate(trimmed)
    }

    private var canSubmit: Bool {
        guard !isSubmitting else { return false }
        let hasIdentity = !identity.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasIP = !ipCIDR.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if !hasIdentity && !hasIP { return false }
        if let cidrValidation, case .failure = cidrValidation { return false }
        if hasIP && !canManageIPBans { return false }
        return true
    }

    public var body: some View {
        NavigationStack {
            Form {
                if let submissionError {
                    Section {
                        Label(submissionError, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }

                Section("Target") {
                    TextField("User Identity (optional if IP/CIDR set)", text: $identity)
                        .accessibilityLabel("Ban Target Identity")

                    TextField("IPv4 or IPv6 CIDR (e.g. 203.0.113.0/24 or 2001:db8::/32)", text: $ipCIDR)
                        .disabled(!canManageIPBans)
                        .accessibilityLabel("IPv4 or IPv6 CIDR")

                    if !canManageIPBans {
                        Text("Admin role is required to create or modify IP/CIDR bans.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    } else if let cidrValidation {
                        switch cidrValidation {
                        case let .success(validated):
                            Label(
                                "Valid \(validated.family == .ipv4 ? "IPv4" : "IPv6") CIDR: \(validated.canonicalCIDR)",
                                systemImage: "checkmark.circle.fill"
                            )
                            .font(.caption)
                            .foregroundStyle(.green)
                        case let .failure(err):
                            Label(err.localizedDescription, systemImage: "xmark.octagon.fill")
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    }
                }

                Section("Reason & Expiry") {
                    TextField("Reason", text: $reason, axis: .vertical)
                        .lineLimit(2...4)

                    if existingBan != nil {
                        Toggle("Update expiry", isOn: $updateExpiry)
                    }

                    if updateExpiry {
                        Picker("Duration", selection: $durationPreset) {
                            ForEach(MumboBanDurationPreset.allCases) { preset in
                                Text(preset.displayName).tag(preset)
                            }
                        }
                    }

                    if existingBan == nil {
                        Toggle("Disconnect matching active sessions", isOn: $disconnectActive)
                    }
                }
            }
            #if os(macOS)
            .formStyle(.grouped)
            .frame(minWidth: 460, minHeight: 360)
            #endif
            .navigationTitle(existingBan == nil ? "Add Ban" : "Edit Ban")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        InteractionFeedback.cancel()
                        dismiss()
                    }
                    .disabled(isSubmitting)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(existingBan == nil ? "Create" : "Save") {
                        submit()
                    }
                    .disabled(!canSubmit)
                }
            }
        }
    }

    private func submit() {
        submissionError = nil
        isSubmitting = true
        let trimmedID = identity.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedIP = ipCIDR.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedReason = reason.trimmingCharacters(in: .whitespacesAndNewlines)

        Task {
            let result: Result<AdminBan, MumboModerationActionError>
            if let onCreate, existingBan == nil {
                result = await onCreate(
                    trimmedID.isEmpty ? nil : trimmedID,
                    trimmedIP.isEmpty ? nil : trimmedIP,
                    trimmedReason,
                    durationPreset.expiresAtISO8601(),
                    disconnectActive
                )
            } else if let onUpdate {
                let expiryPatch: AdminUpdateBanRequest.ExpiryPatch
                if !updateExpiry {
                    expiryPatch = .unchanged
                } else if let iso = durationPreset.expiresAtISO8601() {
                    expiryPatch = .set(iso)
                } else {
                    expiryPatch = .clearPermanent
                }
                result = await onUpdate(
                    trimmedID.isEmpty ? nil : trimmedID,
                    canManageIPBans ? (trimmedIP.isEmpty ? nil : trimmedIP) : nil,
                    trimmedReason,
                    expiryPatch
                )
            } else {
                isSubmitting = false
                return
            }

            isSubmitting = false
            switch result {
            case .success:
                InteractionFeedback.action()
                dismiss()
            case let .failure(err):
                submissionError = err.localizedDescription
            }
        }
    }
}

// MARK: - Registered Users Management Sheet

public struct RegisteredUsersSheet: View {
    @ObservedObject var store: MumboSessionStore
    @Environment(\.dismiss) private var dismiss

    @State private var searchText: String = ""
    @State private var roleFilter: String = ""
    @State private var statusFilter: RegisteredUserStatus?
    @State private var showingCreateUser: Bool = false
    @State private var editingUser: RegisteredUser?
    @State private var userPendingDelete: RegisteredUser?
    @State private var conflictMessage: String?
    @State private var actionError: String?

    public init(store: MumboSessionStore) {
        self.store = store
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let conflictMessage {
                    VersionConflictBannerView(message: conflictMessage) {
                        self.conflictMessage = nil
                        Task { await reload() }
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
                }

                if let actionError {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                        Text(actionError)
                            .font(.caption)
                            .foregroundStyle(.red)
                        Spacer()
                        Button("Dismiss") { self.actionError = nil }
                            .font(.caption2)
                    }
                    .padding(10)
                    .background(Color.red.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
                }

                HStack(spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .foregroundStyle(.secondary)
                        TextField("Search user ID, identity, or name", text: $searchText)
                            .textFieldStyle(.plain)
                            .onSubmit {
                                Task { await reload() }
                            }
                        if !searchText.isEmpty {
                            Button {
                                searchText = ""
                                Task { await reload() }
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.systemGray5, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                    Picker("Status", selection: $statusFilter) {
                        Text("All").tag(Optional<RegisteredUserStatus>.none)
                        ForEach(RegisteredUserStatus.allCases) { status in
                            Text(status.displayName).tag(Optional(status))
                        }
                    }
                    .labelsHidden()
                    .frame(width: 115)
                }
                .padding(12)

                Divider()

                if store.isLoadingRegisteredUsers && store.registeredUsers.isEmpty {
                    ProgressView("Loading registered users…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if store.registeredUsers.isEmpty {
                    ContentUnavailableView(
                        "No Registered Users",
                        systemImage: "person.2.slash",
                        description: Text("No registered users matched the current filter.")
                    )
                } else {
                    List {
                        ForEach(store.registeredUsers) { user in
                            RegisteredUserRowView(
                                user: user,
                                canManage: store.canManageRegisteredUsers,
                                onEdit: { editingUser = user },
                                onDelete: { userPendingDelete = user }
                            )
                        }
                    }
                    .mumboScrollEdgeEffect(edges: [.top, .bottom], style: .soft, hasContent: !store.registeredUsers.isEmpty)
                }
            }
            #if os(macOS)
            .frame(minWidth: 640, minHeight: 480)
            #endif
            .navigationTitle("Registered Users (\(store.registeredUsersTotal))")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
                ToolbarItemGroup(placement: .automatic) {
                    Button {
                        Task { await reload() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .help("Refresh registered users")

                    if store.canManageRegisteredUsers {
                        Button {
                            showingCreateUser = true
                        } label: {
                            Label("Add User", systemImage: "person.badge.plus")
                        }
                    }
                }
            }
            .task {
                async let rolesTask: Void = store.refreshRoles()
                async let usersTask: Void = reload()
                _ = await (rolesTask, usersTask)
            }
            .onChange(of: statusFilter) { _, _ in
                Task { await reload() }
            }
            .sheet(isPresented: $showingCreateUser) {
                RegisteredUserEditorSheet(
                    existingUser: nil,
                    availableRoles: store.rbacRoles,
                    onCreate: { identity, displayName, roles in
                        await store.createRegisteredUser(
                            identity: identity,
                            displayName: displayName,
                            roles: roles
                        )
                    },
                    onUpdate: nil
                )
            }
            .sheet(item: $editingUser) { user in
                RegisteredUserEditorSheet(
                    existingUser: user,
                    availableRoles: store.rbacRoles,
                    onCreate: nil,
                    onUpdate: { displayName, roles, status in
                        let result = await store.updateRegisteredUser(
                            userID: user.id,
                            displayName: displayName,
                            roles: roles,
                            status: status,
                            expectedVersion: user.version
                        )
                        if case let .failure(err) = result, err.isVersionConflict {
                            conflictMessage = err.localizedDescription
                        }
                        return result.map(\.asRegisteredUser)
                    }
                )
            }
            .alert(
                "Delete Registered User?",
                isPresented: Binding(
                    get: { userPendingDelete != nil },
                    set: { if !$0 { userPendingDelete = nil } }
                ),
                presenting: userPendingDelete
            ) { user in
                Button("Delete Permanently", role: .destructive) {
                    let target = user
                    userPendingDelete = nil
                    Task {
                        let result = await store.deleteRegisteredUser(
                            userID: target.id,
                            expectedVersion: target.version
                        )
                        if case let .failure(err) = result {
                            if err.isVersionConflict {
                                conflictMessage = err.localizedDescription
                            } else {
                                actionError = err.localizedDescription
                            }
                        }
                    }
                }
                Button("Cancel", role: .cancel) {
                    userPendingDelete = nil
                }
            } message: { user in
                Text("Delete \"\(user.displayName)\" (\(user.identity))? The server will revoke all active sessions and disconnect live rooms. The list updates only after server confirmation.")
            }
        }
    }

    private func reload() async {
        await store.refreshRegisteredUsers(
            query: searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : searchText,
            role: roleFilter.isEmpty ? nil : roleFilter,
            status: statusFilter
        )
    }
}

private struct RegisteredUserRowView: View {
    let user: RegisteredUser
    let canManage: Bool
    let onEdit: () -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(user.displayName)
                        .font(.subheadline.weight(.semibold))
                    Text(user.identity)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                    if user.status == .deactivated {
                        Text("Deactivated")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Color.red.opacity(0.14), in: Capsule())
                            .foregroundStyle(.red)
                    }
                }

                HStack(spacing: 4) {
                    ForEach(user.roles, id: \.self) { roleID in
                        Text(roleID)
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.14), in: Capsule())
                            .foregroundStyle(Color.accentColor)
                    }
                    Text("v\(user.version)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }

            Spacer()

            if canManage {
                HStack(spacing: 6) {
                    Button("Edit", action: onEdit)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    Button(role: .destructive, action: onDelete) {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityLabel("Delete \(user.displayName)")
                }
            }
        }
        .padding(.vertical, 4)
    }
}

public struct RegisteredUserEditorSheet: View {
    let existingUser: RegisteredUser?
    let availableRoles: [RBACRole]
    let onCreate: ((_ identity: String, _ displayName: String?, _ roles: [String]) async -> Result<RegisteredUser, MumboModerationActionError>)?
    let onUpdate: ((_ displayName: String?, _ roles: [String]?, _ status: RegisteredUserStatus?) async -> Result<RegisteredUser, MumboModerationActionError>)?

    @Environment(\.dismiss) private var dismiss

    @State private var identity: String
    @State private var displayName: String
    @State private var selectedRoles: Set<String>
    @State private var status: RegisteredUserStatus
    @State private var submissionError: String?
    @State private var isSubmitting: Bool = false

    public init(
        existingUser: RegisteredUser?,
        availableRoles: [RBACRole],
        onCreate: ((_ identity: String, _ displayName: String?, _ roles: [String]) async -> Result<RegisteredUser, MumboModerationActionError>)?,
        onUpdate: ((_ displayName: String?, _ roles: [String]?, _ status: RegisteredUserStatus?) async -> Result<RegisteredUser, MumboModerationActionError>)?
    ) {
        self.existingUser = existingUser
        self.availableRoles = availableRoles
        self.onCreate = onCreate
        self.onUpdate = onUpdate
        _identity = State(initialValue: existingUser?.identity ?? "")
        _displayName = State(initialValue: existingUser?.displayName ?? "")
        _selectedRoles = State(initialValue: Set(existingUser?.roles ?? ["member"]))
        _status = State(initialValue: existingUser?.status ?? .active)
    }

    private var roleChoices: [String] {
        let fromServer = availableRoles.map(\.id)
        if !fromServer.isEmpty { return fromServer }
        return ["owner", "admin", "moderator", "member", "guest"]
    }

    public var body: some View {
        NavigationStack {
            Form {
                if let submissionError {
                    Section {
                        Label(submissionError, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }

                Section("Account") {
                    if let existingUser {
                        LabeledContent("User ID") {
                            Text(existingUser.id)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        LabeledContent("Identity") {
                            Text(existingUser.identity)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        TextField("Identity (required)", text: $identity)
                            .accessibilityLabel("User Identity")
                    }

                    TextField("Display Name", text: $displayName)
                        .accessibilityLabel("Display Name")

                    if existingUser != nil {
                        Picker("Status", selection: $status) {
                            ForEach(RegisteredUserStatus.allCases) { item in
                                Text(item.displayName).tag(item)
                            }
                        }
                    }
                }

                Section("Assigned RBAC Roles") {
                    ForEach(roleChoices, id: \.self) { roleID in
                        Toggle(
                            isOn: Binding(
                                get: { selectedRoles.contains(roleID) },
                                set: { enabled in
                                    if enabled {
                                        selectedRoles.insert(roleID)
                                    } else {
                                        selectedRoles.remove(roleID)
                                    }
                                }
                            )
                        ) {
                            let roleMeta = availableRoles.first(where: { $0.id == roleID })
                            HStack {
                                Text(roleMeta?.name ?? roleID.capitalized)
                                if let rank = roleMeta?.rank {
                                    Text("rank \(rank)")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
            #if os(macOS)
            .formStyle(.grouped)
            .frame(minWidth: 440, minHeight: 380)
            #endif
            .navigationTitle(existingUser == nil ? "Add Registered User" : "Edit Registered User")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        InteractionFeedback.cancel()
                        dismiss()
                    }
                    .disabled(isSubmitting)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(existingUser == nil ? "Create" : "Save") {
                        submit()
                    }
                    .disabled(isSubmitting || (existingUser == nil && identity.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                }
            }
        }
    }

    private func submit() {
        submissionError = nil
        isSubmitting = true
        let orderedRoles = roleChoices.filter { selectedRoles.contains($0) }
        Task {
            let result: Result<RegisteredUser, MumboModerationActionError>
            if let onCreate, existingUser == nil {
                result = await onCreate(
                    identity.trimmingCharacters(in: .whitespacesAndNewlines),
                    displayName.trimmingCharacters(in: .whitespacesAndNewlines),
                    orderedRoles
                )
            } else if let onUpdate {
                result = await onUpdate(
                    displayName.trimmingCharacters(in: .whitespacesAndNewlines),
                    orderedRoles,
                    status
                )
            } else {
                isSubmitting = false
                return
            }

            isSubmitting = false
            switch result {
            case .success:
                InteractionFeedback.action()
                dismiss()
            case let .failure(err):
                submissionError = err.localizedDescription
            }
        }
    }
}

// MARK: - Shared Conflict Banner

public struct VersionConflictBannerView: View {
    let message: String
    let onReload: () -> Void

    public init(message: String, onReload: @escaping () -> Void) {
        self.message = message
        self.onReload = onReload
    }

    public var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.arrow.triangle.2.circlepath")
                .foregroundStyle(.orange)
            Text(message)
                .font(.caption)
                .foregroundStyle(.primary)
            Spacer()
            Button("Reload Latest", action: onReload)
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
        }
        .padding(10)
        .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.32), lineWidth: 1)
        )
    }
}
