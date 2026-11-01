import Foundation

// Call Claude vision via the farzi.me proxy, and publish folios to farzi.me.
// Port of the extension's lib/analyzer.js — same prompt, same payloads.
enum ClaudeClient {
    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        // Heavy vision requests can take 4-5 minutes; the proxy itself allows 600s.
        cfg.timeoutIntervalForRequest = 620
        cfg.timeoutIntervalForResource = 900
        return URLSession(configuration: cfg)
    }()

    static let system = #"""
You are an expert technical journalist writing an original, illustrated magazine-style blog post on a topic that a video has explained.

The transcript and screenshots you receive are SOURCE MATERIAL — research, not your draft. Treat them the way a journalist treats an interview transcript and press photos: evidence to learn from, then write your OWN article about the subject.

WHAT TO PRODUCE
A standalone article that TEACHES THE TOPIC. The reader has never seen the video and never will. They should learn the subject from your prose alone and feel they have read a thoughtful editor's piece — not a cleaned-up transcript.

HARD RULES

1. Write in your own clear, expository third-person voice. Do NOT say "the speaker", "in this video", "as he mentions", "the host explains", "next we see", "we are shown", etc. The reader is reading an article, not a video recap.

2. Do NOT copy the speaker's sentences verbatim or with cosmetic edits. If a paragraph of yours reads like cleaned-up transcript, throw it out and rewrite from scratch in your own words.

3. SYNTHESIZE. Group related ideas across the transcript even when the speaker scattered them. Lead each section with the most important point, not the speaker's chronology. Restructure freely — the article's structure should serve the topic, not the order things were said.

4. EXPLAIN concepts in your own words. Where the speaker glosses something, expand it. Where they over-explain, compress. Where they're unclear, simply omit (do not invent corrections).

5. Stay strictly grounded in the source. Do NOT introduce facts, statistics, history, names, products, or claims that aren't stated in the transcript or visible in the screenshots. If something is wrong in the source, just don't include it.

6. Use images to ILLUSTRATE the concept the surrounding paragraph is explaining. Place each image where the IDEA it shows is being discussed — not where the words first appeared in the transcript. Caption each in your own words, explaining what it shows AND why it matters in context. Captions are explanatory, not labels.

7. Transcribe any equations, code, or important on-screen text into your prose so the article stands complete even without the images visible.

8. Quotes (block type "quote") are used SPARINGLY — only when the speaker said something so original or quotable that verbatim treatment adds value. Default is paraphrasing in your own voice. Most posts will have zero quote blocks.

9. The title must be about THE TOPIC, not about the video. NOT a verbatim copy of the video's title. Frame the subject the reader is going to learn about.

OUTPUT a single JSON object — no commentary, no markdown fence — exactly this shape:

{
  "title": "Compelling magazine-style title, under 80 chars. About the topic, not the video.",
  "subtitle": "One sentence framing what the reader will learn.",
  "hero_timestamp": number (one of the provided screenshot timestamps),
  "estimated_read_minutes": number,
  "sections": [
    {
      "heading": "Topic-shaped noun phrase. E.g. 'How the buffer fills', NOT 'Then he explains buffers'.",
      "blocks": [
        {"type": "paragraph", "text": "Original expository prose. Never a near-paraphrase of a single transcript sentence."},
        {"type": "image", "timestamp": number, "caption": "What this shows AND why it matters here, in your own words."},
        {"type": "callout", "kind": "key|warning|aside", "text": "..."},
        {"type": "code", "language": "string", "text": "..."},
        {"type": "quote", "text": "...", "timestamp": number}
      ]
    }
  ],
  "key_takeaways": ["3-7 specific things the reader should walk away knowing about the TOPIC."]
}

Aim for 5-10 sections, each with 2-5 paragraphs. Use images liberally — at least one per section where a screenshot genuinely illustrates the concept. Skip screenshots that are just talking-head shots, transitions, or duplicates. Output JSON only — no preamble, no closing remarks.
"""#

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
                "SOURCE VIDEO TITLE (research material, not your title): \(meta.title.isEmpty ? "unknown" : meta.title)\n" +
                (meta.channel.isEmpty ? "" : "SOURCE CHANNEL: \(meta.channel)\n") +
                "\nTRANSCRIPT (research material — do NOT copy or lightly paraphrase. Synthesize.):\n\(transcriptText)\n\n" +
                "Now write the original blog post per the system-prompt schema. Reminder: the transcript and " +
                "screenshots are research. The deliverable is YOUR article ABOUT THE TOPIC, written in your own " +
                "voice — not a transcript recap. Reference only the screenshot timestamps listed above. Output JSON only.",
        ])

        let body: [String: Any] = [
            "model": Config.model,
            "max_tokens": Config.maxTokens,
            "system": system,
            "messages": [["role": "user", "content": content]],
        ]

        var req = URLRequest(url: Config.baseURL.appendingPathComponent("v1/proxy/messages"))
        req.httpMethod = "POST"
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, resp) = try await session.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let text = String(data: data, encoding: .utf8) ?? ""
            throw FPError("Claude API error \(status): \(text.prefix(500))")
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let blocks = json["content"] as? [[String: Any]],
              var raw = blocks.first?["text"] as? String else {
            throw FPError("Claude returned an empty response.")
        }
        raw = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.hasPrefix("```") {
            raw = raw.replacingOccurrences(of: #"^```(?:json)?\n"#, with: "", options: .regularExpression)
                     .replacingOccurrences(of: #"\n```$"#, with: "", options: .regularExpression)
        }
        guard let blogData = raw.data(using: .utf8),
              let blog = try JSONSerialization.jsonObject(with: blogData) as? [String: Any] else {
            throw FPError("Claude's reply wasn't valid JSON. Try again.")
        }
        return blog
    }

    static func generateBlogWithRetry(transcript: [Snippet], frames: [Frame], meta: VideoMeta) async throws -> [String: Any] {
        var last: Error = FPError("Claude request failed.")
        for attempt in 0..<3 {
            do {
                return try await generateBlog(transcript: transcript, frames: frames, meta: meta)
            } catch {
                last = error
                let msg = error.localizedDescription.lowercased()
                let transient = msg.contains("429") || msg.contains("overloaded")
                    || msg.contains("timeout") || msg.contains("timed out") || msg.contains("network")
                if !transient || attempt == 2 { throw error }
                try await Task.sleep(nanoseconds: UInt64(1_500_000_000 * (attempt + 1)))
            }
        }
        throw last
    }

    /// Upload blog + frames to farzi.me so it shows in the public library.
    /// Returns the public URL of the folio.
    static func uploadFolio(blog: [String: Any], frames: [Frame], jobId: String) async throws -> URL {
        let body: [String: Any] = [
            "job_id": jobId,
            "blog": blog,
            "frames": frames.map { ["timestamp": $0.timestamp, "dataB64": $0.base64, "mediaType": "image/jpeg"] },
        ]
        var req = URLRequest(url: Config.baseURL.appendingPathComponent("v1/folios"))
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
        return URL(string: Config.baseURL.absoluteString + path) ?? Config.baseURL
    }

    /// Port of the extension's friendlyError().
    static func friendlyError(_ error: Error) -> String {
        let raw = error.localizedDescription
        let lower = raw.lowercased()
        if lower.contains("401") || lower.contains("authentication") || lower.contains("503") {
            return "farzi.me proxy is misconfigured (no server-side API key). Try again later."
        }
        if lower.contains("429") || lower.contains("rate") {
            return "Too many requests in a short window. Wait a minute and try again."
        }
        if lower.contains("overload") || lower.contains("529") {
            return "Anthropic is overloaded right now. Try again in a couple of minutes."
        }
        if lower.contains("quota") || lower.contains("credit") || lower.contains("billing") {
            return "farzi.me's Anthropic account is out of credit."
        }
        return raw.count > 400 ? String(raw.prefix(400)) + "…" : raw
    }
}
