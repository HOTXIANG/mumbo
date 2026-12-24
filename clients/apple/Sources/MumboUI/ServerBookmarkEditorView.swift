import MumboCore
import SwiftUI

/// Add / edit modal for Mumbo control-plane server bookmarks.
public struct ServerBookmarkEditorView: View {
    public let existingBookmark: MumboServerBookmark?
    public let onSave: (MumboServerBookmark) -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var name: String
    @State private var baseURLString: String
    @State private var identity: String
    @State private var displayName: String

    public init(
        bookmark: MumboServerBookmark? = nil,
        onSave: @escaping (MumboServerBookmark) -> Void
    ) {
        self.existingBookmark = bookmark
        self.onSave = onSave
        _name = State(initialValue: bookmark?.name ?? "")
        _baseURLString = State(initialValue: bookmark?.baseURLString ?? "http://127.0.0.1:8080")
        _identity = State(initialValue: bookmark?.identity ?? "mumbo-user")
        _displayName = State(initialValue: bookmark?.displayName ?? "")
    }

    private var canSave: Bool {
        let trimmedURL = baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedIdentity = identity.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty, !trimmedIdentity.isEmpty,
              let url = URL(string: trimmedURL),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil else {
            return false
        }
        return true
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section("Server") {
                    TextField("Name (e.g. Local Dev)", text: $name)
                    TextField("Control Plane URL", text: $baseURLString)
                        #if os(iOS)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()
                }

                Section("Identity") {
                    TextField("Username / Identity", text: $identity)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()
                    TextField("Display Name (optional)", text: $displayName)
                }
            }
            #if os(macOS)
            .formStyle(.grouped)
            .frame(minWidth: 420, minHeight: 280)
            #endif
            .navigationTitle(existingBookmark == nil ? "Add Server" : "Edit Server")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        InteractionFeedback.cancel()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let trimmedURL = baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
                        let trimmedIdentity = identity.trimmingCharacters(in: .whitespacesAndNewlines)
                        let trimmedDisplay = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
                        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
                        let fallbackName = URL(string: trimmedURL)?.host ?? "Mumbo Server"

                        let bookmark = MumboServerBookmark(
                            id: existingBookmark?.id ?? UUID(),
                            name: trimmedName.isEmpty ? fallbackName : trimmedName,
                            baseURLString: trimmedURL,
                            identity: trimmedIdentity,
                            displayName: trimmedDisplay.isEmpty ? trimmedIdentity : trimmedDisplay
                        )
                        InteractionFeedback.action()
                        onSave(bookmark)
                        dismiss()
                    }
                    .disabled(!canSave)
                }
            }
        }
    }
}
