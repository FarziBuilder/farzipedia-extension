import Foundation
import UIKit
import WebKit

/// The whole URL → codex pipeline. Port of runJob() in the extension's
/// service worker, with an in-app WKWebView standing in for the Chrome tab.
///
/// The web view must stay on screen while frames are captured: when the
/// canvas grab is blocked, frames come from a snapshot of the visible page.
@MainActor
final class RenderJob: ObservableObject {
    enum State: Equatable {
        case running
        case done(String)
        case failed(String)
    }

    @Published var state: State = .running
    @Published var message = "starting…"
    @Published var frac: Double = 0
    @Published var warnings: [String] = []
    @Published var meta: VideoMeta?
    @Published var startedAt = Date()

    let webView: WKWebView
    private var task: Task<Void, Never>?

    init() {
        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []
        if let url = Bundle.main.url(forResource: "capture", withExtension: "js"),
           let src = try? String(contentsOf: url, encoding: .utf8) {
            cfg.userContentController.addUserScript(
                WKUserScript(source: src, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
        }
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 300), configuration: cfg)
        webView.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1"
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.scrollView.isScrollEnabled = false
    }

    func start(input: String, store: CodexStore) {
        task?.cancel()
        state = .running
        message = "starting…"
        frac = 0
        warnings = []
        startedAt = Date()
        guard let videoId = YouTubeLink.videoId(from: input) else {
            state = .failed("That doesn't look like a YouTube link.")
            return
        }
        UIApplication.shared.isIdleTimerDisabled = true
        task = Task { [weak self] in
            await self?.run(videoId: videoId, store: store)
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        webView.stopLoading()
        UIApplication.shared.isIdleTimerDisabled = false
    }

    // MARK: - Pipeline

    private func run(videoId: String, store: CodexStore) async {
        do {
            // ---------- 1. Open the video + read player data ----------
            update("opening the video", 0.03)
            webView.load(URLRequest(url: URL(string: "https://m.youtube.com/watch?v=\(videoId)")!))

            update("reading video info", 0.06)
            let info: PlayerInfo = try await poll(seconds: 25) {
                let p: PlayerInfo = try await self.fp("readPlayerData")
                return p.videoId == videoId ? p : nil
            }
            if info.isLive { throw FPError("FarziPedia doesn't support livestreams yet — try a finished video.") }
            if info.isPrivate { throw FPError("This video is private.") }
            let meta = VideoMeta(videoId: info.videoId, title: info.title, channel: info.channel, duration: info.duration)
            self.meta = meta
            if meta.duration < 30 { throw FPError("Video is too short (under 30s) to be worth blogging.") }

            // ---------- 2. Transcript ----------
            update("fetching transcript", 0.10)
            let tr: TranscriptResult = try await fp("fetchTranscript")
            print("[FarziPedia] transcript via \(tr.source): \(tr.snippets.count) snippets")
            if tr.snippets.count < 8 {
                throw FPError("This video's caption track has too few snippets to write from. Try a different video.")
            }

            // ---------- 3. Plan timestamps ----------
            update("planning capture moments", 0.14)
            // Same cap as the extension: keeps the Claude call well under the proxy timeout.
            let maxFrames = min(25, max(15, Int((meta.duration / 60 * 2).rounded())))
            let timestamps = Planner.planTimestamps(tr.snippets, duration: meta.duration, maxTotal: maxFrames)
            if timestamps.isEmpty { throw FPError("Timestamp planner returned no timestamps.") }

            // ---------- 4. Pre-flight + capture loop ----------
            update("checking video player", 0.16)
            let pre: Preflight = try await poll(seconds: 30) {
                let p: Preflight = try await self.fp("preflight")
                if !p.ok { self.message = p.reason ?? "waiting for the player" }
                return p.ok ? p : nil
            }
            _ = pre

            var frames: [Frame] = []
            for (i, t) in timestamps.enumerated() {
                try Task.checkCancellation()
                update("capturing frame \(i + 1)/\(timestamps.count) (\(fmtTs(t)))", 0.16 + 0.55 * Double(i + 1) / Double(timestamps.count))
                if let f = try await captureFrame(at: t) {
                    frames.append(f)
                }
            }
            _ = try? await fp("restoreUi") as Bool

            if frames.isEmpty {
                throw FPError("No frames could be captured. Keep the app open and the video visible, then try again.")
            }
            if Double(frames.count) < Double(timestamps.count) * 0.4 {
                warn("Only \(frames.count)/\(timestamps.count) frames captured cleanly — the post may be sparse.")
            }
            webView.stopLoading()

            // ---------- 5. Claude (via FarziPedia's proxy) ----------
            update("asking Claude to write the post (\(frames.count) frames)", 0.78)
            var blog = try await ClaudeClient.generateBlogWithRetry(transcript: tr.snippets, frames: frames, meta: meta)

            let jobId = "ios-\(Int(Date().timeIntervalSince1970 * 1000))-\(UUID().uuidString.prefix(6).lowercased())"
            blog["meta"] = [
                "videoId": meta.videoId,
                "url": meta.url,
                "title": meta.title,
                "channel": meta.channel,
                "durationSeconds": meta.duration,
                "nFrames": frames.count,
                "nFramesPlanned": timestamps.count,
                "generatedAt": ISO8601DateFormatter().string(from: Date()),
            ] as [String: Any]
            try store.save(id: jobId, blog: blog, frames: frames, meta: meta,
                           heroTimestamp: (blog["hero_timestamp"] as? NSNumber)?.doubleValue)

            // ---------- 6. Publish to farzipedia.com (non-fatal) ----------
            update("publishing to farzipedia.com", 0.96)
            do {
                let url = try await ClaudeClient.uploadFolio(blog: blog, frames: frames, jobId: jobId)
                store.setPublicURL(id: jobId, url: url.absoluteString)
            } catch {
                warn("Couldn't publish to farzipedia.com (\(error.localizedDescription.prefix(120))). The post is still saved on this phone.")
            }

            update("done", 1)
            state = .done(jobId)
        } catch is CancellationError {
            // User left the screen.
        } catch {
            _ = try? await fp("restoreUi") as Bool
            state = .failed(ClaudeClient.friendlyError(error))
        }
    }

    /// Seek, grab, verify. Up to 3 attempts per frame; nudges ±1.5s on black frames.
    private func captureFrame(at t: Double) async throws -> Frame? {
        var lastErr = "unknown"
        for attempt in 0..<3 {
            try Task.checkCancellation()
            do {
                if (try? await fp("isAdShowing") as Bool) == true {
                    lastErr = "an ad was playing"
                    message = "waiting for the ad to finish…"
                    try await Task.sleep(nanoseconds: 2_000_000_000)
                    continue
                }
                let target = attempt == 0 ? t : max(0.5, t + (attempt == 1 ? 1.5 : -1.5))
                let b: SeekResult = try await fp("seekAndPrepare", [target])
                let (jpeg, brightness) = try await grab(b)
                if brightness < 12 && attempt < 2 {
                    lastErr = "frame came back nearly black"
                    continue
                }
                return Frame(timestamp: t, jpeg: jpeg)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastErr = error.localizedDescription
                try await Task.sleep(nanoseconds: 400_000_000)
            }
        }
        warn("Skipped frame at \(fmtTs(t)) — \(lastErr)")
        return nil
    }

    /// Prefer the exact canvas pixels; fall back to a snapshot of the on-screen video rect.
    private func grab(_ b: SeekResult) async throws -> (Data, Double) {
        if let b64 = b.canvasB64, let data = Data(base64Encoded: b64) {
            return (data, b.canvasBrightness ?? 255)
        }
        let cfg = WKSnapshotConfiguration()
        cfg.rect = CGRect(x: b.x, y: b.y, width: b.w, height: b.h)
        cfg.afterScreenUpdates = true
        let image: UIImage = try await withCheckedThrowingContinuation { cont in
            webView.takeSnapshot(with: cfg) { img, err in
                if let img { cont.resume(returning: img) }
                else { cont.resume(throwing: err ?? FPError("Snapshot failed.")) }
            }
        }
        guard let jpeg = image.jpegData(compressionQuality: 0.88) else { throw FPError("Couldn't encode frame.") }
        return (jpeg, image.averageBrightness)
    }

    // MARK: - Page bridge

    private struct Envelope<T: Decodable>: Decodable {
        let ok: Bool
        let value: T?
        let error: String?
    }

    /// Call window.__fp.call(name, args) in the page and decode its JSON envelope.
    private func fp<T: Decodable>(_ name: String, _ args: [Any] = []) async throws -> T {
        let raw: Any = try await withCheckedThrowingContinuation { cont in
            webView.callAsyncJavaScript(
                "if (!window.__fp) return null; return await window.__fp.call(name, args);",
                arguments: ["name": name, "args": args], in: nil, in: .page
            ) { result in
                switch result {
                case .success(let v): cont.resume(returning: v)
                case .failure(let e): cont.resume(throwing: e)
                }
            }
        }
        guard let s = raw as? String, let data = s.data(using: .utf8) else {
            throw FPError("The YouTube page isn't ready yet.")
        }
        let env = try JSONDecoder().decode(Envelope<T>.self, from: data)
        if env.ok, let v = env.value { return v }
        throw FPError(env.error ?? "Page call \(name) failed.")
    }

    /// Retry `body` until it returns non-nil or the deadline passes; rethrows the last error.
    private func poll<T>(seconds: Double, _ body: @MainActor () async throws -> T?) async throws -> T {
        let deadline = Date().addingTimeInterval(seconds)
        var lastError: Error?
        while Date() < deadline {
            try Task.checkCancellation()
            do {
                if let v = try await body() { return v }
            } catch {
                lastError = error
            }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        throw lastError ?? FPError("Timed out waiting for YouTube.")
    }

    private func update(_ msg: String, _ f: Double) {
        message = msg
        frac = f
    }

    private func warn(_ msg: String) {
        warnings = Array((warnings + [msg]).suffix(30))
    }
}

// MARK: - Page payloads

private struct PlayerInfo: Decodable {
    let videoId: String
    let title: String
    let channel: String
    let duration: Double
    let isLive: Bool
    let isPrivate: Bool
}

private struct TranscriptResult: Decodable {
    let snippets: [Snippet]
    let source: String
}

private struct Preflight: Decodable {
    let ok: Bool
    let reason: String?
}

private struct SeekResult: Decodable {
    let x: Double, y: Double, w: Double, h: Double
    let canvasB64: String?
    let canvasBrightness: Double?
    let canvasError: String?
}

private extension UIImage {
    /// Mean RGB brightness 0–255, sampled on a 16×16 downscale.
    var averageBrightness: Double {
        guard let cg = cgImage else { return 255 }
        let side = 16
        var px = [UInt8](repeating: 0, count: side * side * 4)
        guard let ctx = CGContext(data: &px, width: side, height: side, bitsPerComponent: 8,
                                  bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return 255 }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: side, height: side))
        var sum = 0
        for i in stride(from: 0, to: px.count, by: 4) { sum += Int(px[i]) + Int(px[i + 1]) + Int(px[i + 2]) }
        return Double(sum) / Double(side * side * 3)
    }
}
