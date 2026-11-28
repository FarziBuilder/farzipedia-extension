import Foundation
import UIKit
import UserNotifications

extension Notification.Name {
    /// Posted on the main thread when a codex has been written and saved. object: the codex id.
    static let fpCodexReady = Notification.Name("FPCodexReady")
    /// Posted on the main thread when writing failed for good. object: [id, message].
    static let fpCodexFailed = Notification.Name("FPCodexFailed")
    /// Posted when the user taps a "codex ready" notification. object: the codex id.
    static let fpOpenCodex = Notification.Name("FPOpenCodex")
}

/// The second half of a render: Claude writing the post (one to three minutes) and the
/// upload to farzipedia.com.
///
/// Both run as upload tasks on a background URLSession, so they carry on in iOS's transfer
/// service after the user leaves FarziPedia. iOS relaunches the app in the background when
/// a task finishes; the codex is saved then and a notification says it's ready. The first
/// half, capturing frames, needs the video on screen and stays in RenderJob.
///
/// Each job in flight lives in Documents/pending/<id>/: job.json, request.json, frames/.
final class BackgroundWriter: NSObject, URLSessionDataDelegate {
    static let shared = BackgroundWriter()
    static let sessionID = "com.farzipedia.FarziPedia.writer"
    /// Writing attempts per post, counting the first. Retries cover transient proxy errors
    /// and placeholder replies.
    private static let maxAttempts = 3

    struct Job: Codable {
        enum Phase: String, Codable { case writing, publishing }
        var id: String
        var meta: VideoMeta
        var frameTimes: [Double]
        var plannedFrames: Int
        var host: String
        var attempts = 1
        var phase = Phase.writing
        /// Seconds from the start of the render to each stage, saved in the post's meta.
        var timings: [String: Double]?
        /// When the post was handed over for writing, in seconds since 1970.
        var enqueuedAt: Double?
        /// Set after a 429 or 529: fast mode's own limit or capacity ran out, so retry at standard speed.
        var standardSpeed: Bool?
    }

    /// Set by AppDelegate when iOS relaunches the app for this session's events.
    var backgroundCompletion: (() -> Void)?

    private let root: URL = {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("pending", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()
    private var buffers: [Int: Data] = [:]
    private let lock = NSLock()

    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.background(withIdentifier: Self.sessionID)
        cfg.isDiscretionary = false
        cfg.sessionSendsLaunchEvents = true
        // The proxy only answers once the whole post is written (its own cap is 600 s).
        cfg.timeoutIntervalForRequest = 660
        cfg.timeoutIntervalForResource = 60 * 60
        return URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
    }()

    /// Creating the session hooks this run up to tasks started earlier, so their
    /// completions are delivered. Called at launch and on background relaunch.
    func reconnect() { _ = session }

    /// Jobs still in flight, oldest first.
    func pendingJobs() -> [Job] {
        let dirs = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return dirs.compactMap { load($0.lastPathComponent) }.sorted { $0.id < $1.id }
    }

    // MARK: - Start

    /// Hand a captured render to the background session. Returns once the request is queued.
    @MainActor
    func enqueue(id: String, meta: VideoMeta, frames: [Frame], transcript: [Snippet], plannedFrames: Int,
                 timings: [String: Double]) async throws {
        let host = await ClaudeClient.base()
        let framesDir = dir(id).appendingPathComponent("frames", isDirectory: true)
        try FileManager.default.createDirectory(at: framesDir, withIntermediateDirectories: true)
        for (i, f) in frames.enumerated() {
            try f.jpeg.write(to: framesDir.appendingPathComponent("\(i).jpg"))
        }
        try ClaudeClient.requestData(transcript: transcript, frames: frames, meta: meta)
            .write(to: dir(id).appendingPathComponent("request.json"))
        var job = Job(id: id, meta: meta, frameTimes: frames.map(\.timestamp),
                      plannedFrames: plannedFrames, host: host.absoluteString)
        job.timings = timings
        job.enqueuedAt = Date().timeIntervalSince1970
        try save(job)
        startWriting(job)
        CodexStore.shared.refreshPending()
    }

    private func startWriting(_ job: Job, delay: TimeInterval = 0) {
        var file = dir(job.id).appendingPathComponent("request.json")
        if job.standardSpeed == true, let standard = standardSpeedRequest(job) { file = standard }
        send("write", job: job, path: "v1/proxy/messages", file: file,
             headers: ["anthropic-version": "2023-06-01", "content-type": "application/json",
                       "anthropic-beta": "server-side-fallback-2026-07-01"], delay: delay)
    }

    /// request.json without `"speed": "fast"`. Edited as text, not re-serialized, so the
    /// schema's key order survives (see ClaudeClient.blogSchemaJSON).
    private func standardSpeedRequest(_ job: Job) -> URL? {
        let out = dir(job.id).appendingPathComponent("request-standard.json")
        if FileManager.default.fileExists(atPath: out.path) { return out }
        guard let data = try? Data(contentsOf: dir(job.id).appendingPathComponent("request.json")),
              var json = String(data: data, encoding: .utf8) else { return nil }
        for pattern in [#""speed":"fast","#, #","speed":"fast""#] where json.contains(pattern) {
            json = json.replacingOccurrences(of: pattern, with: "")
            break
        }
        guard !json.contains(#""speed":"fast""#), (try? Data(json.utf8).write(to: out)) != nil else { return nil }
        return out
    }

    private func startPublishing(_ job: Job, blog: [String: Any], frames: [Frame]) {
        let file = dir(job.id).appendingPathComponent("folio.json")
        guard let data = try? JSONSerialization.data(withJSONObject: ClaudeClient.folioBody(blog: blog, frames: frames, jobId: job.id)),
              (try? data.write(to: file)) != nil else {
            remove(job.id)  // Publishing is best-effort: the codex is already on the phone.
            return
        }
        send("publish", job: job, path: "v1/folios", file: file, headers: ["content-type": "application/json"], delay: 0)
    }

    private func send(_ kind: String, job: Job, path: String, file: URL, headers: [String: String], delay: TimeInterval) {
        guard let host = URL(string: job.host) else { return }
        var req = URLRequest(url: host.appendingPathComponent(path))
        req.httpMethod = "POST"
        for (field, value) in headers { req.setValue(value, forHTTPHeaderField: field) }
        if inProcess.contains(job.id) {
            sendInProcess(kind, id: job.id, request: req, file: file, delay: delay)
            return
        }
        let task = session.uploadTask(with: req, fromFile: file)
        task.taskDescription = "\(kind):\(job.id)"
        if delay > 0 { task.earliestBeginDate = Date().addingTimeInterval(delay) }
        task.resume()
    }

    // MARK: - Fallback when the background transfer service is unavailable

    /// Jobs being sent from the app's own process instead (see isServiceFailure).
    private var inProcess: Set<String> = []

    private static let inProcessSession: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 660
        cfg.timeoutIntervalForResource = 900
        return URLSession(configuration: cfg)
    }()

    /// The app can lose its connection to iOS's background transfer service. It happens
    /// in the Simulator, especially after a reinstall, and tasks then fail at once with
    /// NSURLErrorUnknown ("remote session is unavailable"). Rather than failing the
    /// render, send the request from the app itself. It runs while the app is open,
    /// plus the ~30 s iOS grants once it leaves.
    private static func isServiceFailure(_ error: Error?) -> Bool {
        guard let e = error as NSError? else { return false }
        return (e.domain == NSURLErrorDomain && e.code == NSURLErrorUnknown)
            || (e.domain == NSCocoaErrorDomain && e.code == 4097)
    }

    private func sendInProcess(_ kind: String, id: String, request: URLRequest, file: URL, delay: TimeInterval) {
        Task { @MainActor in
            let grace = UIApplication.shared.beginBackgroundTask(withName: "FarziPedia \(kind)")
            defer { UIApplication.shared.endBackgroundTask(grace) }
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            var data = Data(), status = 0
            var failure: Error?
            do {
                let (body, response) = try await Self.inProcessSession.upload(for: request, fromFile: file)
                data = body
                status = (response as? HTTPURLResponse)?.statusCode ?? 0
            } catch {
                failure = error
            }
            if kind == "write" {
                finishWriting(id: id, status: status, data: data, error: failure)
            } else {
                finishPublishing(id: id, status: status, data: data, error: failure)
            }
        }
    }

    // MARK: - URLSession delegate (called on the session's queue)

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        buffers[dataTask.taskIdentifier, default: Data()].append(data)
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let data = buffers.removeValue(forKey: task.taskIdentifier) ?? Data()
        lock.unlock()
        let status = (task.response as? HTTPURLResponse)?.statusCode ?? 0
        guard let desc = task.taskDescription, let colon = desc.firstIndex(of: ":") else { return }
        let kind = String(desc[..<colon])
        let id = String(desc[desc.index(after: colon)...])
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                if kind == "write" {
                    self.finishWriting(id: id, status: status, data: data, error: error)
                } else {
                    self.finishPublishing(id: id, status: status, data: data, error: error)
                }
            }
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        // Queued after the completion handlers above, so their work is done first.
        DispatchQueue.main.async {
            self.backgroundCompletion?()
            self.backgroundCompletion = nil
        }
    }

    // MARK: - Completion (main thread)

    @MainActor
    private func finishWriting(id: String, status: Int, data: Data, error: Error?) {
        guard var job = load(id), job.phase == .writing else { return }
        if Self.isServiceFailure(error), !inProcess.contains(id) {
            inProcess.insert(id)
            startWriting(job)
            return
        }
        do {
            if let error { throw error }
            var blog = try ClaudeClient.parseBlog(data: data, status: status)
            let frames = loadFrames(job)
            var timings = job.timings ?? [:]
            if let t = job.enqueuedAt { timings["writing"] = ((Date().timeIntervalSince1970 - t) * 10).rounded() / 10 }
            timings["attempts"] = Double(job.attempts)
            print("[FarziPedia] timings \(timings) generator \(blog["generator"] ?? "")")
            blog["meta"] = [
                "videoId": job.meta.videoId,
                "url": job.meta.url,
                "title": job.meta.title,
                "channel": job.meta.channel,
                "durationSeconds": job.meta.duration,
                "nFrames": frames.count,
                "nFramesPlanned": job.plannedFrames,
                "generatedAt": ISO8601DateFormatter().string(from: Date()),
                "timings": timings,
            ] as [String: Any]
            try CodexStore.shared.save(id: id, blog: blog, frames: frames, meta: job.meta,
                                       heroTimestamp: (blog["hero_timestamp"] as? NSNumber)?.doubleValue)
            job.phase = .publishing
            try? save(job)
            startPublishing(job, blog: blog, frames: frames)
            CodexStore.shared.refreshPending()
            NotificationCenter.default.post(name: .fpCodexReady, object: id)
            Self.notify(title: "Thy codex is ready", body: blog["title"] as? String ?? job.meta.title, codex: id)
        } catch {
            if let e = error as? ClaudeAPIError, [429, 529].contains(e.status), job.standardSpeed != true {
                // Fast mode's own rate limit (429) or capacity (529) ran out. Rather than wait
                // for it, write at standard speed right away, as Anthropic's fast mode docs suggest.
                job.standardSpeed = true
                job.attempts += 1
                try? save(job)
                startWriting(job)
                return
            }
            if ClaudeClient.isTransient(error) && job.attempts < Self.maxAttempts {
                job.attempts += 1
                try? save(job)
                startWriting(job, delay: 5 * Double(job.attempts))
                return
            }
            remove(id)
            CodexStore.shared.refreshPending()
            let message = ClaudeClient.friendlyError(error)
            NotificationCenter.default.post(name: .fpCodexFailed, object: [id, message])
            Self.notify(title: "The scribe stumbled", body: "\(job.meta.title): \(message)", codex: nil)
        }
    }

    @MainActor
    private func finishPublishing(id: String, status: Int, data: Data, error: Error?) {
        guard let job = load(id) else { return }
        if Self.isServiceFailure(error), !inProcess.contains(id) {
            inProcess.insert(id)
            send("publish", job: job, path: "v1/folios", file: dir(id).appendingPathComponent("folio.json"),
                 headers: ["content-type": "application/json"], delay: 0)
            return
        }
        if error == nil, (200..<300).contains(status),
           let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            let path = json["url"] as? String ?? ""
            let url = path.hasPrefix("http") ? path : job.host.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + path
            CodexStore.shared.setPublicURL(id: id, url: url)
        }
        // Publishing is best-effort: either way the codex is on the phone, so the job is done.
        inProcess.remove(id)
        remove(id)
        CodexStore.shared.refreshPending()
    }

    /// A banner for when the app isn't on screen. While it is, the render screen already shows the result.
    @MainActor
    static func notify(title: String, body: String, codex: String?) {
        guard UIApplication.shared.applicationState != .active else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        if let codex { content.userInfo = ["codex": codex] }
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    // MARK: - Storage

    private func dir(_ id: String) -> URL { root.appendingPathComponent(id, isDirectory: true) }

    private func save(_ job: Job) throws {
        try FileManager.default.createDirectory(at: dir(job.id), withIntermediateDirectories: true)
        try JSONEncoder().encode(job).write(to: dir(job.id).appendingPathComponent("job.json"), options: .atomic)
    }

    private func load(_ id: String) -> Job? {
        guard let data = try? Data(contentsOf: dir(id).appendingPathComponent("job.json")) else { return nil }
        return try? JSONDecoder().decode(Job.self, from: data)
    }

    private func loadFrames(_ job: Job) -> [Frame] {
        job.frameTimes.enumerated().compactMap { i, t in
            guard let jpeg = try? Data(contentsOf: dir(job.id).appendingPathComponent("frames/\(i).jpg")) else { return nil }
            return Frame(timestamp: t, jpeg: jpeg)
        }
    }

    private func remove(_ id: String) {
        try? FileManager.default.removeItem(at: dir(id))
    }
}
