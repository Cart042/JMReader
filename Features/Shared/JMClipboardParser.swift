import Foundation

public enum JMClipboardParser {
    private static let jmTokenRegex = try? NSRegularExpression(
        pattern: #"(?:^|[^A-Za-z0-9])jm([0-9]{1,9})(?:$|[^A-Za-z0-9.])"#,
        options: [.caseInsensitive]
    )

    /// Extracts a positive JM album identifier from pasted or typed user text.
    public static func extractAlbumId(from raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if (1...9).contains(trimmed.count),
           trimmed.allSatisfy({ $0.isASCII && $0.isNumber }),
           let numericValue = Int(trimmed),
           numericValue > 0 {
            return trimmed
        }

        // Check explicit URL paths / query params before `jm<digits>` token matching
        // so hosts like `jm365.work/album/422866` or `jm18c.cc/album/422866` resolve `422866`.
        let lower = trimmed.lowercased()
        if lower.contains("album") || lower.contains("photo") || lower.contains("id="),
           let parsed = try? JMIdentifier.parse(trimmed),
           (1...9).contains(parsed.count),
           let numericValue = Int(parsed),
           numericValue > 0 {
            return parsed
        }

        if let regex = jmTokenRegex {
            let fullRange = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
            for match in regex.matches(in: trimmed, options: [], range: fullRange) {
                guard match.numberOfRanges > 1,
                      let captureRange = Range(match.range(at: 1), in: trimmed) else {
                    continue
                }
                let digits = String(trimmed[captureRange])
                if let numericValue = Int(digits), numericValue > 0 {
                    return digits
                }
            }
        }

        return nil
    }
}
