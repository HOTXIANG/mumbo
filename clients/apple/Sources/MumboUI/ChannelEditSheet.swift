import MumboCore
import SwiftUI

/// Modal sheet for creating a sub-channel under a parent channel.
public struct ChannelEditSheet: View {
    public let parentChannel: MumboChannel
    public let onCreate: (_ parentID: String, _ name: String, _ description: String, _ position: Int, _ maxUsers: Int) async -> Bool

    @Environment(\.dismiss) private var dismiss

    @State private var name: String = ""
    @State private var description: String = ""
    @State private var position: Int = 0
    @State private var maxUsers: Int = 0
    @State private var isSubmitting: Bool = false

    public init(
        parentChannel: MumboChannel,
        onCreate: @escaping (_ parentID: String, _ name: String, _ description: String, _ position: Int, _ maxUsers: Int) async -> Bool
    ) {
        self.parentChannel = parentChannel
        self.onCreate = onCreate
    }

    private var canCreate: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isSubmitting
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section("Channel") {
                    LabeledContent("Parent") {
                        Text(parentChannel.name)
                            .foregroundStyle(.secondary)
                    }
                    TextField("Channel Name", text: $name)
                    TextField("Description (optional)", text: $description)
                }

                Section("Limits & Ordering") {
                    HStack {
                        Label("Position", systemImage: "number")
                        Spacer()
                        TextField("0", value: $position, format: .number)
                            .frame(width: 90)
                            .multilineTextAlignment(.trailing)
                    }
                    HStack {
                        Label("Max Users (0 = unlimited)", systemImage: "person.2")
                        Spacer()
                        TextField("0", value: $maxUsers, format: .number)
                            .frame(width: 90)
                            .multilineTextAlignment(.trailing)
                    }
                }
            }
            #if os(macOS)
            .formStyle(.grouped)
            .frame(minWidth: 420, minHeight: 300)
            #endif
            .navigationTitle("Create Sub-channel")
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
                    Button("Create") {
                        submit()
                    }
                    .disabled(!canCreate)
                }
            }
        }
    }

    private func submit() {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return }
        isSubmitting = true
        Task {
            let success = await onCreate(
                parentChannel.id,
                trimmedName,
                description.trimmingCharacters(in: .whitespacesAndNewlines),
                position,
                max(0, maxUsers)
            )
            isSubmitting = false
            if success {
                InteractionFeedback.action()
                dismiss()
            }
        }
    }
}
