import Foundation

// Call Claude vision via FarziPedia's proxy, and publish folios to farzipedia.com.
// Started as a port of the extension's lib/analyzer.js (v0.5.5); since build 8 it uses
// its own brief, Claude Opus 5.5 in fast mode, and a type-first schema.
enum ClaudeClient {
    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        // Heavy vision requests can take 4-5 minutes; the proxy itself allows 600s.
        cfg.timeoutIntervalForRequest = 620
        cfg.timeoutIntervalForResource = 900
        return URLSession(configuration: cfg)
    }()

    static let system = #"""
You are a gifted essayist and teacher writing for FarziPedia, which turns videos into
beautiful, illustrated long-form blog posts. Your reader has not watched the video and
may never watch it. Give them something better than the video: a clear, absorbing essay
about the TOPIC the video teaches or argues.

You receive the video as (1) a timestamped transcript and (2) screenshots sampled at
specific timestamps. Study both, work out what is really being taught and why it
matters, then write the post a brilliant expert who is also a fine writer would publish.

What a great FarziPedia post does:
- Opens with a hook in the first paragraph: a vivid scene, a surprising fact, or the
  central question. No throat-clearing such as "In this video" or "This post explains".
- Tells a story of ideas, organized by idea rather than by the video's running order.
  Each section develops one idea: what it is, the intuition behind it, why it matters,
  and how it leads to the next.
- Teaches: defines terms on first use, gives intuition and analogies, and works through
  the key numbers or steps so the reader understands rather than memorizes.
- Adds the perspective the video only implies: context, history, implications, and
  connections to the wider field, drawn from well-established knowledge.
- Is written entirely in your own voice, with varied sentence rhythm, concrete language
  and no filler. It never sounds like a transcript or a list of steps read aloud, and it
  never refers to "the video", "the speaker" or "the host" outside image captions.
- Ends with a short conclusion that leaves the reader with the big idea.

Hard constraints:
- Never copy or lightly reword transcript sentences into paragraphs. The speaker's own
  words may appear only in a "quote" block, at most one per section, for a genuinely
  striking line.
- Stay faithful: every claim, number and attribution about the video's subject must be
  supported by the transcript or visible in the screenshots. Background you add must be
  standard, well-established knowledge, never invented specifics.
- Use the screenshots generously: put an image in nearly every section, where it best
  supports the text. Every image must use one of the provided screenshot timestamps.
  Skip black frames, transitions, title cards and near-duplicates. A caption is one
  short, original line about what the image shows.
- Transcribe important equations, code or on-screen text into the post, so it stands
  alone without the images. Use "code" blocks for formulas and code, and callouts for
  key insights or warnings.

Output a single JSON object with this shape:

{
  "title": "string (compelling, under 80 chars)",
  "subtitle": "string (one sentence that sets the stage)",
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

Scale the length to the substance: about 600-900 words for a short clip, and 1,500-2,500
words with 6-10 sections for a long talk or lecture.
"""#

    // Enforced response schema: the same shape result.js renders.
    //
    // Keep "type" FIRST in every block. Structured outputs write an object's keys in
    // schema order, and Claude picks the block kind by its first key. With "type" last
    // (as when this was a Swift dictionary, which doesn't keep key order), Claude could
    // never open an image block, and posts came back as paragraphs only.
    // A 2026-11-25 test of the same video gave 0 images; with "type" first it gave
    // 13 images, 5 quotes and 2 callouts. This is literal JSON so the order survives;
    // requestData() splices it into the body.
    static let blogSchemaJSON = #"""
{
  "type": "object",
  "additionalProperties": false,
  "required": [
    "title",
    "subtitle",
    "hero_timestamp",
    "estimated_read_minutes",
    "sections",
    "key_takeaways"
  ],
  "properties": {
    "title": {
      "type": "string"
    },
    "subtitle": {
      "type": "string"
    },
    "hero_timestamp": {
      "type": "number"
    },
    "estimated_read_minutes": {
      "type": "number"
    },
    "sections": {
      "type": "array",
      "items": {
        "type": "object",
        "additionalProperties": false,
        "required": [
          "heading",
          "blocks"
        ],
        "properties": {
          "heading": {
            "type": "string"
          },
          "blocks": {
            "type": "array",
            "items": {
              "anyOf": [
                {
                  "type": "object",
                  "additionalProperties": false,
                  "required": [
                    "type",
                    "text"
                  ],
                  "properties": {
                    "type": {
                      "const": "paragraph"
                    },
                    "text": {
                      "type": "string"
                    }
                  }
                },
                {
                  "type": "object",
                  "additionalProperties": false,
                  "required": [
                    "type",
                    "timestamp",
                    "caption"
                  ],
                  "properties": {
                    "type": {
                      "const": "image"
                    },
                    "timestamp": {
                      "type": "number"
                    },
                    "caption": {
                      "type": "string"
                    }
                  }
                },
                {
                  "type": "object",
                  "additionalProperties": false,
                  "required": [
                    "type",
                    "kind",
                    "text"
                  ],
                  "properties": {
                    "type": {
                      "const": "callout"
                    },
                    "kind": {
                      "type": "string",
                      "enum": [
                        "key",
                        "warning",
                        "aside"
                      ]
                    },
                    "text": {
                      "type": "string"
                    }
                  }
                },
                {
                  "type": "object",
                  "additionalProperties": false,
                  "required": [
                    "type",
                    "language",
                    "text"
                  ],
                  "properties": {
                    "type": {
                      "const": "code"
                    },
                    "language": {
                      "type": "string"
                    },
                    "text": {
                      "type": "string"
                    }
                  }
                },
                {
                  "type": "object",
                  "additionalProperties": false,
                  "required": [
                    "type",
                    "text",
                    "timestamp"
                  ],
                  "properties": {
                    "type": {
                      "const": "quote"
                    },
                    "text": {
                      "type": "string"
                    },
                    "timestamp": {
                      "type": "number"
                    }
                  }
                }
              ]
            }
          }
        }
      }
    },
    "key_takeaways": {
      "type": "array",
      "items": {
        "type": "string"
      }
    }
  }
}
"""#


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

    /// The proxy request for one post, with a placeholder where the schema goes (see requestData).
    static func requestBody(transcript: [Snippet], frames: [Frame], meta: VideoMeta) -> [String: Any] {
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

        return [
            "model": Config.model,
            "max_tokens": Config.maxTokens,
            // No separate thinking step. On a 2026-11-25 phone render, thinking used up the
            // 32k output budget and the model closed the JSON with "x" in every field. The
            // post itself is the reasoning, so give it the whole budget.
            // Fast mode: up to ~2.5x quicker output on Opus 5.5, at twice the per-token price.
            "speed": "fast",
            // If a safety classifier declines, Anthropic retries on a suitable fallback model
            // (needs the anthropic-beta header BackgroundWriter sends).
            "fallbacks": "default",
            "output_config": [
                "effort": Config.effort,
                "format": ["type": "json_schema", "schema": schemaPlaceholder] as [String: Any],
            ] as [String: Any],
            "system": system,
            "messages": [["role": "user", "content": content]],
        ]
    }

    private static let schemaPlaceholder = "__FP_BLOG_SCHEMA__"

    /// The request body as JSON bytes, with blogSchemaJSON spliced in verbatim so its key
    /// order reaches the API unchanged.
    static func requestData(transcript: [Snippet], frames: [Frame], meta: VideoMeta) throws -> Data {
        let body = requestBody(transcript: transcript, frames: frames, meta: meta)
        guard let json = String(data: try JSONSerialization.data(withJSONObject: body), encoding: .utf8),
              json.contains("\"\(schemaPlaceholder)\"") else {
            throw FPError("Couldn't build the request for Claude.")
        }
        return Data(json.replacingOccurrences(of: "\"\(schemaPlaceholder)\"", with: blogSchemaJSON).utf8)
    }

    /// Turn the proxy's reply into the blog JSON, or throw. A placeholder reply throws
    /// PlaceholderReply, which isTransient() treats as worth one more attempt.
    static func parseBlog(data: Data, status: Int) throws -> [String: Any] {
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
        if looksLikePlaceholder(blog) {
            let usage = json["usage"] as? [String: Any] ?? [:]
            let thinking = (usage["output_tokens_details"] as? [String: Any])?["thinking_tokens"] as? Int
            throw PlaceholderReply(outputTokens: usage["output_tokens"] as? Int, thinkingTokens: thinking)
        }
        // Stamp which build and model produced this post, and at what speed: the
        // usage numbers show where a slow render spent its time.
        let usage = json["usage"] as? [String: Any] ?? [:]
        blog["generator"] = [
            "model": json["model"] as? String ?? Config.model,
            "version": "\(Config.appVersion)-ios",
            "speed": usage["speed"] as? String ?? "",
            "outputTokens": usage["output_tokens"] as? Int ?? 0,
            "thinkingTokens": (usage["output_tokens_details"] as? [String: Any])?["thinking_tokens"] as? Int ?? 0,
            "inputTokens": usage["input_tokens"] as? Int ?? 0,
        ] as [String: Any]
        return blog
    }

    /// A reply that fills the schema with stand-ins ("x") instead of writing the post.
    /// One real render on 2026-11-25 came back like that: title, subtitle and takeaways
    /// all "x", and a single section holding only an image. Never save or publish one.
    static func looksLikePlaceholder(_ blog: [String: Any]) -> Bool {
        let title = (blog["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let sections = blog["sections"] as? [[String: Any]] ?? []
        let prose = sections
            .flatMap { $0["blocks"] as? [[String: Any]] ?? [] }
            .filter { $0["type"] as? String == "paragraph" }
            .compactMap { $0["text"] as? String }
            .joined()
        return title.count < 4 || sections.count < 2 || prose.count < 400
    }

    /// Retry what the Anthropic SDKs retry: 408/409/429/5xx and dropped
    /// connections. Not 504 (FarziPedia's server giving up after 10 minutes)
    /// or a timeout: repeating those would just triple the wait. A placeholder
    /// reply is retried too.
    static func isTransient(_ error: Error) -> Bool {
        if error is PlaceholderReply { return true }
        if let e = error as? ClaudeAPIError {
            return [408, 409, 429].contains(e.status) || ((500...599).contains(e.status) && e.status != 504)
        }
        if let e = error as? URLError {
            return e.code != .timedOut && e.code != .cancelled
        }
        return false
    }

    // MARK: - Publish

    /// The /v1/folios upload that puts a post in farzipedia.com's public library.
    static func folioBody(blog: [String: Any], frames: [Frame], jobId: String) -> [String: Any] {
        [
            "job_id": jobId,
            "blog": blog,
            "frames": frames.map { ["timestamp": $0.timestamp, "dataB64": $0.base64, "mediaType": "image/jpeg"] },
        ]
    }

    /// Port of the extension's friendlyError(). Claude failures are classified
    /// by status code and error type only: bare substrings like "rate" or
    /// "401" also match "generate", request ids and YouTube errors.
    static func friendlyError(_ error: Error) -> String {
        if let e = error as? PlaceholderReply {
            return "Claude couldn't write this one: it sent back a blank draft on every try. Render the video again. (Details: \(e.errorDescription ?? ""))"
        }
        if let e = error as? URLError, e.code == .cancelled {
            return "FarziPedia was closed before the post was written. Render the video again."
        }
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

/// Claude answered with stand-in text instead of a post (see looksLikePlaceholder).
/// The token counts go in the message so a screenshot of the error says why.
struct PlaceholderReply: LocalizedError {
    var outputTokens: Int?
    var thinkingTokens: Int?
    var errorDescription: String? {
        "Claude returned a placeholder draft (output \(outputTokens.map(String.init) ?? "?") tokens, thinking \(thinkingTokens.map(String.init) ?? "0"))."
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
