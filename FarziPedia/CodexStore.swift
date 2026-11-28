import Foundation
import UIKit

struct CodexSummary: Codable, Identifiable, Hashable {
    let id: String
    var title: String
    var subtitle: String
    var channel: String
    var videoURL: String
    var createdAt: Date
    var publicURL: String?
}

struct PendingCodex: Identifiable, Hashable {
    let id: String
    let title: String
    let channel: String
}

/// Local library of rendered codices.
///
/// Each codex is saved as Documents/codices/<id>.json in the same shape the
/// extension keeps in chrome.storage — {blog, frames: {"<sec>": b64}, ts} —
/// so result.js renders it unchanged. A small index.json + <id>.jpg thumbnail
/// keep the library list fast without decoding every frame.
@MainActor
final class CodexStore: ObservableObject {
    /// One store for the views and for BackgroundWriter, which saves codices that finish
    /// while the app is in the background.
    static let shared = CodexStore()

    @Published private(set) var summaries: [CodexSummary] = []
    /// Renders whose post is still being written in the background, shown atop the library.
    @Published private(set) var pending: [PendingCodex] = []

    private let dir: URL
    private var indexURL: URL { dir.appendingPathComponent("index.json") }

    private init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        dir = docs.appendingPathComponent("codices", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: indexURL) {
            let dec = JSONDecoder()
            dec.dateDecodingStrategy = .iso8601
            summaries = (try? dec.decode([CodexSummary].self, from: data)) ?? []
        }
        refreshPending()
    }

    func refreshPending() {
        pending = BackgroundWriter.shared.pendingJobs()
            .filter { $0.phase == .writing && summary($0.id) == nil }
            .map { PendingCodex(id: $0.id, title: $0.meta.title, channel: $0.meta.channel) }
    }

    func save(id: String, blog: [String: Any], frames: [Frame], meta: VideoMeta, heroTimestamp: Double?) throws {
        var frameMap: [String: String] = [:]
        for f in frames { frameMap[String(Int(f.timestamp.rounded()))] = f.base64 }
        let job: [String: Any] = ["blog": blog, "frames": frameMap, "ts": Date().timeIntervalSince1970 * 1000]
        try JSONSerialization.data(withJSONObject: job).write(to: jsonURL(id), options: .atomic)

        let hero = heroTimestamp.flatMap { t in frames.min { abs($0.timestamp - t) < abs($1.timestamp - t) } } ?? frames.first
        if let hero, let img = UIImage(data: hero.jpeg) {
            let thumb = img.preparingThumbnail(of: CGSize(width: 320, height: 180)) ?? img
            try? thumb.jpegData(compressionQuality: 0.8)?.write(to: thumbURL(id), options: .atomic)
        }

        let summary = CodexSummary(
            id: id,
            title: blog["title"] as? String ?? meta.title,
            subtitle: blog["subtitle"] as? String ?? "",
            channel: meta.channel,
            videoURL: meta.url,
            createdAt: Date(),
            publicURL: (blog["meta"] as? [String: Any])?["publicUrl"] as? String
        )
        summaries.removeAll { $0.id == id }
        summaries.insert(summary, at: 0)
        writeIndex()
    }

    func setPublicURL(id: String, url: String) {
        guard let i = summaries.firstIndex(where: { $0.id == id }) else { return }
        summaries[i].publicURL = url
        writeIndex()
        // Also stamp it into the stored blog so the codex page can show it.
        if let data = try? Data(contentsOf: jsonURL(id)),
           var job = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           var blog = job["blog"] as? [String: Any] {
            var meta = blog["meta"] as? [String: Any] ?? [:]
            meta["publicUrl"] = url
            blog["meta"] = meta
            job["blog"] = blog
            try? JSONSerialization.data(withJSONObject: job).write(to: jsonURL(id), options: .atomic)
        }
    }

    func delete(_ id: String) {
        try? FileManager.default.removeItem(at: jsonURL(id))
        try? FileManager.default.removeItem(at: thumbURL(id))
        summaries.removeAll { $0.id == id }
        writeIndex()
    }

    func summary(_ id: String) -> CodexSummary? { summaries.first { $0.id == id } }

    func jobJSON(_ id: String) -> String? {
        guard let data = try? Data(contentsOf: jsonURL(id)) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func thumbnail(_ id: String) -> UIImage? { UIImage(contentsOfFile: thumbURL(id).path) }

    private func jsonURL(_ id: String) -> URL { dir.appendingPathComponent("\(id).json") }
    private func thumbURL(_ id: String) -> URL { dir.appendingPathComponent("\(id).jpg") }

    private func writeIndex() {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        try? enc.encode(summaries).write(to: indexURL, options: .atomic)
    }
}
