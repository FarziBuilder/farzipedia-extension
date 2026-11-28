import Foundation

// All Claude requests go through FarziPedia's server-side proxy, which holds
// the Anthropic API key, and folios are published to the same server. Same
// backend and request shape as the Chrome extension (v0.5.5).
enum Config {
    /// Tried in order by ClaudeClient.base(); the first that answers the API
    /// directly wins. www.farzipedia.com isn't listed: it only redirects to
    /// the apex, and a POST through a 301 comes out as a GET.
    static let hosts = [
        URL(string: "https://farzipedia.com")!,
        URL(string: "https://farzipedia.onrender.com")!,  // Render's own address, the safety net
    ]
    /// Must be in the proxy's PROXY_MODELS (it serves claude-opus-4-8 for the extension
    /// and claude-opus-5-5 for this app). Opus 5.5 always thinks adaptively; effort sets how much.
    static let model = "claude-opus-5-5"
    static let effort = "medium"  // tested 2026-11-27: as good as "high" here, same speed, fewer tokens
    /// Thinking tokens count against max_tokens; the proxy allows up to 32000.
    static let maxTokens = 32000
    static let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
}

/// Error with a human-readable message, shown as-is in the UI.
struct FPError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct Snippet: Codable {
    let start: Double
    let duration: Double
    let text: String
}

struct Frame {
    let timestamp: Double
    let jpeg: Data
    var base64: String { jpeg.base64EncodedString() }
}

struct VideoMeta: Codable {
    let videoId: String
    let title: String
    let channel: String
    let duration: Double
    var url: String { "https://www.youtube.com/watch?v=\(videoId)" }
}

enum YouTubeLink {
    /// Pull the 11-char video id out of any common YouTube URL shape (or a bare id).
    static func videoId(from input: String) -> String? {
        let s = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.range(of: #"^[A-Za-z0-9_-]{11}$"#, options: .regularExpression) != nil { return s }
        let patterns = [
            #"[?&]v=([A-Za-z0-9_-]{11})"#,
            #"youtu\.be/([A-Za-z0-9_-]{11})"#,
            #"/(?:shorts|live|embed)/([A-Za-z0-9_-]{11})"#,
        ]
        for p in patterns {
            guard let re = try? NSRegularExpression(pattern: p),
                  let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)),
                  let r = Range(m.range(at: 1), in: s) else { continue }
            return String(s[r])
        }
        return nil
    }
}

func fmtTs(_ seconds: Double) -> String {
    let s = max(0, Int(seconds.rounded()))
    return "\(s / 60):" + String(format: "%02d", s % 60)
}
