import MumboCore
import SwiftUI

/// Modal sheet for creating a sub-channel or editing/reparenting an existing channel
/// via diff-only `PATCH /api/v1/channels/{id}`.
public struct ChannelEditSheet: View {
    public enum Mode {
        case create(parent: MumboChannel)
        case edit(channel: MumboChannel)
    }

    public enum PasswordMode: String, CaseIterable, Identifiable {
        case keep
        case set
        case clear

        public var id: String { rawValue }
    }

    public enum EditorTab: String, CaseIterable, Identifiable {
        case general = "General"
        case roleACL = "Roles & ACL"

        public var id: String { rawValue }
    }

    private let mode: Mode
    private let allChannels: [MumboChannel]
    private let rootChannelID: String
    private let onCreateWithOptions: (
        _ parentID: String,
        _ name: String,
        _ description: String,
        _ position: Int,
        _ maxUsers: Int,
        _ temporary: Bool,
        _ password: String?
    ) async -> Bool
    private let onUpdate: ((_ id: String, _ request: UpdateChannelRequest) async -> Bool)?
    private let availableRoles: [RBACRole]
    private let canEditRoleACL: Bool
    private let availableMediaNodes: [AdminMediaNode]
    private let canEditMediaNodes: Bool
    private let onLoadRoleOverrides: ((_ channelID: String) async -> Result<ChannelRoleOverridesResponse, MumboModerationActionError>)?
    private let onSaveRoleOverrides: ((_ channelID: String, _ draft: ChannelRoleOverrideDraft) async -> Result<PutChannelRoleOverridesResponse, MumboModerationActionError>)?

    @Environment(\.dismiss) private var dismiss

    @State private var selectedTab: EditorTab = .general
    @State private var name: String
    @State private var description: String
    @State private var position: Int
    @State private var maxUsers: Int
    @State private var selectedParentID: String
    @State private var temporary: Bool
    @State private var passwordMode: PasswordMode
    @State private var passwordInput: String = ""
    @State private var selectedVoiceNodeID: String
    @State private var selectedStreamNodeID: String
    @State private var validationError: String?
    @State private var isSubmitting: Bool = false

    // Isolated Role/ACL draft state (never persisted until Save).
    @State private var aclDraft: ChannelRoleOverrideDraft?
    @State private var isLoadingACL: Bool = false
    @State private var aclError: String?
    @State private var aclConflictMessage: String?
    @State private var isSavingACL: Bool = false

    /// Backward-compatible initializer for creating a sub-channel without extra options.
    public init(
        parentChannel: MumboChannel,
        onCreate: @escaping (_ parentID: String, _ name: String, _ description: String, _ position: Int, _ maxUsers: Int) async -> Bool
    ) {
        self.mode = .create(parent: parentChannel)
        self.allChannels = [parentChannel]
        self.rootChannelID = "root"
        self.onCreateWithOptions = { parentID, name, description, position, maxUsers, _, _ in
            await onCreate(parentID, name, description, position, maxUsers)
        }
        self.onUpdate = nil
        self.availableRoles = []
        self.canEditRoleACL = false
        self.availableMediaNodes = []
        self.canEditMediaNodes = false
        self.onLoadRoleOverrides = nil
        self.onSaveRoleOverrides = nil
        _name = State(initialValue: "")
        _description = State(initialValue: "")
        _position = State(initialValue: 0)
        _maxUsers = State(initialValue: 0)
        _selectedParentID = State(initialValue: parentChannel.id)
        _temporary = State(initialValue: false)
        _passwordMode = State(initialValue: .keep)
        _selectedVoiceNodeID = State(initialValue: "")
        _selectedStreamNodeID = State(initialValue: "")
    }

    /// Creates a sub-channel with optional `temporary` flag and initial password.
    public init(
        parentChannel: MumboChannel,
        onCreate: @escaping (
            _ parentID: String,
            _ name: String,
            _ description: String,
            _ position: Int,
            _ maxUsers: Int,
            _ temporary: Bool,
            _ password: String?
        ) async -> Bool
    ) {
        self.mode = .create(parent: parentChannel)
        self.allChannels = [parentChannel]
        self.rootChannelID = "root"
        self.onCreateWithOptions = onCreate
        self.onUpdate = nil
        self.availableRoles = []
        self.canEditRoleACL = false
        self.availableMediaNodes = []
        self.canEditMediaNodes = false
        self.onLoadRoleOverrides = nil
        self.onSaveRoleOverrides = nil
        _name = State(initialValue: "")
        _description = State(initialValue: "")
        _position = State(initialValue: 0)
        _maxUsers = State(initialValue: 0)
        _selectedParentID = State(initialValue: parentChannel.id)
        _temporary = State(initialValue: false)
        _passwordMode = State(initialValue: .keep)
        _selectedVoiceNodeID = State(initialValue: "")
        _selectedStreamNodeID = State(initialValue: "")
    }

    /// Edits or reparents an existing channel using a diff-only `PATCH` payload,
    /// with an optional Roles & ACL tab backed by draft-isolated RBAC role overrides
    /// and optional admin-only Voice / Live-Stream media node pickers.
    public init(
        channel: MumboChannel,
        allChannels: [MumboChannel],
        rootChannelID: String = "root",
        initialTab: EditorTab = .general,
        availableRoles: [RBACRole] = [],
        canEditRoleACL: Bool = false,
        availableMediaNodes: [AdminMediaNode] = [],
        canEditMediaNodes: Bool = false,
        onLoadRoleOverrides: ((_ channelID: String) async -> Result<ChannelRoleOverridesResponse, MumboModerationActionError>)? = nil,
        onSaveRoleOverrides: ((_ channelID: String, _ draft: ChannelRoleOverrideDraft) async -> Result<PutChannelRoleOverridesResponse, MumboModerationActionError>)? = nil,
        onUpdate: @escaping (_ id: String, _ request: UpdateChannelRequest) async -> Bool
    ) {
        self.mode = .edit(channel: channel)
        self.allChannels = allChannels
        self.rootChannelID = rootChannelID
        self.onCreateWithOptions = { _, _, _, _, _, _, _ in false }
        self.onUpdate = onUpdate
        self.availableRoles = availableRoles
        self.canEditRoleACL = canEditRoleACL
        self.availableMediaNodes = availableMediaNodes
        self.canEditMediaNodes = canEditMediaNodes
        self.onLoadRoleOverrides = onLoadRoleOverrides
        self.onSaveRoleOverrides = onSaveRoleOverrides
        _selectedTab = State(initialValue: (initialTab == .roleACL && canEditRoleACL) ? .roleACL : .general)
        _name = State(initialValue: channel.name)
        _description = State(initialValue: channel.description)
        _position = State(initialValue: channel.position)
        _maxUsers = State(initialValue: channel.maxUsers)
        _selectedParentID = State(initialValue: channel.parentID ?? rootChannelID)
        _temporary = State(initialValue: channel.isTemporary)
        _passwordMode = State(initialValue: .keep)
        _selectedVoiceNodeID = State(initialValue: channel.normalizedVoiceNodeID ?? "")
        _selectedStreamNodeID = State(initialValue: channel.normalizedStreamNodeID ?? "")
    }

    private var editingChannel: MumboChannel? {
        if case let .edit(channel) = mode { return channel }
        return nil
    }

    private var isEditing: Bool {
        editingChannel != nil
    }

    private var isRootChannel: Bool {
        editingChannel?.id == rootChannelID
    }

    private var eligibleParents: [MumboChannel] {
        guard let editingChannel else { return [] }
        return MumboChannelNode.eligibleParents(for: editingChannel.id, in: allChannels)
    }

    private var passwordAction: MumboChannelPasswordAction {
        switch passwordMode {
        case .keep:
            return .keep
        case .set:
            return .set(passwordInput)
        case .clear:
            return .clear
        }
    }

    private var pendingDiff: Result<UpdateChannelRequest, MumboChannelEditValidationError>? {
        guard let original = editingChannel else { return nil }
        do {
            let parentArg: String? = isRootChannel ? original.parentID : selectedParentID
            let req = try UpdateChannelRequest.diff(
                original: original,
                allChannels: allChannels,
                rootChannelID: rootChannelID,
                name: name,
                description: description,
                position: position,
                maxUsers: maxUsers,
                parentID: parentArg,
                temporary: temporary,
                passwordAction: passwordAction,
                voiceNodeID: canEditMediaNodes ? .some(selectedVoiceNodeID) : nil,
                streamNodeID: canEditMediaNodes ? .some(selectedStreamNodeID) : nil
            )
            return .success(req)
        } catch let err as MumboChannelEditValidationError {
            return .failure(err)
        } catch {
            return .failure(.emptyName)
        }
    }

    private var hasRoleACLTab: Bool {
        isEditing && onLoadRoleOverrides != nil
    }

    private var canSubmit: Bool {
        if selectedTab == .roleACL {
            guard !isSavingACL, canEditRoleACL, let aclDraft else { return false }
            return aclDraft.isDirty
        }
        guard !isSubmitting else { return false }
        if isEditing {
            if passwordMode == .set && passwordInput.isEmpty {
                return false
            }
            guard case let .success(diff) = pendingDiff else { return false }
            return !diff.isEmpty
        } else {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if passwordMode == .set && passwordInput.isEmpty {
                return false
            }
            return !trimmed.isEmpty
        }
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if hasRoleACLTab {
                    Picker("Section", selection: $selectedTab) {
                        ForEach(EditorTab.allCases) { tab in
                            Text(tab.rawValue).tag(tab)
                        }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
                    .padding(.bottom, 6)
                }

                if selectedTab == .roleACL, let channel = editingChannel {
                    roleACLEditorBody(for: channel)
                } else {
                    generalFormBody
                }
            }
            #if os(macOS)
            .frame(minWidth: hasRoleACLTab ? 540 : 440, minHeight: hasRoleACLTab ? 480 : 380)
            #endif
            .navigationTitle(isEditing ? "Edit Channel" : "Create Sub-channel")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        clearSecretInput()
                        aclDraft?.discardChanges()
                        InteractionFeedback.cancel()
                        dismiss()
                    }
                    .disabled(isSubmitting || isSavingACL)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(selectedTab == .roleACL ? "Save ACL" : (isEditing ? "Save" : "Create")) {
                        if selectedTab == .roleACL {
                            submitRoleACL()
                        } else {
                            submit()
                        }
                    }
                    .disabled(!canSubmit)
                }
            }
            .onChange(of: selectedTab) { _, next in
                if next == .roleACL, aclDraft == nil, !isLoadingACL, let channel = editingChannel {
                    Task { await loadRoleOverrides(channelID: channel.id) }
                }
            }
            .onDisappear {
                clearSecretInput()
            }
        }
    }

    private var generalFormBody: some View {
        Form {
                if let validationError {
                    Section {
                        Label(validationError, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }

                Section("Channel") {
                    switch mode {
                    case let .create(parent):
                        LabeledContent("Parent") {
                            Text(parent.name)
                                .foregroundStyle(.secondary)
                        }
                    case let .edit(channel):
                        if isRootChannel {
                            LabeledContent("Parent") {
                                Text("Top-level root")
                                    .foregroundStyle(.secondary)
                            }
                            Text("The root channel cannot be renamed or moved.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        } else {
                            Picker("Parent", selection: $selectedParentID) {
                                ForEach(eligibleParents) { candidate in
                                    Text(MumboChannelNode.channelPath(for: candidate.id, in: allChannels))
                                        .tag(candidate.id)
                                }
                            }
                            .accessibilityLabel("Parent channel")
                        }
                        LabeledContent("Channel ID") {
                            Text(channel.id)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }

                    TextField("Channel Name", text: $name)
                        .disabled(isRootChannel)
                        .accessibilityLabel("Channel Name")

                    TextField("Description (supports basic Markdown)", text: $description, axis: .vertical)
                        .lineLimit(2...5)
                        .accessibilityLabel("Channel Description")
                }

                Section("Limits & Ordering") {
                    LabeledContent {
                        TextField(value: $position, format: .number) {
                            EmptyView()
                        }
                        .labelsHidden()
                        .frame(width: 90)
                        .multilineTextAlignment(.trailing)
                    } label: {
                        Label("Position", systemImage: "number")
                    }
                    LabeledContent {
                        TextField(value: $maxUsers, format: .number) {
                            EmptyView()
                        }
                        .labelsHidden()
                        .frame(width: 90)
                        .multilineTextAlignment(.trailing)
                    } label: {
                        Label("Max Users (0 = unlimited)", systemImage: "person.2")
                    }
                    Toggle(isOn: $temporary) {
                        Label("Temporary channel", systemImage: "clock")
                    }
                    .accessibilityLabel("Temporary channel")
                }

                Section {
                    if let editingChannel {
                        Picker("Password", selection: $passwordMode) {
                            Text(editingChannel.isPasswordProtected ? "Keep Existing" : "None")
                                .tag(PasswordMode.keep)
                            Text(editingChannel.isPasswordProtected ? "Replace Password" : "Set Password")
                                .tag(PasswordMode.set)
                            if editingChannel.isPasswordProtected {
                                Text("Clear Password")
                                    .tag(PasswordMode.clear)
                            }
                        }
                        .onChange(of: passwordMode) { _, next in
                            if next != .set {
                                passwordInput = ""
                            }
                        }
                    } else {
                        Toggle(
                            "Require password",
                            isOn: Binding(
                                get: { passwordMode == .set },
                                set: { enabled in
                                    passwordMode = enabled ? .set : .keep
                                    if !enabled {
                                        passwordInput = ""
                                    }
                                }
                            )
                        )
                    }

                    if passwordMode == .set {
                        SecureField("Enter new password", text: $passwordInput)
                            .accessibilityLabel("Channel Password")
                    }
                } header: {
                    Text("Access Control")
                } footer: {
                    Text("Passwords are never displayed, stored locally, or written to logs.")
                        .font(.caption2)
                }

                if shouldShowMediaNodeSection {
                    mediaNodesSection
                }
            }
            #if os(macOS)
            .formStyle(.grouped)
            #endif
    }

    private var shouldShowMediaNodeSection: Bool {
        guard canEditMediaNodes else { return false }
        if !availableMediaNodes.isEmpty { return true }
        return !selectedVoiceNodeID.isEmpty || !selectedStreamNodeID.isEmpty
    }

    private var eligibleVoiceNodes: [AdminMediaNode] {
        availableMediaNodes.filter {
            ($0.enabled && $0.supports(.voice)) || $0.id == selectedVoiceNodeID
        }
    }

    private var eligibleStreamNodes: [AdminMediaNode] {
        availableMediaNodes.filter {
            ($0.enabled && $0.supports(.stream)) || $0.id == selectedStreamNodeID
        }
    }

    private func nodeHealthColor(_ status: MediaNodeHealthStatus) -> Color {
        switch status {
        case .healthy: return .green
        case .degraded: return .orange
        case .unhealthy: return .red
        case .unknown: return .secondary
        }
    }

    private func nodeHealthSymbol(_ status: MediaNodeHealthStatus) -> String {
        switch status {
        case .healthy: return "checkmark.circle.fill"
        case .degraded: return "exclamationmark.triangle.fill"
        case .unhealthy: return "xmark.octagon.fill"
        case .unknown: return "questionmark.circle"
        }
    }

    private func nodePickerLabel(for node: AdminMediaNode) -> some View {
        let regionText = node.region?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let suffix = regionText.isEmpty ? "" : " · \(regionText)"
        let disabledTag = node.enabled ? "" : " (disabled)"
        return Label {
            Text("\(node.name)\(suffix)\(disabledTag)")
        } icon: {
            Image(systemName: nodeHealthSymbol(node.healthStatus))
                .foregroundStyle(nodeHealthColor(node.healthStatus))
        }
    }

    private var mediaNodesSection: some View {
        Section {
            Picker("Voice Node", selection: $selectedVoiceNodeID) {
                Text("Default Node").tag("")
                ForEach(eligibleVoiceNodes) { node in
                    nodePickerLabel(for: node).tag(node.id)
                }
            }
            .accessibilityLabel("Voice Node")

            Picker("Live-Stream Node", selection: $selectedStreamNodeID) {
                Text("Default Node").tag("")
                ForEach(eligibleStreamNodes) { node in
                    nodePickerLabel(for: node).tag(node.id)
                }
            }
            .accessibilityLabel("Live-Stream Node")

            if !selectedStreamNodeID.isEmpty && selectedStreamNodeID != selectedVoiceNodeID {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.blue)
                    Text("Split routing active: screen share and WHIP run in an isolated Live-Stream room.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("Media Nodes")
        } footer: {
            Text("Leave set to Default Node for standard single-node routing. Assign a separate Live-Stream node to offload video and WHIP traffic.")
                .font(.caption2)
        }
    }

    @ViewBuilder
    private func roleACLEditorBody(for channel: MumboChannel) -> some View {
        Form {
            if let aclConflictMessage {
                Section {
                    VersionConflictBannerView(message: aclConflictMessage) {
                        self.aclConflictMessage = nil
                        Task { await loadRoleOverrides(channelID: channel.id) }
                    }
                }
            }

            if let aclError {
                Section {
                    Label(aclError, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }

            if isLoadingACL && aclDraft == nil {
                Section {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Loading channel role overrides…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            } else if let draft = aclDraft {
                Section {
                    Toggle(
                        "Inherit overrides from parent channel",
                        isOn: Binding(
                            get: { aclDraft?.inheritParent ?? draft.inheritParent },
                            set: { next in
                                aclDraft?.inheritParent = next
                            }
                        )
                    )
                    .disabled(!canEditRoleACL)

                    HStack {
                        Text(draft.isDirty ? "Unsaved draft changes (isolated until Save ACL)" : "No unsaved changes")
                            .font(.caption2)
                            .foregroundStyle(draft.isDirty ? .orange : .secondary)
                        Spacer()
                        if draft.isDirty {
                            Button("Discard Draft") {
                                aclDraft?.discardChanges()
                                InteractionFeedback.cancel()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                    }
                } header: {
                    Text("Inheritance & Draft Status")
                }

                Section {
                    if !draft.inheritParent {
                        Text("Parent inheritance is disabled for this channel.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if draft.inheritedOverrides.isEmpty {
                        Text("No inherited role overrides from ancestor channels.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(draft.inheritedOverrides) { inherited in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 6) {
                                    Image(systemName: "arrow.down.right.circle")
                                        .foregroundStyle(.secondary)
                                    Text(roleDisplayName(for: inherited.override.roleID))
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Text("Inherited from #\(channelName(for: inherited.sourceChannelID))")
                                        .font(.caption2)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.secondary.opacity(0.14), in: Capsule())
                                        .foregroundStyle(.secondary)
                                }
                                HStack(spacing: 6) {
                                    ForEach(inherited.override.allow ?? [], id: \.self) { perm in
                                        Text("+ \(perm.displayName)")
                                            .font(.caption2)
                                            .foregroundStyle(.green)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(Color.green.opacity(0.10), in: Capsule())
                                    }
                                    ForEach(inherited.override.deny ?? [], id: \.self) { perm in
                                        Text("- \(perm.displayName)")
                                            .font(.caption2)
                                            .foregroundStyle(.red)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(Color.red.opacity(0.10), in: Capsule())
                                    }
                                }
                            }
                            .padding(.vertical, 2)
                            .accessibilityElement(children: .combine)
                            .accessibilityLabel("Read-only inherited override for \(roleDisplayName(for: inherited.override.roleID)) from \(channelName(for: inherited.sourceChannelID))")
                        }
                    }
                } header: {
                    Label("Inherited Overrides (Read-Only)", systemImage: "lock.fill")
                }

                Section {
                    if draft.entries.isEmpty {
                        Text("No explicit role overrides on this channel.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(draft.entries) { entry in
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Text(roleDisplayName(for: entry.roleID))
                                        .font(.subheadline.weight(.semibold))
                                    Spacer()
                                    Toggle(
                                        "Pass to sub-channels",
                                        isOn: Binding(
                                            get: { entry.inheritToChildren },
                                            set: { next in
                                                if let idx = aclDraft?.entries.firstIndex(where: { $0.roleID == entry.roleID }) {
                                                    aclDraft?.entries[idx].inheritToChildren = next
                                                }
                                            }
                                        )
                                    )
                                    .controlSize(.mini)
                                    .disabled(!canEditRoleACL)

                                    if canEditRoleACL {
                                        Button(role: .destructive) {
                                            aclDraft?.removeRoleOverride(roleID: entry.roleID)
                                        } label: {
                                            Image(systemName: "trash")
                                        }
                                        .buttonStyle(.borderless)
                                        .accessibilityLabel("Remove \(roleDisplayName(for: entry.roleID)) override")
                                    }
                                }

                                ForEach(ACLPermission.allCases) { permission in
                                    HStack(spacing: 8) {
                                        Label(permission.displayName, systemImage: permission.sfSymbol)
                                            .font(.caption)
                                        Spacer()
                                        Picker(
                                            permission.displayName,
                                            selection: Binding(
                                                get: { entry.state(for: permission) },
                                                set: { next in
                                                    if let idx = aclDraft?.entries.firstIndex(where: { $0.roleID == entry.roleID }) {
                                                        aclDraft?.entries[idx].setState(next, for: permission)
                                                    }
                                                }
                                            )
                                        ) {
                                            Text("Inherit").tag(ACLPermissionTriState.inherit)
                                            Text("Allow").tag(ACLPermissionTriState.allow)
                                            Text("Deny").tag(ACLPermissionTriState.deny)
                                        }
                                        .pickerStyle(.segmented)
                                        .labelsHidden()
                                        .frame(width: 195)
                                        .disabled(!canEditRoleACL)
                                    }
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    }

                    if canEditRoleACL {
                        let remainingRoles = availableRoleIDs.filter { roleID in
                            !draft.entries.contains(where: { $0.roleID == roleID })
                        }
                        if !remainingRoles.isEmpty {
                            Menu {
                                ForEach(remainingRoles, id: \.self) { roleID in
                                    Button(roleDisplayName(for: roleID)) {
                                        aclDraft?.addRoleOverride(roleID: roleID)
                                    }
                                }
                            } label: {
                                Label("Add Role Override", systemImage: "plus.circle")
                            }
                        }
                    }
                } header: {
                    Text("Explicit Channel Role Overrides")
                } footer: {
                    if !canEditRoleACL {
                        Text("Admin operator role is required to modify channel role overrides.")
                            .font(.caption2)
                    }
                }
            }
        }
        #if os(macOS)
        .formStyle(.grouped)
        #endif
    }

    private var availableRoleIDs: [String] {
        let serverIDs = availableRoles.map(\.id)
        if !serverIDs.isEmpty { return serverIDs }
        return ["owner", "admin", "moderator", "member", "guest"]
    }

    private func roleDisplayName(for roleID: String) -> String {
        availableRoles.first(where: { $0.id == roleID })?.name ?? roleID.capitalized
    }

    private func channelName(for channelID: String) -> String {
        allChannels.first(where: { $0.id == channelID })?.name ?? channelID
    }

    private func loadRoleOverrides(channelID: String) async {
        guard let onLoadRoleOverrides else { return }
        isLoadingACL = true
        aclError = nil
        let result = await onLoadRoleOverrides(channelID)
        isLoadingACL = false
        switch result {
        case let .success(response):
            aclDraft = ChannelRoleOverrideDraft(from: response)
        case let .failure(err):
            aclError = err.localizedDescription
        }
    }

    private func submitRoleACL() {
        guard let channel = editingChannel,
              let draft = aclDraft,
              let onSaveRoleOverrides else { return }
        aclError = nil
        aclConflictMessage = nil
        isSavingACL = true
        Task {
            let result = await onSaveRoleOverrides(channel.id, draft)
            isSavingACL = false
            switch result {
            case let .success(updated):
                aclDraft = ChannelRoleOverrideDraft(from: updated.asOverridesResponse)
                InteractionFeedback.action()
                dismiss()
            case let .failure(err):
                if err.isVersionConflict {
                    aclConflictMessage = err.localizedDescription
                } else {
                    aclError = err.localizedDescription
                }
            }
        }
    }

    private func clearSecretInput() {
        passwordInput = ""
    }

    private func submit() {
        validationError = nil
        switch mode {
        case let .create(parent):
            let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedName.isEmpty else {
                validationError = MumboChannelEditValidationError.emptyName.localizedDescription
                return
            }
            let secret: String? = (passwordMode == .set && !passwordInput.isEmpty) ? passwordInput : nil
            clearSecretInput()
            passwordMode = .keep
            isSubmitting = true
            Task {
                let success = await onCreateWithOptions(
                    parent.id,
                    trimmedName,
                    description.trimmingCharacters(in: .whitespacesAndNewlines),
                    max(0, position),
                    max(0, maxUsers),
                    temporary,
                    secret
                )
                isSubmitting = false
                if success {
                    InteractionFeedback.action()
                    dismiss()
                }
            }

        case let .edit(channel):
            guard let onUpdate else { return }
            let diffResult: UpdateChannelRequest
            do {
                let parentArg: String? = isRootChannel ? channel.parentID : selectedParentID
                diffResult = try UpdateChannelRequest.diff(
                    original: channel,
                    allChannels: allChannels,
                    rootChannelID: rootChannelID,
                    name: name,
                    description: description,
                    position: position,
                    maxUsers: maxUsers,
                    parentID: parentArg,
                    temporary: temporary,
                    passwordAction: passwordAction
                )
            } catch {
                validationError = error.localizedDescription
                return
            }
            guard !diffResult.isEmpty else {
                dismiss()
                return
            }
            clearSecretInput()
            passwordMode = .keep
            isSubmitting = true
            Task {
                let success = await onUpdate(channel.id, diffResult)
                isSubmitting = false
                if success {
                    InteractionFeedback.action()
                    dismiss()
                }
            }
        }
    }
}
