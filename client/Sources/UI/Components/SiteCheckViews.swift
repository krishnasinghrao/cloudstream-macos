import SwiftUI
import WebKit

/// Offers a site's check that only a person can answer, in the same place and
/// shape as the app's other short messages. Pressing Answer opens the site's
/// own page in a sheet.
struct SiteCheckBanner: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown: WebViewSolverService.SiteCheck?

    var body: some View {
        let service = WebViewSolverService.shared
        let isLocked = AppLock.shared.isLocked
        VStack(spacing: 0) {
            if !isLocked, let check = service.offers.first {
                HStack(spacing: 12) {
                    Label("\(check.host) asks if you’re a person", systemImage: "person.fill.questionmark")
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .accessibilityAddTraits(.isStaticText)
                    Button("Answer…") {
                        service.open(check)
                        if service.openCheck?.id == check.id { shown = check }
                    }
                    .buttonStyle(.link)
                    .help("Opens the site’s own check. Its videos stay missing until someone answers it.")
                    Button("Dismiss", systemImage: "xmark") { service.decline(check) }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .help("Don’t ask about this site again until CloudStream is reopened")
                }
                .font(.callout)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.regularMaterial, in: Capsule())
                .shadow(color: .black.opacity(0.2), radius: 6, y: 2)
                .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.22), value: service.offers.first?.id)
        .sheet(item: $shown, onDismiss: { if let open = service.openCheck { service.close(open) } }) { check in
            SiteCheckSheet(check: check) { shown = nil }
        }
        // Answered, or ended with the engine it belonged to.
        .onChange(of: service.openCheck?.id) { _, open in
            guard let answered = shown, open != answered.id else { return }
            shown = nil
            if answered.passed { AppState.shared.presentNotice("You’re through. Search or open the title again to see what \(answered.host) has.") }
        }
        .onChange(of: isLocked) { _, locked in if locked { shown = nil } }
    }
}

/// The site's own check in a page large enough to answer it.
private struct SiteCheckSheet: View {
    let check: WebViewSolverService.SiteCheck
    let done: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Group {
                if check.unavailable {
                    ContentUnavailableView("Couldn’t open the check", systemImage: "wifi.exclamationmark",
                                           description: Text("Try again in a moment."))
                } else if let webView = check.webView {
                    SiteCheckPage(webView: webView)
                } else {
                    ProgressView()
                }
            }
            .frame(width: 720, height: 520)
            Divider()
            HStack {
                Text("This page belongs to \(check.host). It closes by itself once the site lets you through.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Spacer()
                Button("Cancel", role: .cancel, action: done).keyboardShortcut(.cancelAction)
            }
            .padding(12)
        }
        .frame(width: 720)
    }
}

private struct SiteCheckPage: NSViewRepresentable {
    let webView: WKWebView
    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ view: WKWebView, context: Context) {}
}
