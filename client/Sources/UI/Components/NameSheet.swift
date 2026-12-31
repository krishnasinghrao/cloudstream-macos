import SwiftUI

/// Asks for the name of something new, or a new name for `currentName`.
/// What `save` throws stays in the sheet.
struct NameSheet: View {
    let title: String
    let prompt: String
    let hint: String
    let currentName: String?
    /// Gets the name as it is kept.
    let save: @MainActor (String) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var failure: String?
    @FocusState private var nameFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.headline)
            TextField("Name", text: $name, prompt: Text(prompt))
                .textFieldStyle(.roundedBorder)
                .focused($nameFocused)
                .onSubmit(submit)
                .onChange(of: name) { failure = nil }
            if let failure {
                Label(failure, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.red)
            } else if currentName == nil {
                Text(hint)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(currentName == nil ? "Create" : "Rename", action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(LibraryPagePolicy.normalizedName(name) == nil)
            }
        }
        .padding(20)
        .frame(width: 380)
        .onAppear {
            name = currentName ?? ""
            nameFocused = true
        }
        .onChange(of: ProfileStore.shared.activeID) { dismiss() }
        .onChange(of: AppLock.shared.isLocked) { _, locked in if locked { dismiss() } }
    }

    private func submit() {
        guard let normalized = LibraryPagePolicy.normalizedName(name) else { return }
        do {
            try save(normalized)
            dismiss()
        } catch {
            failure = error.localizedDescription
        }
    }
}
