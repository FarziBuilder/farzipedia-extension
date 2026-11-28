import Foundation

/// A short, striking fact from the video, tied to the moment it comes up.
struct VideoFact: Codable, Identifiable, Equatable {
    let timestamp: Double
    let fact: String
    var id: String { "\(Int(timestamp))-\(fact.prefix(24))" }
}

/// "Notanda": a handful of cool facts shown on the render screen while frames are
/// captured and the post is written. One quick Claude Haiku 5.5 call on the transcript
/// alone, so it's back within seconds and costs a fraction of a cent.
enum FactsClient {
    static let model = "claude-haiku-5-5"

    private static let system = """
    You pick out the most fascinating, specific facts in a video, to show someone while \
    the video is being turned into an illustrated blog post. Each fact is one surprising, \
    concrete sentence under 140 characters, stated directly ("Concorde burned...", not \
    "The video says..."). Prefer numbers, names, counterintuitive claims and memorable \
    details. Every fact must be supported by the transcript. Give the second at which it \
    comes up.
    """

    private static let schema: [String: Any] = [
        "type": "object", "additionalProperties": false, "required": ["facts"],
        "properties": [
            "facts": [
                "type": "array",
                "items": [
                    "type": "object", "additionalProperties": false, "required": ["timestamp", "fact"],
                    "properties": ["timestamp": ["type": "number"], "fact": ["type": "string"]],
                ] as [String: Any],
            ] as [String: Any],
        ] as [String: Any],
    ]

    static func facts(transcript: [Snippet], meta: VideoMeta) async throws -> [VideoFact] {
        let lines = transcript.map { "[\(Int($0.start))s] \($0.text)" }.joined(separator: "\n")
        let body: [String: Any] = [
            "model": model,
            "max_tokens": 1500,
            // Speed over depth: no thinking, low effort.
            "thinking": ["type": "disabled"],
            "output_config": [
                "effort": "low",
                "format": ["type": "json_schema", "schema": schema] as [String: Any],
            ] as [String: Any],
            "system": system,
            "messages": [["role": "user", "content":
                "VIDEO: \(meta.title)\(meta.channel.isEmpty ? "" : " by \(meta.channel)")\n\nTRANSCRIPT:\n\(lines)\n\n" +
                "Give the 6 best facts, in order of timestamp."]],
        ]
        var req = URLRequest(url: await ClaudeClient.base().appendingPathComponent("v1/proxy/messages"))
        req.httpMethod = "POST"
        req.timeoutInterval = 45
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, resp) = try await URLSession.shared.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200,
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              json["stop_reason"] as? String == "end_turn",
              let text = (json["content"] as? [[String: Any]])?.first(where: { $0["type"] as? String == "text" })?["text"] as? String,
              let parsed = try? JSONDecoder().decode([String: [VideoFact]].self, from: Data(text.utf8)),
              let facts = parsed["facts"] else {
            throw FPError("No facts this time.")
        }
        return facts
            .filter { !$0.fact.trimmingCharacters(in: .whitespaces).isEmpty }
            .sorted { $0.timestamp < $1.timestamp }
    }
}
