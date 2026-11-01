import Foundation

// All Claude requests go through farzi.me's server-side proxy, which holds the
// Anthropic API key. Same backend the Chrome extension uses.
//
// Point at the canonical host (www.farzi.me) to skip the apex→www redirect.
enum Config {
    static let baseURL = URL(string: "https://www.farzi.me")!
    static let model = "claude-sonnet-4-5"
    static let maxTokens = 8000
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
