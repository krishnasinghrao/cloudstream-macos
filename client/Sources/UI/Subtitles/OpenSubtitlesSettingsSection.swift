import SwiftUI

/// Settings ▸ Subtitles: the user's own OpenSubtitles account and the
/// automatic search. Both are optional.
struct OpenSubtitlesSettingsSection: View {
    @Bindable var preferences: UserPreferences
    var finder: SubtitleFinder = .shared

    @State private var username = ""
    @State private var password = ""
    @State private var isBusy = false
    @State private var problem: String?

    var body: some View {
        Section {
            if let name = finder.username {
                LabeledContent("Account") {
                    HStack {
                        Text(name).foregroundStyle(.secondary)
                        Button("Sign Out") { Task { await finder.signOut() } }
                    }
                }
                LabeledContent("Downloads left today", value: Self.left(finder.allowance))
            } else {
                TextField("User name", text: $username)
                    .textContentType(.username)
                SecureField("Password", text: $password)
                    .textContentType(.password)
                    .onSubmit(signIn)
                HStack {
                    Link("Create a free account…", destination: OpenSubtitlesClient.website)
                    Spacer()
                    if isBusy { ProgressView().controlSize(.small) }
                    Button("Sign In", action: signIn)
                        .disabled(!canSignIn)
                }
            }
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill").font(.callout).foregroundStyle(.orange)
            }
            Toggle("Find subtitles automatically when a source has none in my languages", isOn: $preferences.findSubtitlesAutomatically)
                .disabled(finder.username == nil || !preferences.autoSelectSubtitles)
                .help(finder.username == nil ? "Sign in first" : preferences.autoSelectSubtitles ? "Once for each film or episode"
                    : "Turn on subtitles automatically first")
        } header: {
            Text("OpenSubtitles.com")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text("Find Subtitles… is in the player’s subtitle menu and in the menu of a downloaded video. Searching sends the title or its IMDb or TMDB number and your languages, nothing else about you. Without an account you can download 5 files a day, with a free one about 20.")
                    .foregroundStyle(.secondary)
                OpenSubtitlesCredit()
            }
        }
        .task(id: finder.username) {
            guard finder.username != nil else { return }
            do { try await finder.refreshAllowance() } catch { if !Task.isCancelled { problem = error.localizedDescription } }
        }
    }

    private var canSignIn: Bool { !isBusy && !username.trimmingCharacters(in: .whitespaces).isEmpty && !password.isEmpty }

    private func signIn() {
        guard canSignIn else { return }
        isBusy = true
        problem = nil
        Task {
            defer { isBusy = false }
            do {
                try await finder.signIn(username: username.trimmingCharacters(in: .whitespaces), password: password)
                password = ""
            } catch {
                problem = error.localizedDescription
            }
        }
    }

    static func left(_ allowance: SubtitleAllowance?, now: Date = Date()) -> String {
        guard let allowance else { return "—" }
        if let resetsAt = allowance.resetsAt, allowance.remaining == 0 {
            return resetsAt > now ? "None, starts again \(OpenSubtitlesError.time(resetsAt, now: now))" : "—"
        }
        return allowance.allowed.map { "\(allowance.remaining) of \($0)" } ?? "\(allowance.remaining)"
    }
}
