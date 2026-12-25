import SwiftUI

/// Full-window lock screen (Phase 7.3).
struct LockView: View {
    private var lock: AppLock { AppLock.shared }

    var body: some View {
        ZStack {
            Rectangle().fill(.ultraThickMaterial).ignoresSafeArea()
            VStack(spacing: 16) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 44, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text("CloudStream is locked")
                    .font(.title2.weight(.semibold))
                Text("Profile: \(ProfileStore.shared.active.name)")
                    .foregroundStyle(.secondary)
                Button {
                    Task { await lock.unlock() }
                } label: {
                    Label("Unlock with \(AppLock.biometryName)", systemImage: "touchid")
                        .padding(.horizontal, 8)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
                if let error = lock.lastError {
                    Text(error)
                        .font(.callout)
                        .foregroundStyle(.red)
                }
            }
            .padding(40)
        }
        .task { await lock.unlock() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("CloudStream is locked")
    }
}

/// Sidebar footer: current profile + switcher (Phase 7.2).
struct ProfileSwitcher: View {
    @State private var showManager = false
    @State private var isHovered = false
    private var store: ProfileStore { ProfileStore.shared }

    var body: some View {
        Menu {
            ForEach(store.profiles) { profile in
                Button {
                    Task { _ = await AppLock.shared.switchProfile(to: profile) }
                } label: {
                    Label(profile.name + (profile.requiresUnlock ? " 🔒" : ""), systemImage: profile.id == store.activeID ? "checkmark" : profile.symbol)
                }
                .disabled(profile.id == store.activeID)
            }
            Divider()
            Button("Manage Profiles…") { showManager = true }
            if UserPreferences.shared.requireUnlock || store.active.requiresUnlock {
                Button("Lock Now") { AppLock.shared.lockIfEnabled(reason: "manual") }
                    .keyboardShortcut("l", modifiers: [.command, .control])
            }
        } label: {
            HStack(spacing: 8) {
                // Circular avatar, as Apple TV for Mac's account button.
                Image(systemName: store.active.symbol)
                    .font(.title)
                    .foregroundStyle(.secondary)
                    .frame(width: 32, height: 32)
                    .background(.quaternary, in: Circle())
                    .overlay {
                        Circle().strokeBorder(.primary.opacity(0.12), lineWidth: 1)
                    }
                    .accessibilityHidden(true)
                Text(store.active.name)
                    .font(.body)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 2)
            .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
            .contentShape(Rectangle())
            .background(isHovered ? Color.primary.opacity(0.06) : .clear, in: RoundedRectangle(cornerRadius: 8))
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        // The sidebar's shared column: the avatar centres on the row icons.
        .padding(.horizontal, SidebarLayout.edgeInset)
        .padding(.vertical, 8)
        .onHover { isHovered = $0 }
        .help("Switch profile: \(store.active.name)")
        .accessibilityIdentifier("Sidebar Profile")
        .accessibilityLabel("Profile: \(store.active.name). Switch profile")
        .sheet(isPresented: $showManager) { ProfileManagerView() }
    }
}

/// Add, rename, restyle, lock and delete profiles.
struct ProfileManagerView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var newName = ""
    @State private var error: String?
    @State private var pendingDelete: ViewerProfile?
    private var store: ProfileStore { ProfileStore.shared }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Profiles")
                .font(.title3.weight(.semibold))
            Text("Each profile has its own library, watch history and per-show settings. Downloads, extensions and app settings are shared.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            List {
                ForEach(store.profiles) { profile in
                    row(profile)
                }
            }
            .listStyle(.inset(alternatesRowBackgrounds: true))
            .frame(minHeight: 220)

            HStack {
                TextField("New profile name", text: $newName)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(addProfile)
                Button("Add", action: addProfile)
                    .disabled(ProfileStore.sanitizedName(newName) == nil || store.profiles.count >= ProfileStore.maxProfiles)
            }

            if let error {
                Text(error).font(.callout).foregroundStyle(.red)
            }

            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 480, height: 480)
        // A sheet is a window of its own, above the lock screen.
        .onChange(of: AppLock.shared.isLocked) { _, locked in
            if locked {
                pendingDelete = nil
                dismiss()
            }
        }
        .confirmationDialog(
            "Delete “\(pendingDelete?.name ?? "")”?",
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
            presenting: pendingDelete,
        ) { profile in
            Button("Delete Profile", role: .destructive) {
                Task {
                    do { _ = try await AppLock.shared.deleteProfile(profile) } catch { self.error = error.localizedDescription }
                }
            }
        } message: { _ in
            Text("Its library, watch history and per-show settings are deleted. This can't be undone. Automatic backups of this profile stay in the Backups folder.")
        }
    }

    private func row(_ profile: ViewerProfile) -> some View {
        HStack(spacing: 10) {
            ProfileSymbolPicker(selection: profile.symbol) { save(profile, symbol: $0) }
                .accessibilityLabel("Change icon for \(profile.name)")

            ProfileNameField(name: profile.name) { newName in
                // The row may have been drawn before another change to the profile.
                guard var current = store.profiles.first(where: { $0.id == profile.id }) else { return }
                current.name = newName
                try? store.update(current)
            }

            if profile.id == store.activeID {
                Text("Active").font(.caption).foregroundStyle(.secondary)
            }

            Toggle("Lock", isOn: Binding(
                get: { profile.requiresUnlock },
                set: { newValue in
                    Task {
                        // Turning a lock on (or off) needs the owner's approval.
                        guard await AppLock.shared.verifyCanEnable() else { return }
                        var copy = profile
                        copy.requiresUnlock = newValue
                        try? store.update(copy)
                    }
                },
            ))
            .toggleStyle(.checkbox)
            .help("Require \(AppLock.biometryName) to use this profile")

            Button(role: .destructive) {
                pendingDelete = profile
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .disabled(profile.isDefault || profile.id == store.activeID)
            .help(profile.isDefault ? "The main profile can't be deleted" : "Delete profile")
            .accessibilityLabel("Delete \(profile.name)")
        }
    }

    private func save(_ profile: ViewerProfile, symbol: String) {
        var copy = profile
        copy.symbol = symbol
        try? store.update(copy)
    }

    private func addProfile() {
        do {
            try store.add(name: newName, symbol: ViewerProfile.symbols[store.profiles.count % ViewerProfile.symbols.count])
            newName = ""
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// A profile's name, edited as a draft: saving every keystroke trimmed the
/// space that a second word needs, and refused an emptied field.
private struct ProfileNameField: View {
    let name: String
    let onSave: (String) -> Void
    @State private var draft: String
    @FocusState private var isFocused: Bool

    init(name: String, onSave: @escaping (String) -> Void) {
        self.name = name
        self.onSave = onSave
        _draft = State(initialValue: name)
    }

    var body: some View {
        TextField("Name", text: $draft)
            .textFieldStyle(.plain)
            .focused($isFocused)
            .onSubmit(save)
            .onChange(of: isFocused) { _, focused in if !focused { save() } }
            .onChange(of: name) { _, saved in draft = saved }
            .onDisappear(perform: save)
    }

    private func save() {
        guard let clean = ProfileStore.sanitizedName(draft) else {
            draft = name
            return
        }
        draft = clean
        if clean != name { onSave(clean) }
    }
}

/// Icon button that opens a grid of profile symbols. A `Menu` can't be used here:
/// macOS menu items need a text title, so image-only items render as blank rows.
private struct ProfileSymbolPicker: View {
    let selection: String
    let onPick: (String) -> Void
    @State private var isPresented = false

    var body: some View {
        Button { isPresented.toggle() } label: {
            Image(systemName: selection)
                .font(.title2)
                .foregroundStyle(Color.accentColor)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Change icon")
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(36), spacing: 6), count: 5), spacing: 6) {
                ForEach(ViewerProfile.symbols, id: \.self) { symbol in
                    Button {
                        onPick(symbol)
                        isPresented = false
                    } label: {
                        Image(systemName: symbol)
                            .font(.title2)
                            .foregroundStyle(symbol == selection ? Color.white : Color.accentColor)
                            .frame(width: 36, height: 36)
                            .background(
                                RoundedRectangle(cornerRadius: 8)
                                    .fill(symbol == selection ? Color.accentColor : Color.clear),
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(symbol.replacing(".fill", with: "").replacing(".", with: " "))
                    .accessibilityAddTraits(symbol == selection ? .isSelected : [])
                }
            }
            .padding(10)
            .closesOnLock()
        }
    }
}
