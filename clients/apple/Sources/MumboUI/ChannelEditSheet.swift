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

    @Environment(\.dismiss) private var dismiss

    @State private var name: String
    @State private var description: String
    @State private var position: Int
    @State private var maxUsers: Int
    @State private var selectedParentID: String
    @State private var temporary: Bool
    @State private var passwordMode: PasswordMode
    @State private var passwordInput: String = ""
    @State private var validationError: String?
    @State private var isSubmitting: Bool = false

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
        _name = State(initialValue: "")
        _description = State(initialValue: "")
        _position = State(initialValue: 0)
        _maxUsers = State(initialValue: 0)
        _selectedParentID = State(initialValue: parentChannel.id)
        _temporary = State(initialValue: false)
        _passwordMode = State(initialValue: .keep)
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
        _name = State(initialValue: "")
        _description = State(initialValue: "")
        _position = State(initialValue: 0)
        _maxUsers = State(initialValue: 0)
        _selectedParentID = State(initialValue: parentChannel.id)
        _temporary = State(initialValue: false)
        _passwordMode = State(initialValue: .keep)
    }

    /// Edits or reparents an existing channel using a diff-only `PATCH` payload.
    public init(
        channel: MumboChannel,
        allChannels: [MumboChannel],
        rootChannelID: String = "root",
        onUpdate: @escaping (_ id: String, _ request: UpdateChannelRequest) async -> Bool
    ) {
        self.mode = .edit(channel: channel)
        self.allChannels = allChannels
        self.rootChannelID = rootChannelID
        self.onCreateWithOptions = { _, _, _, _, _, _, _ in false }
        self.onUpdate = onUpdate
        _name = State(initialValue: channel.name)
        _description = State(initialValue: channel.description)
        _position = State(initialValue: channel.position)
        _maxUsers = State(initialValue: channel.maxUsers)
        _selectedParentID = State(initialValue: channel.parentID ?? rootChannelID)
        _temporary = State(initialValue: channel.isTemporary)
        _passwordMode = State(initialValue: .keep)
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
                passwordAction: passwordAction
            )
            return .success(req)
        } catch let err as MumboChannelEditValidationError {
            return .failure(err)
        } catch {
            return .failure(.emptyName)
        }
    }

    private var canSubmit: Bool {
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
            }
            #if os(macOS)
            .formStyle(.grouped)
            .frame(minWidth: 440, minHeight: 380)
            #endif
            .navigationTitle(isEditing ? "Edit Channel" : "Create Sub-channel")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        clearSecretInput()
                        InteractionFeedback.cancel()
                        dismiss()
                    }
                    .disabled(isSubmitting)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isEditing ? "Save" : "Create") {
                        submit()
                    }
                    .disabled(!canSubmit)
                }
            }
            .onDisappear {
                clearSecretInput()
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
