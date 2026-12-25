import SwiftUI

// MARK: - Semantic palette (ADR-0010: system colors, both appearances)

extension Color {
    /// Content-layer canvas — the standard window background.
    static let canvas = Color(nsColor: .windowBackgroundColor)
    /// Inset cards, rows and artwork placeholders. The standard control
    /// background, except in light appearance from macOS 26 on: there it is
    /// the same white as the window's, and every card, placeholder and
    /// loading shelf disappeared into the page.
    static let cardSurface = Color(nsColor: NSColor(name: nil) { appearance in
        if #available(macOS 26.0, *), appearance.bestMatch(from: [.aqua, .darkAqua]) == .aqua { return NSColor(white: 0.955, alpha: 1) }
        return .controlBackgroundColor
    })
    /// Hover fill for cards and rows; adapts to appearance.
    static let hoverFill = Color.primary.opacity(0.06)
    /// Subtle borders around inset cards.
    static let cardBorder = Color(nsColor: .separatorColor)

    static let textTertiary = Color(nsColor: .tertiaryLabelColor)
}

// MARK: - Artwork heroes

/// Home's hero and a title page's: artwork from edge to edge with white text
/// on it. In dark appearance the artwork dissolves into the page. In light
/// appearance it can't, since the text would end up white on white: there it
/// is shaded behind the text as in dark, and ends in a clean edge.
enum ArtworkHero {
    /// Behind the white text until the picture is there. Dark in light
    /// appearance too, where a card's surface is close to white.
    static let surface = Color(white: 0.14)

    /// The artwork may run up behind a clear toolbar. Before macOS 26 a
    /// toolbar's controls have no background of their own, and in light
    /// appearance they are dark: they keep the toolbar's.
    /// So does a toolbar with the window's tab bar below it, which would lie
    /// across the artwork.
    @MainActor
    static func runsUnderToolbar(in window: WindowSession, colorScheme: ColorScheme) -> Bool {
        guard !window.isFullScreen, !window.showsTabBar else { return false }
        if #available(macOS 26.0, *) { return true }
        return colorScheme == .dark
    }
}

// MARK: - Press feedback

/// Controls that start playback: the press itself is acknowledged (dim plus a
/// slight sink) before the player window appears.
struct PressFeedbackButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.7 : 1)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

// MARK: - Loading placeholder

struct LoadingView: View {
    let label: String

    init(_ label: String = "Loading…") {
        self.label = label
    }

    var body: some View {
        VStack(spacing: 12) {
            ProgressView()
                .controlSize(.regular)
            Text(label)
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Watch status menu

/// The "Watch Status" submenu of a title's context menu. A picker, so the
/// title's current status carries the native checkmark.
struct WatchStatusMenu: View {
    let current: WatchType?
    let onSelect: (WatchType) -> Void

    var body: some View {
        Picker("Watch Status", selection: Binding<WatchType?>(
            get: { current },
            set: { if let type = $0, type != current { onSelect(type) } },
        )) {
            ForEach(WatchType.allCases) { type in
                Text(type.label).tag(WatchType?.some(type))
            }
        }
        .pickerStyle(.menu)
    }
}

// MARK: - App lock

extension View {
    /// For the content of a sheet or popover: it is a window of its own,
    /// above the lock screen, so it goes when the app locks.
    func closesOnLock() -> some View { modifier(ClosesOnLock()) }

    /// Runs when the app locks: takes back a question or panel held in view
    /// state, which would stay above the lock screen too.
    func onLock(_ reset: @escaping @MainActor () -> Void) -> some View {
        onChange(of: AppLock.shared.isLocked) { _, locked in if locked { reset() } }
    }
}

private struct ClosesOnLock: ViewModifier {
    @Environment(\.dismiss) private var dismiss

    func body(content: Content) -> some View { content.onLock { dismiss() } }
}

// MARK: - Hoverable row

/// A full-width list row that is a button: a subtle rounded fill follows the
/// pointer and the press dims it, as in Finder and Music lists.
struct HoverRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        HoverRow(configuration: configuration)
    }

    private struct HoverRow: View {
        let configuration: ButtonStyleConfiguration
        @State private var hovering = false

        var body: some View {
            configuration.label
                .padding(.horizontal, 8)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(hovering || configuration.isPressed ? Color.hoverFill : .clear)
                )
                .opacity(configuration.isPressed ? 0.75 : 1)
                .contentShape(.rect(cornerRadius: 8, style: .continuous))
                .onHover { hovering = $0 }
        }
    }
}
