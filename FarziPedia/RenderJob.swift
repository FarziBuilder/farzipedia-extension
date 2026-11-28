import Foundation
import UIKit
import UserNotifications
import WebKit

/// The URL → codex pipeline. Port of runJob() in the extension's service worker,
/// with an in-app WKWebView standing in for the Chrome tab.
///
/// Capture runs here and needs the web view on screen: when the canvas grab is
/// blocked, frames come from a snapshot of the visible page. If the user leaves
/// mid-capture it pauses and picks up again on return. Writing and publishing
/// then go to BackgroundWriter, which finishes even with the app closed.
@MainActor
final class RenderJob: ObservableObject {
    enum State: Equatable {
        case running
        /// Frames captured; the post is being written in the background.
        case writing(String)
        case done(String)
        case failed(String)
    }

    /// Mobile Safari's user agent, for the render web view and the YouTube sign-in sheet.
    static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1"

    @Published var state: State = .running
    @Published var message = "starting…"
    @Published var frac: Double = 0
    @Published var warnings: [String] = []
    @Published var meta: VideoMeta?
    @Published var startedAt = Date()
    /// Cool facts from the video, revealed as capture passes their moment.
    @Published var facts: [VideoFact] = []
    /// How far through the video capture has got; facts up to here are shown.
    @Published var factsUntil: Double = 0
    var visibleFacts: [VideoFact] { facts.filter { $0.timestamp <= factsUntil } }
    private var factsTask: Task<Void, Never>?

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
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 219), configuration: cfg)
        webView.customUserAgent = Self.userAgent
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.scrollView.isScrollEnabled = false

        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .fpCodexReady, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, case .writing(let id) = self.state, id == note.object as? String else { return }
                self.update("done", 1)
                self.state = .done(id)
            }
        })
        observers.append(center.addObserver(forName: .fpCodexFailed, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, case .writing(let id) = self.state,
                      let info = note.object as? [String], info.first == id else { return }
                self.state = .failed(info.last ?? "The post couldn't be written.")
            }
        })
        observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.state == .running, self.task != nil else { return }
                BackgroundWriter.notify(
                    title: "FarziPedia is waiting for thee",
                    body: "It needs the video on screen for about a minute to capture its finest moments. Return, and the scribe will write the rest even if thou leavest again.",
                    codex: nil)
            }
        })
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

    func start(input: String, store: CodexStore) {
        task?.cancel()
        state = .running
        message = "starting…"
        frac = 0
        warnings = []
        facts = []
        factsUntil = 0
        stageTimes = [:]
        startedAt = Date()
        guard let videoId = YouTubeLink.videoId(from: input) else {
            state = .failed("FarziPedia can't read that link yet.")
            return
        }
        UIApplication.shared.isIdleTimerDisabled = true
        task = Task { [weak self] in
            // For "thy codex is ready" when the post finishes after the user has left.
            // Asked (first render only) before the video loads, so the system alert
            // can't interrupt the player: in testing, a transcript attempt made while
            // it was up failed.
            _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
            self?.startedAt = Date()
            await self?.run(videoId: videoId, store: store)
            UIApplication.shared.isIdleTimerDisabled = false
            self?.task = nil
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        factsTask?.cancel()
        webView.stopLoading()
        UIApplication.shared.isIdleTimerDisabled = false
    }

    // MARK: - Pipeline

    private func run(videoId: String, store: CodexStore) async {
        do {
            // ---------- 1. Open the video + read player data ----------
            update("opening the video", 0.03)
            let info = try await openVideo(videoId)
            mark("opened")
            if info.isLive { throw FPError("FarziPedia doesn't support livestreams yet — try a finished video.") }
            if info.isPrivate { throw FPError("This video is private.") }
            let meta = VideoMeta(videoId: info.videoId, title: info.title, channel: info.channel, duration: info.duration)
            self.meta = meta
            if meta.duration < 30 { throw FPError("Video is too short (under 30s) to be worth blogging.") }

            // ---------- 2. Transcript ----------
            expectedDuration = meta.duration
            let tr = try await fetchTranscript(videoId)
            mark("transcript")
            print("[FarziPedia] transcript via \(tr.source): \(tr.snippets.count) snippets")
            if tr.snippets.count < 8 {
                throw FPError("This video's caption track has too few snippets to write from. Try a different video.")
            }
            // Notanda: fetched alongside capture; if it fails, the screen simply shows none.
            factsTask?.cancel()
            factsTask = Task { [weak self] in
                if let found = try? await FactsClient.facts(transcript: tr.snippets, meta: meta) {
                    self?.facts = found
                }
            }

            // ---------- 3. Plan timestamps ----------
            update("planning capture moments", 0.14)
            // 8-12 frames: a picture for nearly every section. Each frame costs a seek
            // (several seconds) and about 1,200 input tokens, so not more than that.
            let maxFrames = min(12, max(8, Int((meta.duration / 60 * 1.2).rounded())))
            let timestamps = Planner.planTimestamps(tr.snippets, duration: meta.duration, maxTotal: maxFrames)
            if timestamps.isEmpty { throw FPError("Timestamp planner returned no timestamps.") }

            // ---------- 4. Pre-flight + capture loop ----------
            try await waitForAd()
            update("checking video player", 0.16)
            let pre: Preflight = try await poll(seconds: 30) {
                let p: Preflight = try await self.fp("preflight")
                if !p.ok { self.message = p.reason ?? "waiting for the player" }
                return p.ok ? p : nil
            }
            _ = pre

            var frames: [Frame] = []
            let captureStart = Date()
            adWaitTotal = 0
            for (i, t) in timestamps.enumerated() {
                try Task.checkCancellation()
                try await waitUntilOnScreen()
                update("capturing frame \(i + 1)/\(timestamps.count) (\(fmtTs(t)))", 0.16 + 0.55 * Double(i + 1) / Double(timestamps.count))
                factsUntil = t
                let frameStart = Date()
                if let f = try await captureFrame(at: t) {
                    frames.append(f)
                }
                print("[FarziPedia] frame \(i + 1)/\(timestamps.count) at \(fmtTs(t)): \(String(format: "%.1f", Date().timeIntervalSince(frameStart)))s")
            }
            stageTimes["adWait"] = (adWaitTotal * 10).rounded() / 10
            print("[FarziPedia] captured \(frames.count) frames in \(String(format: "%.1f", Date().timeIntervalSince(captureStart)))s, ads \(String(format: "%.1f", adWaitTotal))s")
            _ = try? await fp("restoreUi") as Bool
            factsUntil = .infinity
            mark("captured")

            if frames.isEmpty {
                throw FPError("No frames could be captured. Keep the app open and the video visible, then try again.")
            }
            if Double(frames.count) < Double(timestamps.count) * 0.4 {
                warn("Only \(frames.count)/\(timestamps.count) frames captured cleanly — the post may be sparse.")
            }
            webView.stopLoading()

            // ---------- 5. Writing + publishing, in the background ----------
            // BackgroundWriter keeps going if the user leaves; RenderView follows
            // along through the .fpCodexReady / .fpCodexFailed notifications.
            update("handing the frames to the scribe", 0.78)
            let jobId = "ios-\(Int(Date().timeIntervalSince1970 * 1000))-\(UUID().uuidString.prefix(6).lowercased())"
            try await BackgroundWriter.shared.enqueue(id: jobId, meta: meta, frames: frames,
                                                      transcript: tr.snippets, plannedFrames: timestamps.count,
                                                      timings: stageTimes)
            update("the scribe writeth thy codex (\(frames.count) frames)", 0.85)
            state = .writing(jobId)
        } catch is CancellationError {
            // User left the screen.
        } catch {
            _ = try? await fp("restoreUi") as Bool
            state = .failed(ClaudeClient.friendlyError(error))
        }
    }

    /// Load the watch page and wait for its player data.
    private func openVideo(_ videoId: String) async throws -> PlayerInfo {
        // Drop the bridge of any page already loaded, so the poll below can't read
        // the old page before the new one replaces it.
        _ = try? await webView.callAsyncJavaScript("window.__fp = undefined; return true;", contentWorld: .page)
        webView.load(URLRequest(url: URL(string: "https://m.youtube.com/watch?v=\(videoId)")!))
        update("reading video info", 0.06)
        return try await poll(seconds: 45) {
            let p: PlayerInfo = try await self.fp("readPlayerData")
            return p.videoId == videoId ? p : nil
        }
    }

    /// The mobile player now and then sits on its captions and never requests them.
    /// A fresh page load usually wakes it, so try twice before giving up.
    private func fetchTranscript(_ videoId: String) async throws -> TranscriptResult {
        try await waitForAd()
        update("fetching transcript", 0.10)
        do {
            return try await fp("fetchTranscript")
        } catch {
            try Task.checkCancellation()
            print("[FarziPedia] transcript, first try: \(error.localizedDescription)")
            _ = try await openVideo(videoId)
            try await waitForAd()
            update("fetching transcript (second try)", 0.10)
            return try await fp("fetchTranscript")
        }
    }

    /// Seek, grab, verify. Up to 3 attempts per frame; nudges ±1.5s on black frames.
    private func captureFrame(at t: Double) async throws -> Frame? {
        var lastErr = "unknown"
        for attempt in 0..<3 {
            try Task.checkCancellation()
            do {
                // Seeks can start a mid-roll ad; wait it out rather than grab ad frames.
                try await waitForAd()
                let target = attempt == 0 ? t : max(0.5, t + (attempt == 1 ? 1.5 : -1.5))
                let b: SeekResult = try await fp("seekAndPrepare", [target])
                print("[FarziPedia]   seek \(Int(b.seekMs ?? -1)) ms\(b.nudged == true ? ", nudged" : "")")
                let (jpeg, brightness) = try await grab(b)
                if brightness < 12 && attempt < 2 {
                    lastErr = "frame came back nearly black"
                    print("[FarziPedia]   attempt \(attempt + 1) at \(fmtTs(target)): \(lastErr)")
                    continue
                }
                return Frame(timestamp: t, jpeg: jpeg)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastErr = error.localizedDescription
                print("[FarziPedia]   attempt \(attempt + 1): \(lastErr)")
                // A stuck player never fires 'seeked'; restart its media before retrying.
                if lastErr.contains("timed out") { _ = try? await fp("wake") as Bool }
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
        guard let jpeg = image.jpegData(compressionQuality: 0.82) else { throw FPError("Couldn't encode frame.") }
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

    /// The real video's length, once known: lets the page tell an ad (a different
    /// duration in the same <video> element) from the video itself.
    private var expectedDuration: Double = 0

    /// Wait while an ad holds the player, up to 3 minutes, without using up a frame's
    /// attempts. The user can tap Skip in the video to move on sooner.
    private func waitForAd() async throws {
        guard (try? await fp("isAdShowing", [expectedDuration]) as Bool) == true else { return }
        let resume = message
        let start = Date()
        while (try? await fp("isAdShowing", [expectedDuration]) as Bool) == true {
            try Task.checkCancellation()
            try await waitUntilOnScreen()
            if Date().timeIntervalSince(start) > 180 { throw FPError("An ad kept playing for 3 minutes. Try the video again.") }
            message = YouTubeAccount.shared.signedIn
                ? "an ad is playing: tap Skip in the video if it appears"
                : "an ad is playing: tap Skip in the video, or sign in to YouTube Premium on the home screen to skip ads"
            try await Task.sleep(nanoseconds: 1_000_000_000)
        }
        // Let the player settle back onto the video before seeking.
        try await Task.sleep(nanoseconds: 800_000_000)
        message = resume
        adWaitTotal += Date().timeIntervalSince(start)
    }

    /// Seconds spent waiting out ads during capture, kept apart from capture's own time.
    private var adWaitTotal: TimeInterval = 0

    /// Capture needs the page on screen. While the app is in the background, wait here:
    /// iOS suspends the app soon after, and the loop resumes when the user comes back.
    /// (An alert or Control Center only makes the app inactive; capture carries on.)
    private func waitUntilOnScreen() async throws {
        guard UIApplication.shared.applicationState == .background else { return }
        let resume = message
        message = "paused: return to FarziPedia to keep capturing"
        while UIApplication.shared.applicationState == .background {
            try Task.checkCancellation()
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        // iOS suspended the page's media while we were away; seeks hang until it plays again.
        message = "waking the video player"
        try await Task.sleep(nanoseconds: 700_000_000)
        _ = try? await fp("wake") as Bool
        message = resume
    }

    /// Retry `body` until it returns non-nil or the deadline passes; rethrows the last error.
    /// Time spent in the background doesn't count against the deadline.
    private func poll<T>(seconds: Double, _ body: @MainActor () async throws -> T?) async throws -> T {
        var deadline = Date().addingTimeInterval(seconds)
        var lastError: Error?
        while Date() < deadline {
            try Task.checkCancellation()
            if UIApplication.shared.applicationState == .background {
                let paused = Date()
                try await waitUntilOnScreen()
                deadline += Date().timeIntervalSince(paused)
            }
            do {
                if let v = try await body() { return v }
            } catch {
                lastError = error
            }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        throw lastError ?? FPError("Timed out waiting for YouTube.")
    }

    /// Seconds from the start of the render to each stage; saved with the post.
    private var stageTimes: [String: Double] = [:]

    private func mark(_ stage: String) {
        let t = (Date().timeIntervalSince(startedAt) * 10).rounded() / 10
        stageTimes[stage] = t
        print("[FarziPedia] \(stage) at \(t)s")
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
    let seekMs: Double?
    let nudged: Bool?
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
