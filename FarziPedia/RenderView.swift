import SwiftUI
import WebKit

/// Live progress for one render. The YouTube page stays visible at the top:
/// frames are captured from it, and the user can tap "Skip ad" there.
struct RenderView: View {
    @EnvironmentObject private var store: CodexStore
    @StateObject private var job = RenderJob()
    let input: String
    let onDone: (String) -> Void

    var body: some View {
        ZStack {
            ParchmentBackground()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    // capture.js shows only the player, so the frame is just the video.
                    WebViewHost(webView: job.webView)
                        .aspectRatio(16 / 9, contentMode: .fit)
                        .background(Color.black)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.sepia.opacity(0.4)))

                    if let meta = job.meta {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(meta.title)
                                .font(Theme.serif(18, .semibold))
                                .foregroundStyle(Theme.ink)
                            Text("\(meta.channel) · \(fmtTs(meta.duration))")
                                .font(Theme.serif(14))
                                .foregroundStyle(Theme.inkSoft)
                        }
                    }

                    switch job.state {
                    case .running, .writing, .done:
                        progress
                        FactPopups(facts: job.facts)
                    case .failed(let msg):
                        failure(msg)
                    }

                    if !job.warnings.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(Array(job.warnings.enumerated()), id: \.offset) { _, w in
                                Text("⚠︎ \(w)")
                                    .font(Theme.serif(13))
                                    .foregroundStyle(Theme.sepia)
                            }
                        }
                    }
                }
                .padding(16)
            }
        }
        .navigationTitle("Rendering")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if job.meta == nil, case .running = job.state, job.frac == 0 {
                job.start(input: input, store: store)
            }
        }
        .onDisappear { job.cancel() }
        .onChange(of: job.state) { _, state in
            if case .done(let id) = state { onDone(id) }
        }
    }

    /// Capture needs the app open; writing doesn't.
    private var leaveHint: String {
        if case .writing = job.state {
            return "thou mayest leave; FarziPedia shall notify thee when thy codex is ready"
        }
        return "keep the app open while it captures"
    }

    private var progress: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("whilst the master sketcheth thy codex…")
                .font(Theme.serif(15).italic())
                .foregroundStyle(Theme.inkSoft)
            ProgressView(value: job.frac)
                .tint(Theme.vermillion)
            Text(job.message)
                .font(Theme.serif(16))
                .foregroundStyle(Theme.ink)
            TimelineView(.periodic(from: job.startedAt, by: 1)) { ctx in
                Text("\(fmtTs(ctx.date.timeIntervalSince(job.startedAt))) elapsed · \(leaveHint)")
                    .font(Theme.serif(13))
                    .foregroundStyle(Theme.inkSoft)
            }
        }
    }

    private func failure(_ msg: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("a misfortune hath befallen us")
                .font(Theme.serif(15).italic())
                .foregroundStyle(Theme.inkSoft)
            Text(msg)
                .font(.system(size: 14, design: .monospaced))
                .foregroundStyle(Theme.vermillion)
                .textSelection(.enabled)
            Button("Try again") { job.start(input: input, store: store) }
                .buttonStyle(WaxButtonStyle())
        }
    }
}

/// Facts from the video, popping up one at a time while the render runs: each card
/// rises into view, stays long enough to read, then gives way to the next, round
/// and round until the codex is ready.
private struct FactPopups: View {
    let facts: [VideoFact]
    @State private var index = 0
    @State private var shown = false

    var body: some View {
        ZStack {
            if shown, facts.indices.contains(index) {
                card(facts[index].fact)
                    .id(index)
                    .transition(.asymmetric(
                        insertion: .scale(scale: 0.92, anchor: .bottom).combined(with: .opacity).combined(with: .offset(y: 24)),
                        removal: .opacity.combined(with: .offset(y: -12))))
            }
        }
        .frame(maxWidth: .infinity, minHeight: facts.isEmpty ? 0 : 150, alignment: .top)
        .task(id: facts.count) { await cycle() }
    }

    private func card(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("❧  Notandum")
                .font(Theme.serif(12, .semibold))
                .tracking(3)
                .textCase(.uppercase)
                .foregroundStyle(Theme.sepia)
            Text(text)
                .font(Theme.serif(18))
                .foregroundStyle(Theme.ink)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.parchmentLight, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.sepia.opacity(0.3)))
        .shadow(color: Theme.ink.opacity(0.12), radius: 12, y: 6)
    }

    /// Show each fact for about as long as it takes to read, then the next.
    private func cycle() async {
        guard !facts.isEmpty else { return }
        index %= facts.count
        while !Task.isCancelled {
            withAnimation(.spring(response: 0.5, dampingFraction: 0.82)) { shown = true }
            let seconds = min(9, max(5, Double(facts[index].fact.count) / 18))
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            if Task.isCancelled { break }
            withAnimation(.easeIn(duration: 0.3)) { shown = false }
            try? await Task.sleep(nanoseconds: 500_000_000)
            index = (index + 1) % facts.count
        }
    }
}

/// Hosts an existing WKWebView instance (owned by the job) in SwiftUI.
struct WebViewHost: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
