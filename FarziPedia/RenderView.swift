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
                    WebViewHost(webView: job.webView)
                        .frame(height: 300)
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
                    case .running, .done:
                        progress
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
                Text("\(fmtTs(ctx.date.timeIntervalSince(job.startedAt))) elapsed · keep the app open")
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

/// Hosts an existing WKWebView instance (owned by the job) in SwiftUI.
struct WebViewHost: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
