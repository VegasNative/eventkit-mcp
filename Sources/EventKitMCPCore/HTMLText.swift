import Foundation

/// Turns the HTML that Google Calendar (and some Exchange servers) put in event
/// notes into plain text: easier for Claude to read, and fewer tokens.
///
/// Deliberately small and dependency-free. Apple's own HTML import
/// (NSAttributedString) loads WebKit, which is heavy, wants the main thread,
/// and has no business in a sandboxed calendar server.
enum HTMLText {
    /// Notes that contain HTML markup are converted; anything else is returned
    /// as is, so plain notes with a stray "<" or "&" are never mangled.
    static func plain(_ notes: String) -> String {
        looksLikeHTML(notes) ? convert(notes) : notes
    }

    static func looksLikeHTML(_ s: String) -> Bool {
        s.range(of: #"<\s*/?\s*(p|br|div|span|a|b|i|u|ul|ol|li|strong|em|html|body|table|tr|td|h[1-6])\b[^>]*>"#,
                 options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func convert(_ html: String) -> String {
        var s = html
        func sub(_ pattern: String, _ template: String) {
            s = s.replacingOccurrences(of: pattern, with: template, options: [.regularExpression, .caseInsensitive])
        }
        sub(#"(?s)<(script|style)\b[^>]*>.*?</\1\s*>"#, "")           // never content
        sub(#"<br\s*/?>"#, "\n")
        sub(#"<li\b[^>]*>"#, "\n- ")
        sub(#"</?(p|div|ul|ol|tr|table|h[1-6])\b[^>]*>"#, "\n")
        // A link keeps its address when the text doesn't already show it.
        // Private-use characters mark the address, so a literal "&lt;" in the
        // notes can never be mistaken for one after decoding.
        sub(#"(?s)<a\b[^>]*href\s*=\s*"([^"]*)"[^>]*>(.*?)</a\s*>"#, "$2 \u{E000}$1\u{E001}")
        sub(#"<[^>]+>"#, "")                                       // every other tag
        s = decodeEntities(s)
        // Drop a link's address when it's identical to its text, else show it in brackets.
        s = s.replacingOccurrences(of: "(\\S+) \u{E000}\\1\u{E001}", with: "$1", options: .regularExpression)
        s = s.replacingOccurrences(of: "\u{E000}", with: "(").replacingOccurrences(of: "\u{E001}", with: ")")

        let lines = s.components(separatedBy: "\n").map {
            $0.replacingOccurrences(of: #"[ \t\x{00A0}]+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces)
        }
        var out: [String] = []
        for line in lines where !(line.isEmpty && (out.last?.isEmpty ?? true)) { out.append(line) }
        return out.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static let named: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ",
        "ndash": "–", "mdash": "—", "hellip": "…", "rsquo": "’", "lsquo": "‘", "rdquo": "”", "ldquo": "“",
    ]

    static func decodeEntities(_ s: String) -> String {
        guard s.contains("&") else { return s }
        let regex = try! NSRegularExpression(pattern: "&(#[0-9]+|#[xX][0-9a-fA-F]+|[a-zA-Z]+);")
        var result = ""
        var last = s.startIndex
        for m in regex.matches(in: s, range: NSRange(s.startIndex..., in: s)) {
            guard let whole = Range(m.range, in: s), let body = Range(m.range(at: 1), in: s) else { continue }
            result += s[last..<whole.lowerBound]
            let name = String(s[body])
            var decoded: String?
            if name.hasPrefix("#x") || name.hasPrefix("#X") {
                decoded = UInt32(name.dropFirst(2), radix: 16).flatMap(Unicode.Scalar.init).map { String(Character($0)) }
            } else if name.hasPrefix("#") {
                decoded = UInt32(name.dropFirst()).flatMap(Unicode.Scalar.init).map { String(Character($0)) }
            } else {
                decoded = named[name.lowercased()]
            }
            result += decoded ?? String(s[whole])
            last = whole.upperBound
        }
        result += s[last...]
        return result
    }
}
