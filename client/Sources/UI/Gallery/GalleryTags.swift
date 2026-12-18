import AppKit
import SwiftUI

/// A still's own tags in the still view (ADR-0024): chips to remove, a field
/// to add, and the tags already used elsewhere one click away.
struct StillTagEditor: View {
    let still: GalleryStillSummary
    @State private var draft = ""

    var body: some View {
        let store = LibraryStore.shared
        let suggestions = store.readForDisplay(or: [], { try store.galleryTags() })
            .filter { tag in !still.tags.contains { $0.caseInsensitiveCompare(tag) == .orderedSame } }
        DetailsControlFlow(spacing: 6, rowSpacing: 6) {
            ForEach(still.tags, id: \.self) { tag in
                HStack(spacing: 4) {
                    Text(tag).lineLimit(1)
                    Button {
                        save(still.tags.filter { $0 != tag })
                    } label: {
                        Image(systemName: "xmark").font(.caption2.weight(.bold))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Remove tag \(tag)")
                    .help("Remove this tag")
                }
                .font(.callout)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(.quaternary))
            }
            if still.tags.count < GalleryPolicy.maxTagsPerStill {
                TextField("Add Tag", text: $draft)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 140)
                    .onSubmit(add)
                    .accessibilityLabel("Add a tag")
                if !suggestions.isEmpty {
                    Menu("Tags") {
                        ForEach(suggestions, id: \.self) { tag in
                            Button(tag) { save(still.tags + [tag]) }
                        }
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help("Add a tag you've used before")
                }
            }
        }
        .disabled(AppLock.shared.isLocked)
    }

    private func add() {
        guard GalleryPolicy.normalizedTag(draft) != nil else { return }
        save(still.tags + [draft])
        draft = ""
    }

    private func save(_ tags: [String]) {
        let store = LibraryStore.shared
        store.perform { try store.setGalleryTags(tags, stillID: still.id) }
    }
}

/// A still's main colours as swatches; clicking one copies its hex code.
struct StillPalette: View {
    let colours: [String]
    @State private var copied: String?

    var body: some View {
        HStack(spacing: 6) {
            ForEach(colours, id: \.self) { hex in
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(hex, forType: .string)
                    copied = hex
                } label: {
                    RoundedRectangle(cornerRadius: 4)
                        .fill(Self.color(hex) ?? .clear)
                        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(.quaternary))
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
                .help("Copy \(hex)")
                .accessibilityLabel("Colour \(hex)")
                .accessibilityHint("Copies the colour code")
            }
            if let copied {
                Text("Copied \(copied)").font(.caption).foregroundStyle(.secondary).monospaced()
                    .task(id: copied) {
                        try? await Task.sleep(for: .seconds(2))
                        self.copied = nil
                    }
            }
        }
    }

    /// The colour of "#RRGGBB" in sRGB.
    static func color(_ hex: String) -> Color? {
        guard hex.count == 7, hex.hasPrefix("#"), let value = UInt32(hex.dropFirst(), radix: 16) else { return nil }
        return Color(.sRGB, red: Double(value >> 16 & 0xFF) / 255, green: Double(value >> 8 & 0xFF) / 255,
                     blue: Double(value & 0xFF) / 255)
    }
}

/// The Tags submenu of a still's context menu: every tag in the gallery,
/// ticked where the still carries it, and New Tag to open the still.
struct StillTagsMenu: View {
    let still: GalleryStillSummary
    let onNewTag: () -> Void

    var body: some View {
        let store = LibraryStore.shared
        let all = store.readForDisplay(or: [], { try store.galleryTags() })
        Menu("Tags") {
            ForEach(all, id: \.self) { tag in
                let on = still.tags.contains { $0.caseInsensitiveCompare(tag) == .orderedSame }
                Toggle(tag, isOn: Binding(get: { on }, set: { isOn in
                    let tags = isOn ? still.tags + [tag]
                        : still.tags.filter { $0.caseInsensitiveCompare(tag) != .orderedSame }
                    store.perform { try store.setGalleryTags(tags, stillID: still.id) }
                }))
            }
            if !all.isEmpty { Divider() }
            Button("New Tag…", action: onNewTag)
        }
        .disabled(AppLock.shared.isLocked)
    }
}
