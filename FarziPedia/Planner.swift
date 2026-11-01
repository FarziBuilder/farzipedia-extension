import Foundation

// Pick capture timestamps from a transcript.
// Port of the extension's lib/planner.js.
enum Planner {
    private static let cuePatterns: [NSRegularExpression] = [
        #"\bas you can see\b"#,
        #"\blook at (this|that|the)\b"#,
        #"\bhere we have\b"#,
        #"\bon (the )?screen\b"#,
        #"\bin this (diagram|figure|chart|graph|plot|image|picture)\b"#,
        #"\blet me show you\b"#,
        #"\bif you look at\b"#,
        #"\bnotice (the|how|that)\b"#,
        #"\bsee (the|this|that|how)\b"#,
        #"\bthis is (a|an|the)\b"#,
        #"\bwatch (what|this|the)\b"#,
        #"\b(let'?s|i'?ll) (write|draw|sketch|plot|build)\b"#,
        #"\bon the (left|right|top|bottom)\b"#,
        #"\bthe (red|blue|green|yellow|orange|purple) (line|arrow|box|circle|dot|curve)\b"#,
        #"\b(this|that) (function|equation|formula|line|column|row|graph|diagram|chart)\b"#,
        #"\b(line|equation) \d+\b"#,
        #"\blet (x|y|n|t|f) (equal|be)\b"#,
        #"\bwatch the (output|result|screen)\b"#,
        #"\b(diagram|schematic|figure)\b"#,
        #"\b(tier list|tier|s tier|a tier|b tier|c tier|d tier|f tier)\b"#,
    ].map { try! NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    static func hasCue(_ text: String) -> Bool {
        let range = NSRange(text.startIndex..., in: text)
        return cuePatterns.contains { $0.firstMatch(in: text, range: range) != nil }
    }

    static func planTimestamps(_ snippets: [Snippet], duration: Double,
                               baselineInterval: Double = 30, cueOffset: Double = 1.5,
                               maxTotal: Int = 40) -> [Double] {
        var candidates: [Double] = []

        // 1. Mandatory: a few seconds in.
        candidates.append(min(5.0, duration / 4))

        // 2. Cue-driven captures.
        for s in snippets where hasCue(s.text) {
            let t = s.start + cueOffset
            if t < duration - 2 { candidates.append(t) }
        }

        // 3. Periodic baseline.
        var t = baselineInterval
        while t < duration - 5 {
            candidates.append(t)
            t += baselineInterval
        }

        // 4. Long-silence fillers.
        if snippets.count > 1 {
            for i in 1..<snippets.count {
                let prevEnd = snippets[i - 1].start + snippets[i - 1].duration
                if snippets[i].start - prevEnd > 8 { candidates.append(prevEnd + 1) }
            }
        }

        // 5. End-of-video frame for any recap content.
        if duration > 30 { candidates.append(max(0, duration - 8)) }

        // Dedupe within 6s, sort.
        candidates.sort()
        var deduped: [Double] = []
        for c in candidates where deduped.isEmpty || c - deduped.last! > 6 {
            deduped.append((c * 10).rounded() / 10)
        }

        // Cap if too many.
        if deduped.count > maxTotal {
            let step = Double(deduped.count) / Double(maxTotal)
            return (0..<maxTotal).map { deduped[Int(Double($0) * step)] }
        }
        return deduped
    }
}
