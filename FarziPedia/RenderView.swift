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
                    case .failed(let msg):
                        failure(msg)
                    }

                    if !job.visibleFacts.isEmpty {
                        notanda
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

    /// Facts from the video, appearing as capture passes the moment each comes up.
    private var notanda: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Notanda")
                    .font(Theme.serif(13, .semibold))
                    .tracking(3)
                    .textCase(.uppercase)
                    .foregroundStyle(Theme.sepia)
                Text("things worth noting")
                    .font(Theme.serif(13).italic())
                    .foregroundStyle(Theme.inkSoft)
            }
            ForEach(job.visibleFacts) { fact in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(fmtTs(fact.timestamp))
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .foregroundStyle(Theme.vermillion)
                        .frame(minWidth: 38, alignment: .leading)
                    Text(fact.fact)
                        .font(Theme.serif(16))
                        .foregroundStyle(Theme.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.parchmentLight.opacity(0.7), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.sepia.opacity(0.25)))
        .animation(.easeOut(duration: 0.45), value: job.visibleFacts.count)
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

/// Hosts an existing WKWebView instance (owned by the job) in SwiftUI.
struct WebViewHost: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
