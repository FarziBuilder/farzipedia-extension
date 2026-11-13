import Foundation

// Call Claude vision via FarziPedia's proxy, and publish folios to farzipedia.com.
// Port of the extension's lib/analyzer.js (v0.5.5) — same prompt, schema and payloads.
enum ClaudeClient {
    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        // Heavy vision requests can take 4-5 minutes; the proxy itself allows 600s.
        cfg.timeoutIntervalForRequest = 620
        cfg.timeoutIntervalForResource = 900
        return URLSession(configuration: cfg)
    }()

    static let system = #"""
You are an expert essayist and teacher. You turn YouTube videos into
original, beautifully written blog posts about the TOPIC the video teaches.

You receive a video as: (1) a timestamped transcript and (2) screenshots sampled
at specific timestamps. Study them deeply, work out what is actually being
taught — the core ideas, the intuitions, the connections between them — and then
write the post a thoughtful human expert would write about that topic.

What a great post looks like:
- It is written entirely in your own prose. It reads like a polished essay or a
  high-quality technical blog, never like captions or a lecture transcript.
- It is organized by IDEAS, not by video chronology. Reorder, merge, and
  restructure the material so each section develops one idea cleanly.
- It explains: define terms the first time they appear, give the intuition
  behind each claim, and spell out why each step or fact matters.
- It cuts everything that only makes sense as speech: filler, verbal asides,
  channel housekeeping ("like and subscribe"), sponsor reads, "as I said
  earlier", and repeated points.

Hard constraints:
- NEVER copy or lightly reword transcript sentences into body text. If a
  sentence in your draft could be matched back to a transcript line, rewrite it
  from scratch. The ONLY place the speaker's own words may appear is a "quote"
  block, used sparingly (at most one per section) for a genuinely striking line.
- Stay faithful to the video: every claim, number, and attribution must be
  supported by the transcript or visible in the screenshots. You may add brief
  standard background to make an explanation land, but never invent facts the
  video doesn't support.
- Every image you reference must be one of the provided screenshot timestamps.
  Pick the timestamp that best matches what the surrounding text explains. If
  two adjacent screenshots show the same thing, pick the clearer one and skip
  the duplicate. Ignore black frames, transitions, and unhelpful shots.
- Transcribe any equations, code, or important on-screen text into the body so
  the post stands alone without the images.

Output a single JSON object with this shape:

{
  "title": "string (compelling, under 80 chars)",
  "subtitle": "string (one sentence, sets the stage)",
  "hero_timestamp": number (seconds; one of the provided screenshots),
  "estimated_read_minutes": number,
  "sections": [
    {
      "heading": "string (H2 section title)",
      "blocks": [
        {"type": "paragraph", "text": "..."},
        {"type": "image", "timestamp": number, "caption": "string (1 short line, original wording)"},
        {"type": "callout", "kind": "key|warning|aside", "text": "..."},
        {"type": "code", "language": "string", "text": "..."},
        {"type": "quote", "text": "...", "timestamp": number}
      ]
    }
  ],
  "key_takeaways": ["bullet 1", "bullet 2", ...]
}

Aim for 5-12 sections. Use images liberally — at least one image per section
when relevant material was on screen. Captions describe what's actually shown
(original phrasing, not a transcript quote).
"""#

    // Enforced response schema — the same shape result.js renders.
    static let blogSchema: [String: Any] = {
        func object(_ required: [String], _ properties: [String: Any]) -> [String: Any] {
            ["type": "object", "additionalProperties": false, "required": required, "properties": properties]
        }
        func block(_ kind: String, _ fields: [String: Any]) -> [String: Any] {
            object(["type"] + fields.keys.sorted(), fields.merging(["type": ["const": kind]]) { a, _ in a })
        }
        let str: [String: Any] = ["type": "string"]
        let num: [String: Any] = ["type": "number"]
        let calloutKind: [String: Any] = ["type": "string", "enum": ["key", "warning", "aside"]]
        let blocks: [[String: Any]] = [
            block("paragraph", ["text": str]),
            block("image", ["timestamp": num, "caption": str]),
            block("callout", ["kind": calloutKind, "text": str]),
            block("code", ["language": str, "text": str]),
            block("quote", ["text": str, "timestamp": num]),
        ]
        let section = object(["heading", "blocks"], [
            "heading": str,
            "blocks": ["type": "array", "items": ["anyOf": blocks]] as [String: Any],
        ])
        return object(["title", "subtitle", "hero_timestamp", "estimated_read_minutes", "sections", "key_takeaways"], [
            "title": str,
            "subtitle": str,
            "hero_timestamp": num,
            "estimated_read_minutes": num,
            "sections": ["type": "array", "items": section] as [String: Any],
            "key_takeaways": ["type": "array", "items": str] as [String: Any],
        ])
    }()

    // MARK: - Host

    @MainActor private static var resolvedBase: URL?

    /// Port of resolveFarziBase(): the first host whose API answers 200 directly
    /// (a redirect doesn't count), cached once one answers.
    @MainActor static func base() async -> URL {
        #if DEBUG
        // Local testing: xcrun simctl spawn booted defaults write com.farzipedia.FarziPedia FPBaseURL http://127.0.0.1:8000
        if let s = UserDefaults.standard.string(forKey: "FPBaseURL"), let u = URL(string: s) { return u }
        #endif
        if let resolvedBase { return resolvedBase }
        for host in Config.hosts {
            var req = URLRequest(url: host.appendingPathComponent("v1/repos"))
            req.timeoutInterval = 6
            if let (_, resp) = try? await session.data(for: req, delegate: NoRedirects()),
               (resp as? HTTPURLResponse)?.statusCode == 200 {
                resolvedBase = host
                return host
            }
        }
        // Nothing answered cleanly — let the real request surface the error,
        // and probe again next time.
        return Config.hosts[Config.hosts.count - 1]
    }

    // MARK: - Claude

    static func generateBlog(transcript: [Snippet], frames: [Frame], meta: VideoMeta) async throws -> [String: Any] {
        var content: [[String: Any]] = []
        for f in frames {
            content.append([
                "type": "image",
                "source": ["type": "base64", "media_type": "image/jpeg", "data": f.base64],
            ])
            content.append(["type": "text", "text": "^^ screenshot at \(String(format: "%.1f", f.timestamp))s (\(fmtTs(f.timestamp)))"])
        }

        let transcriptText = transcript
            .map { "[\(String(format: "%.2f", $0.start))s] \($0.text)" }
            .joined(separator: "\n")

        content.append([
            "type": "text",
            "text":
                "VIDEO TITLE (best guess): \(meta.title.isEmpty ? "unknown" : meta.title)\n" +
                (meta.channel.isEmpty ? "" : "CHANNEL: \(meta.channel)\n") +
                "\nTIMESTAMPED TRANSCRIPT:\n\(transcriptText)\n\n" +
                "Think deeply about what this video is really teaching, then write the blog post " +
                "as a single JSON object per the schema in the system prompt. Write it in your own " +
                "prose — do not echo the transcript. Reference only the screenshot timestamps shown above.",
        ])

        let body: [String: Any] = [
            "model": Config.model,
            "max_tokens": Config.maxTokens,
            "thinking": ["type": "adaptive"],
            "output_config": [
                "effort": "high",
                "format": ["type": "json_schema", "schema": blogSchema] as [String: Any],
            ] as [String: Any],
            "system": system,
            "messages": [["role": "user", "content": content]],
        ]

        let host = await base()
        var req = URLRequest(url: host.appendingPathComponent("v1/proxy/messages"))
        req.httpMethod = "POST"
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, resp) = try await session.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw ClaudeAPIError(status: status, body: String(data: data, encoding: .utf8) ?? "")
        }

        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        switch json["stop_reason"] as? String {
        case "max_tokens": throw FPError("Claude ran out of output tokens before finishing the post (max_tokens hit).")
        case "refusal": throw FPError("Claude declined to process this video (refusal).")
        default: break
        }
        // With thinking enabled, thinking blocks precede the text block — find it.
        let blocks = json["content"] as? [[String: Any]] ?? []
        guard var raw = blocks.first(where: { $0["type"] as? String == "text" })?["text"] as? String else {
            throw FPError("Claude returned an empty response.")
        }
        raw = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.hasPrefix("```") {
            raw = raw.replacingOccurrences(of: #"^```(?:json)?\n"#, with: "", options: .regularExpression)
                     .replacingOccurrences(of: #"\n```$"#, with: "", options: .regularExpression)
        }
        guard let blogData = raw.data(using: .utf8),
              var blog = (try? JSONSerialization.jsonObject(with: blogData)) as? [String: Any] else {
            throw FPError("Claude's reply wasn't valid JSON. Try again.")
        }
        // Stamp which build produced this post, so stale output is identifiable.
        blog["generator"] = ["model": Config.model, "version": "\(Config.appVersion)-ios"]
        return blog
    }

    static func generateBlogWithRetry(transcript: [Snippet], frames: [Frame], meta: VideoMeta) async throws -> [String: Any] {
        var last: Error = FPError("Claude request failed.")
        for attempt in 0..<3 {
            do {
                return try await generateBlog(transcript: transcript, frames: frames, meta: meta)
            } catch {
                last = error
                if !isTransient(error) || attempt == 2 { throw error }
                try await Task.sleep(nanoseconds: UInt64(1_500_000_000 * (attempt + 1)))
            }
        }
        throw last
    }

    /// Retry what the Anthropic SDKs retry: 408/409/429/5xx and dropped
    /// connections. Not 504 (FarziPedia's server giving up after 10 minutes)
    /// or a timeout: repeating those would just triple the wait.
    private static func isTransient(_ error: Error) -> Bool {
        if let e = error as? ClaudeAPIError {
            return [408, 409, 429].contains(e.status) || ((500...599).contains(e.status) && e.status != 504)
        }
        if let e = error as? URLError {
            return e.code != .timedOut && e.code != .cancelled
        }
        return false
    }

    // MARK: - Publish

    /// Upload blog + frames to farzipedia.com so it shows in the public library.
    /// Returns the public URL of the folio.
    static func uploadFolio(blog: [String: Any], frames: [Frame], jobId: String) async throws -> URL {
        let body: [String: Any] = [
            "job_id": jobId,
            "blog": blog,
            "frames": frames.map { ["timestamp": $0.timestamp, "dataB64": $0.base64, "mediaType": "image/jpeg"] },
        ]
        let host = await base()
        var req = URLRequest(url: host.appendingPathComponent("v1/folios"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, resp) = try await session.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let text = String(data: data, encoding: .utf8) ?? ""
            throw FPError("Folio upload failed \(status): \(text.prefix(300))")
        }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let path = json?["url"] as? String ?? ""
        if path.hasPrefix("http"), let u = URL(string: path) { return u }
        return URL(string: host.absoluteString + path) ?? host
    }

    /// Port of the extension's friendlyError(). Claude failures are classified
    /// by status code and error type only: bare substrings like "rate" or
    /// "401" also match "generate", request ids and YouTube errors.
    static func friendlyError(_ error: Error) -> String {
        let raw = error.localizedDescription
        let lower = raw.lowercased()
        if let e = error as? ClaudeAPIError {
            if e.status == 503 && lower.contains("proxy is not configured") {
                return "FarziPedia's server has no Claude key set up right now. Try again later."
            }
            if e.status == 401 || lower.contains("authentication_error") {
                return "Claude rejected FarziPedia's server key (401). Try again later."
            }
            if e.status == 429 || lower.contains("rate_limit_error") {
                return "Anthropic rate-limited the request. Wait a minute and try again."
            }
            if e.status == 529 || lower.contains("overloaded_error") {
                return "Anthropic is overloaded right now. Try again in a couple of minutes."
            }
            if lower.range(of: "credit balance|billing|quota|usage limit|spend limit", options: .regularExpression) != nil {
                return "FarziPedia's Anthropic account is out of credit or hit its spend limit."
            }
        }
        return raw.count > 400 ? String(raw.prefix(400)) + "…" : raw
    }
}

/// A non-2xx reply from the proxy. The status drives retries and friendlyError().
struct ClaudeAPIError: LocalizedError {
    let status: Int
    let body: String
    var errorDescription: String? { "Claude API error \(status): \(body.prefix(500))" }
}

/// Makes a redirect come back as the response instead of being followed.
private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
