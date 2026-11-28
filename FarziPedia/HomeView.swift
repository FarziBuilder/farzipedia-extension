import SwiftUI

struct HomeView: View {
    @EnvironmentObject private var store: CodexStore
    @State private var path: [Route] = []
    @State private var link = ""
    @State private var showSignIn = false
    /// Offer Google sign-in once, on first launch; afterwards it's the link under the button.
    @AppStorage("fp.offeredYouTubeSignIn") private var offeredSignIn = false
    @ObservedObject private var youtube = YouTubeAccount.shared

    private var videoId: String? { YouTubeLink.videoId(from: link) }

    var body: some View {
        NavigationStack(path: $path) {
            ZStack {
                ParchmentBackground()
                List {
                    Section {
                        header
                    }
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)

                    if !store.summaries.isEmpty || !store.pending.isEmpty {
                        Section {
                            ForEach(store.pending) { p in
                                PendingRow(pending: p)
                                    .listRowBackground(Theme.parchmentLight.opacity(0.6))
                            }
                            ForEach(store.summaries) { s in
                                NavigationLink(value: Route.codex(s.id)) {
                                    LibraryRow(summary: s)
                                }
                                .listRowBackground(Theme.parchmentLight.opacity(0.6))
                            }
                            .onDelete { idx in
                                idx.map { store.summaries[$0].id }.forEach(store.delete)
                            }
                        } header: {
                            Text("Thy Library")
                                .font(Theme.serif(15, .semibold))
                                .foregroundStyle(Theme.sepia)
                                .textCase(.uppercase)
                        }
                    }
                }
                .scrollContentBackground(.hidden)
            }
            .navigationDestination(for: Route.self) { route in
                switch route {
                case .render(let input):
                    RenderView(input: input) { jobId in
                        // Swap the render screen for the finished codex.
                        path.removeLast()
                        path.append(.codex(jobId))
                    }
                case .codex(let id):
                    CodexView(id: id)
                }
            }
        }
        .sheet(isPresented: $showSignIn) { YouTubeSignInView() }
        .task {
            await youtube.refresh()
            if !youtube.signedIn && !offeredSignIn {
                offeredSignIn = true
                showSignIn = true
            }
        }
        // A tapped "Thy codex is ready" notification opens that codex.
        .onReceive(NotificationCenter.default.publisher(for: .fpOpenCodex)) { note in
            guard let id = note.object as? String, store.summary(id) != nil else { return }
            path = [.codex(id)]
        }
        // Codices written while the app was away; refresh the in-progress rows on return.
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            store.refreshPending()
        }
    }

    /// Title page: inscription, wordmark, motto, ornament, then the link field.
    private var header: some View {
        VStack(spacing: 0) {
            Text("Veni · Vidi · Vici")
                .font(Theme.serif(12, .semibold))
                .tracking(4)
                .textCase(.uppercase)
                .foregroundStyle(Theme.sepia)
                .padding(.top, 28)
            Wordmark(size: 36)
                .padding(.top, 12)
            Text("Peccare Audacter")
                .font(Theme.serif(19).italic())
                .foregroundStyle(Theme.inkSoft)
                .padding(.top, 6)
            OrnamentRule()
                .padding(.top, 18)
                .padding(.bottom, 16)

            // What to do, in Latin, then the plain gloss.
            Text("Da mihi pelliculam, reddam tibi codicem.")
                .font(Theme.serif(16, .semibold).italic())
                .foregroundStyle(Theme.vermillion)
                .multilineTextAlignment(.center)
            Text("Give me a video, and I shall render thee a codex: a beautiful, illustrated blog of its wisdom.")
                .font(Theme.serif(15))
                .foregroundStyle(Theme.inkSoft)
                .multilineTextAlignment(.center)
                .padding(.top, 6)
                .padding(.horizontal, 8)
                .padding(.bottom, 20)

            VStack(spacing: 14) {
                linkField
                if !link.isEmpty && videoId == nil {
                    Text("FarziPedia can't read that link yet.")
                        .font(Theme.serif(14))
                        .foregroundStyle(Theme.vermillion)
                }
                Button("Render the Codex", action: render)
                    .buttonStyle(WaxButtonStyle())
                    .disabled(videoId == nil)
                    .opacity(videoId == nil ? 0.5 : 1)
                youtubeSignIn
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.bottom, 8)
    }

    /// YouTube Premium removes the ads that otherwise interrupt capture.
    @ViewBuilder private var youtubeSignIn: some View {
        if youtube.signedIn {
            HStack(spacing: 6) {
                Text("Signed in to YouTube ✓")
                Text("·")
                Button("Sign out") { Task { await youtube.signOut() } }
                    .buttonStyle(.borderless)
                    .tint(Theme.vermillion)
            }
            .font(Theme.serif(14).italic())
            .foregroundStyle(Theme.sepia)
        } else {
            Button("Have YouTube Premium? Sign in to skip the ads") { showSignIn = true }
                .buttonStyle(.borderless)
                .font(Theme.serif(14).italic())
                .tint(Theme.sepia)
        }
    }

    private var linkField: some View {
        HStack {
            TextField("Paste a video link", text: $link)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .submitLabel(.go)
                .onSubmit(render)
                .font(Theme.serif(17))
                .foregroundStyle(Theme.ink)
            PasteButton(payloadType: String.self) { strings in
                if let s = strings.first { link = s }
            }
            .labelStyle(.iconOnly)
            .buttonBorderShape(.capsule)
            .tint(Theme.sepia)
        }
        .padding(12)
        .background(Theme.parchmentLight, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.sepia.opacity(0.35)))
    }

    private func render() {
        guard videoId != nil else { return }
        path.append(.render(link))
        link = ""
    }
}

/// A render whose post is still being written in the background.
private struct PendingRow: View {
    let pending: PendingCodex

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                Theme.parchmentDark
                ProgressView().tint(Theme.vermillion)
            }
            .frame(width: 88, height: 50)
            .clipShape(RoundedRectangle(cornerRadius: 6))

            VStack(alignment: .leading, spacing: 3) {
                Text(pending.title)
                    .font(Theme.serif(16, .semibold))
                    .foregroundStyle(Theme.ink)
                    .lineLimit(2)
                Text("the scribe writeth…")
                    .font(Theme.serif(13).italic())
                    .foregroundStyle(Theme.inkSoft)
            }
        }
        .padding(.vertical, 4)
    }
}

private struct LibraryRow: View {
    @EnvironmentObject private var store: CodexStore
    let summary: CodexSummary

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if let img = store.thumbnail(summary.id) {
                    Image(uiImage: img).resizable().scaledToFill()
                } else {
                    Theme.parchmentDark.overlay(Text("❦").foregroundStyle(Theme.vermillion))
                }
            }
            .frame(width: 88, height: 50)
            .clipShape(RoundedRectangle(cornerRadius: 6))

            VStack(alignment: .leading, spacing: 3) {
                Text(summary.title)
                    .font(Theme.serif(16, .semibold))
                    .foregroundStyle(Theme.ink)
                    .lineLimit(2)
                Text([summary.channel, summary.createdAt.formatted(date: .abbreviated, time: .omitted)]
                        .filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(Theme.serif(13))
                    .foregroundStyle(Theme.inkSoft)
            }
        }
        .padding(.vertical, 4)
    }
}
