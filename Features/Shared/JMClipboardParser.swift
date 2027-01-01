import Foundation

/// Structured result extracted from clipboard or pasted user text.
public struct JMClipboardMatch: Equatable, Sendable {
    public enum Kind: String, Equatable, Sendable {
        case pureDigits
        case url
        case jmToken
        case embeddedDigits
        case scatteredDigits
    }

    public let albumId: String
    public let kind: Kind

    public init(albumId: String, kind: Kind) {
        self.albumId = albumId
        self.kind = kind
    }
}

public enum JMClipboardParser {
    private static let maxHeuristicLength = 500
    private static let maxAuthorPrefixStrips = 10

    // MARK: - Stage 1 Patterns

    private static let jmCompactTokenRegex = try? NSRegularExpression(
        pattern: #"(?:^|[^A-Za-z0-9@])jm([0-9]{1,9})(?:$|[^A-Za-z0-9.])"#,
        options: [.caseInsensitive]
    )

    private static let jmSeparatedTokenRegex = try? NSRegularExpression(
        pattern: #"(?:^|[^A-Za-z0-9@])jm[\s:：\-]+([0-9]{5,9})(?:$|[^A-Za-z0-9.])"#,
        options: [.caseInsensitive]
    )

    // Leading comment/chat author header patterns (Stage 1c)
    private static let chatTimestampHeaderRegex = try? NSRegularExpression(
        pattern: #"^[^:\n：]{0,60}(?<![0-9])[0-9]{1,2}:[0-9]{2}(?::[0-9]{2})?[ \t\u3000]*\n"#,
        options: []
    )

    private static let leadingColonMentionRegex = try? NSRegularExpression(
        pattern: #"^(?:回复[ \t\u3000]*)?@[^:\n：]{1,50}[ \t\u3000]*[:：][ \t\u3000]*\n?"#,
        options: []
    )

    private static let leadingMultilineMentionRegex = try? NSRegularExpression(
        pattern: #"^(?:回复[ \t\u3000]*)?@(?![0-9]+[ \t\u3000]*\n)[^:\n：]{1,50}[ \t\u3000]*\n"#,
        options: []
    )

    // MARK: - Stage 2 Guards & Noise Strippers

    private static let sensitiveSubstrings: [String] = [
        "验证码", "校验码", "动态码", "确认码", "安全码",
        "取件码", "取餐码", "核销码",
        "快递单号", "运单号", "订单号",
        "银行卡", "手机号",
        "verification code", "passcode", "one-time",
        "tracking number", "order number"
    ]

    private static let sensitiveTokenRegex = try? NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9])(?:otp|2fa)(?![A-Za-z0-9])"#,
        options: [.caseInsensitive]
    )

    private static let urlRegex = try? NSRegularExpression(
        pattern: #"(?:https?://|(?<![A-Za-z0-9])www\.)[^\s<>"{}|\\^`\u3000\u3001-\u303F\uFF00-\uFFEF\u4E00-\u9FFF]+"#,
        options: [.caseInsensitive]
    )

    private static let emailRegex = try? NSRegularExpression(
        pattern: #"[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}"#,
        options: []
    )

    private static let inlineMentionRegex = try? NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9._%+\-])@[A-Za-z_][A-Za-z0-9_.\-]{0,31}(?![A-Za-z0-9_.\-])"#,
        options: []
    )

    private static let bracketedEmoteRegex = try? NSRegularExpression(
        pattern: #"\[(?=[^\[\]\s]*[^0-9\[\]\s])[^\[\]\s]{1,16}\]"#,
        options: []
    )

    private static let chineseDateRegex = try? NSRegularExpression(
        pattern: #"(?<![0-9])(?:19|20)[0-9]{2}年(?:[0-9]{1,2}月(?:[0-9]{1,2}[日号])?)?"#,
        options: []
    )

    private static let numericDateRegex = try? NSRegularExpression(
        pattern: #"(?<![0-9])(?:19|20)[0-9]{2}[\-/.][0-9]{1,2}[\-/.][0-9]{1,2}(?:[T \t][0-9]{1,2}:[0-9]{2}(?::[0-9]{2})?)?(?![0-9])"#,
        options: []
    )

    private static let clockTimeRegex = try? NSRegularExpression(
        pattern: #"(?<![0-9])[0-9]{1,2}:[0-9]{2}(?::[0-9]{2})?(?![0-9:])"#,
        options: []
    )

    private static let decimalOrVersionRegex = try? NSRegularExpression(
        pattern: #"[0-9]+(?:\.[0-9]+)+"#,
        options: []
    )

    private static let currencyAmountRegex = try? NSRegularExpression(
        pattern: #"[¥￥$€][ \t\u3000]*[0-9]+(?:\.[0-9]+)?"#,
        options: []
    )

    private static let digitRunRegex = try? NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9])[0-9]+(?![A-Za-z0-9])"#,
        options: []
    )

    private static let separatorScalars: Set<UInt32> = [
        0x002D, // -
        0x005F, // _
        0x002C, // ,
        0xFF0C, // ，
        0x002F, // /
        0x007C, // |
        0x00B7, // ·
        0x2014, // —
        0x2013, // –
        0x002B  // +
    ]

    // MARK: - Public API

    /// Extracts a structured JM album match from pasted or copied user text.
    ///
    /// Pipeline:
    /// - Stage 0: Normalize zero-width characters, line endings, full-width digits/JM, and trim whitespace.
    /// - Stage 1: Strict high-confidence matches (`1...9` digits): pure digits, explicit URLs/queries,
    ///   author-prefix stripping, and explicit `JM` tokens.
    /// - Stage 2: Heuristic comment / embedded / scattered digit extraction (`5...8` digits, non-zero leading)
    ///   with length and sensitive-content (OTP/order/banking) guards.
    public static func extractMatch(from raw: String?) -> JMClipboardMatch? {
        guard let raw else { return nil }

        // Stage 0: Normalize
        let normalized = normalize(raw)
        guard !normalized.isEmpty else { return nil }

        // Stage 1a: Pure ASCII digits (before author-prefix stripping so `@Spark099: 666` never matches)
        if isValidStrictId(normalized) {
            return JMClipboardMatch(albumId: normalized, kind: .pureDigits)
        }

        // Stage 1b: Explicit URL paths / query params before `jm<digits>` token matching
        // so hosts like `jm365.work/album/422866` or `jm18c.cc/album/422866` resolve `422866`.
        let lowerNormalized = normalized.lowercased()
        if lowerNormalized.contains("album") || lowerNormalized.contains("photo") || lowerNormalized.contains("id="),
           let parsed = try? JMIdentifier.parse(normalized),
           isValidStrictId(parsed) {
            return JMClipboardMatch(albumId: parsed, kind: .url)
        }

        // Stage 1c: Strip leading comment/chat author prefixes into `body`
        let body = stripLeadingAuthorPrefixes(from: normalized)
        guard !body.isEmpty else { return nil }

        // Stage 1d: Explicit `JM` tokens (compact 1...9 digits or separated 5...9 digits)
        if let jmId = extractJMToken(from: body) {
            return JMClipboardMatch(albumId: jmId, kind: .jmToken)
        }

        // Stage 2: Heuristic embedded / scattered digit extraction (5...8 digits, non-zero leading)
        guard normalized.count <= maxHeuristicLength else { return nil }
        guard !containsSensitiveKeywords(in: lowerNormalized) else { return nil }

        return extractHeuristicMatch(from: body)
    }

    /// Extracts a positive JM album identifier from pasted or typed user text.
    public static func extractAlbumId(from raw: String?) -> String? {
        extractMatch(from: raw)?.albumId
    }

    // MARK: - Stage 0 Helpers

    private static func normalize(_ raw: String) -> String {
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(raw.unicodeScalars.count)

        var previousWasCR = false
        for scalar in raw.unicodeScalars {
            switch scalar.value {
            case 0x200B, 0x200C, 0x200D, 0x2060, 0xFEFF:
                continue
            case 0x000D:
                scalars.append("\n")
                previousWasCR = true
            case 0x000A:
                if !previousWasCR {
                    scalars.append("\n")
                }
                previousWasCR = false
            case 0xFF10...0xFF19:
                previousWasCR = false
                if let ascii = UnicodeScalar(scalar.value - 0xFF10 + 0x0030) {
                    scalars.append(ascii)
                }
            case 0xFF2A: // Ｊ
                previousWasCR = false
                scalars.append("J")
            case 0xFF2D: // Ｍ
                previousWasCR = false
                scalars.append("M")
            case 0xFF4A: // ｊ
                previousWasCR = false
                scalars.append("j")
            case 0xFF4D: // ｍ
                previousWasCR = false
                scalars.append("m")
            default:
                previousWasCR = false
                scalars.append(scalar)
            }
        }

        return String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Stage 1 Helpers

    private static func isValidStrictId(_ digits: String) -> Bool {
        guard (1...9).contains(digits.count),
              !digits.hasPrefix("0"),
              digits.unicodeScalars.allSatisfy({ (0x30...0x39).contains($0.value) }),
              let numericValue = Int(digits),
              numericValue > 0 else {
            return false
        }
        return true
    }

    private static func stripLeadingAuthorPrefixes(from text: String) -> String {
        var current = text

        // Strip a single leading chat timestamp header line (e.g. `张三 14:30\n...`) before
        // stripping `@mention:` reply chains, so a comment body line ending in a time is never dropped.
        if !current.isEmpty {
            let fullRange = NSRange(current.startIndex..<current.endIndex, in: current)
            if let match = chatTimestampHeaderRegex?.firstMatch(in: current, options: [], range: fullRange),
               let swiftRange = Range(match.range, in: current),
               swiftRange.lowerBound == current.startIndex {
                current = String(current[swiftRange.upperBound...])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        for _ in 0..<maxAuthorPrefixStrips {
            guard !current.isEmpty else { break }
            let fullRange = NSRange(current.startIndex..<current.endIndex, in: current)

            if let match = leadingColonMentionRegex?.firstMatch(in: current, options: [], range: fullRange),
               let swiftRange = Range(match.range, in: current),
               swiftRange.lowerBound == current.startIndex {
                current = String(current[swiftRange.upperBound...])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                continue
            }

            if let match = leadingMultilineMentionRegex?.firstMatch(in: current, options: [], range: fullRange),
               let swiftRange = Range(match.range, in: current),
               swiftRange.lowerBound == current.startIndex {
                current = String(current[swiftRange.upperBound...])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                continue
            }

            break
        }

        return current
    }

    private static func extractJMToken(from body: String) -> String? {
        if let compact = firstValidCapture(of: jmCompactTokenRegex, in: body, validator: isValidStrictId) {
            return compact
        }
        if let separated = firstValidCapture(of: jmSeparatedTokenRegex, in: body, validator: { digits in
            (5...9).contains(digits.count) && isValidStrictId(digits)
        }) {
            return separated
        }
        return nil
    }

    private static func firstValidCapture(
        of regex: NSRegularExpression?,
        in text: String,
        validator: (String) -> Bool
    ) -> String? {
        guard let regex, !text.isEmpty else { return nil }
        let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)
        for match in regex.matches(in: text, options: [], range: fullRange) {
            guard match.numberOfRanges > 1,
                  let captureRange = Range(match.range(at: 1), in: text) else {
                continue
            }
            let digits = String(text[captureRange])
            if validator(digits) {
                return digits
            }
        }
        return nil
    }

    // MARK: - Stage 2 Helpers

    private static func containsSensitiveKeywords(in lowercasedNormalized: String) -> Bool {
        for keyword in sensitiveSubstrings where lowercasedNormalized.contains(keyword) {
            return true
        }
        if let regex = sensitiveTokenRegex {
            let fullRange = NSRange(lowercasedNormalized.startIndex..<lowercasedNormalized.endIndex, in: lowercasedNormalized)
            if regex.firstMatch(in: lowercasedNormalized, options: [], range: fullRange) != nil {
                return true
            }
        }
        return false
    }

    private static func extractHeuristicMatch(from body: String) -> JMClipboardMatch? {
        var cleaned = body
        cleaned = replacingMatches(of: urlRegex, in: cleaned)
        cleaned = replacingMatches(of: emailRegex, in: cleaned)
        cleaned = replacingMatches(of: inlineMentionRegex, in: cleaned)
        cleaned = replacingMatches(of: bracketedEmoteRegex, in: cleaned)
        cleaned = replacingMatches(of: chineseDateRegex, in: cleaned)
        cleaned = replacingMatches(of: numericDateRegex, in: cleaned)
        cleaned = replacingMatches(of: clockTimeRegex, in: cleaned)
        cleaned = replacingMatches(of: currencyAmountRegex, in: cleaned)
        cleaned = replacingMatches(of: decimalOrVersionRegex, in: cleaned)

        guard let runRegex = digitRunRegex, !cleaned.isEmpty else { return nil }
        let fullRange = NSRange(cleaned.startIndex..<cleaned.endIndex, in: cleaned)
        let matches = runRegex.matches(in: cleaned, options: [], range: fullRange)

        var runRanges: [Range<String.Index>] = []
        var runs: [String] = []
        runRanges.reserveCapacity(matches.count)
        runs.reserveCapacity(matches.count)

        for match in matches {
            guard let swiftRange = Range(match.range, in: cleaned) else { continue }
            runRanges.append(swiftRange)
            runs.append(String(cleaned[swiftRange]))
        }

        guard !runs.isEmpty else { return nil }

        // Case A: Pure separator-only body (e.g. `150 2543`, `12-48-799`, rejects `138-0013-8000` & landlines)
        if isSeparatorOnlyResidual(in: cleaned, excluding: runRanges) {
            let joined = runs.joined()
            guard isValidHeuristicId(joined) else { return nil }
            let kind: JMClipboardMatch.Kind = runs.count > 1 ? .scatteredDigits : .embeddedDigits
            return JMClipboardMatch(albumId: joined, kind: kind)
        }

        // Case B: Single digit run in prose
        if runs.count == 1 {
            let single = runs[0]
            guard isValidHeuristicId(single) else { return nil }
            return JMClipboardMatch(albumId: single, kind: .embeddedDigits)
        }

        // Case C: Standalone complete ID (6...8 digits, non-zero leading) amidst smaller noise
        if let standalone = runs.first(where: { (6...8).contains($0.count) && !$0.hasPrefix("0") }) {
            return JMClipboardMatch(albumId: standalone, kind: .embeddedDigits)
        }

        // Case D: Scattered digit fragments across prose (preserving internal/trailing zeros)
        let concatenated = runs.joined()
        guard isValidHeuristicId(concatenated) else { return nil }
        return JMClipboardMatch(albumId: concatenated, kind: .scatteredDigits)
    }

    private static func isValidHeuristicId(_ digits: String) -> Bool {
        guard (5...8).contains(digits.count),
              !digits.hasPrefix("0"),
              digits.unicodeScalars.allSatisfy({ (0x30...0x39).contains($0.value) }),
              let numericValue = Int(digits),
              numericValue > 0 else {
            return false
        }
        return true
    }

    private static func replacingMatches(
        of regex: NSRegularExpression?,
        in text: String,
        with template: String = " "
    ) -> String {
        guard let regex, !text.isEmpty else { return text }
        let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: fullRange, withTemplate: template)
    }

    private static func isSeparatorOnlyResidual(
        in text: String,
        excluding ranges: [Range<String.Index>]
    ) -> Bool {
        var cursor = text.startIndex
        for range in ranges {
            if !containsOnlyWhitespaceOrSeparators(text[cursor..<range.lowerBound]) {
                return false
            }
            cursor = range.upperBound
        }
        return containsOnlyWhitespaceOrSeparators(text[cursor..<text.endIndex])
    }

    private static func containsOnlyWhitespaceOrSeparators(_ slice: Substring) -> Bool {
        for scalar in slice.unicodeScalars {
            if CharacterSet.whitespacesAndNewlines.contains(scalar) || separatorScalars.contains(scalar.value) {
                continue
            }
            return false
        }
        return true
    }
}
