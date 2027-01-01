import Foundation
import XCTest
@testable import JMReader

final class JMClipboardParserTests: XCTestCase {

    // MARK: - 1. User Examples (Verbatim)

    func testUserProvidedExamples() {
        let example1 = "@！！！: 12级的加里奥48拳打出了799的高额伤害[钱]"
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: example1),
            JMClipboardMatch(albumId: "1248799", kind: .scatteredDigits)
        )
        XCTAssertEqual(JMClipboardParser.extractAlbumId(from: example1), "1248799")

        let example2 = "@发现老婆是变态，露出痞颜玩四爱: 1502543"
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: example2),
            JMClipboardMatch(albumId: "1502543", kind: .embeddedDigits)
        )
        XCTAssertEqual(JMClipboardParser.extractAlbumId(from: example2), "1502543")

        let example3 = "@Spark099: 火影忍者的主线是：1个鸣人，背负4代之子与9尾人柱力的命运，在第7班成长，经历1场忍界大战，集结5影，打破无限月读0"
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: example3),
            JMClipboardMatch(albumId: "1497150", kind: .scatteredDigits)
        )
        XCTAssertEqual(JMClipboardParser.extractAlbumId(from: example3), "1497150")
    }

    // MARK: - 2. Stage 1 Strict Patterns (Pure Digits, URLs, JM Tokens)

    func testStrictPureDigits() {
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "1"),
            JMClipboardMatch(albumId: "1", kind: .pureDigits)
        )
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "123456"),
            JMClipboardMatch(albumId: "123456", kind: .pureDigits)
        )
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: " 421926 \n"),
            JMClipboardMatch(albumId: "421926", kind: .pureDigits)
        )
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "123456789"),
            JMClipboardMatch(albumId: "123456789", kind: .pureDigits)
        )
    }

    func testStrictURLsAndQueries() {
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "https://18comic.vip/album/123456/"),
            JMClipboardMatch(albumId: "123456", kind: .url)
        )
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "https://18comic.org/photo/234567"),
            JMClipboardMatch(albumId: "234567", kind: .url)
        )
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "?id=555666"),
            JMClipboardMatch(albumId: "555666", kind: .url)
        )
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "https://jm365.work/album/422866"),
            JMClipboardMatch(albumId: "422866", kind: .url)
        )
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "https://jm18c.cc/album/422866/"),
            JMClipboardMatch(albumId: "422866", kind: .url)
        )
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "https://jm365.work/photo/998877"),
            JMClipboardMatch(albumId: "998877", kind: .url)
        )
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "https://jm365.work/?id=556677"),
            JMClipboardMatch(albumId: "556677", kind: .url)
        )
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "推荐看 https://jm365.work/album/422866 超好看"),
            JMClipboardMatch(albumId: "422866", kind: .url)
        )
    }

    func testStrictJMTokensCompactAndSeparated() {
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "JM123456"),
            JMClipboardMatch(albumId: "123456", kind: .jmToken)
        )
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "jm350000"),
            JMClipboardMatch(albumId: "350000", kind: .jmToken)
        )
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "Jm421926"),
            JMClipboardMatch(albumId: "421926", kind: .jmToken)
        )
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "车牌号：JM987654"),
            JMClipboardMatch(albumId: "987654", kind: .jmToken)
        )
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "推荐看 jm654321 很不错"),
            JMClipboardMatch(albumId: "654321", kind: .jmToken)
        )
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "JM 1502543"),
            JMClipboardMatch(albumId: "1502543", kind: .jmToken)
        )
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "jm: 421926"),
            JMClipboardMatch(albumId: "421926", kind: .jmToken)
        )
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "JM：40010"),
            JMClipboardMatch(albumId: "40010", kind: .jmToken)
        )
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "jm-12345678"),
            JMClipboardMatch(albumId: "12345678", kind: .jmToken)
        )
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "ＪＭ１５０２５４３"),
            JMClipboardMatch(albumId: "1502543", kind: .jmToken)
        )
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "ｊｍ ４２１９２６"),
            JMClipboardMatch(albumId: "421926", kind: .jmToken)
        )
    }

    // MARK: - 3. Five- to Eight-Digit Embedded & Scattered IDs

    func testFiveToEightDigitEmbeddedAndScatteredIDs() {
        // 5-digit (embedded & scattered with internal/trailing zeros)
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "@测试: 40010"),
            JMClipboardMatch(albumId: "40010", kind: .embeddedDigits)
        )
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "@测试: 40级010伤害"),
            JMClipboardMatch(albumId: "40010", kind: .scatteredDigits)
        )

        // 6-digit (embedded & scattered)
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "@测试: 421926"),
            JMClipboardMatch(albumId: "421926", kind: .embeddedDigits)
        )
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "@测试: 42级19拳26伤害"),
            JMClipboardMatch(albumId: "421926", kind: .scatteredDigits)
        )

        // 7-digit (embedded & scattered)
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "神作推荐 1502543 快去看"),
            JMClipboardMatch(albumId: "1502543", kind: .embeddedDigits)
        )
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "15个赞02条评论543次转发"),
            JMClipboardMatch(albumId: "1502543", kind: .scatteredDigits)
        )

        // 8-digit (embedded & scattered)
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "@测试: 12345678"),
            JMClipboardMatch(albumId: "12345678", kind: .embeddedDigits)
        )
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "@测试: 12级34拳5678伤害"),
            JMClipboardMatch(albumId: "12345678", kind: .scatteredDigits)
        )
    }

    // MARK: - 4. Author Prefixes, Normalization, Separators, Noise & Emotes

    func testAuthorPrefixStrippingAndChainedReplies() {
        // Chained reply headers
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "@User12: 回复 @Spark099: 40级010伤害"),
            JMClipboardMatch(albumId: "40010", kind: .scatteredDigits)
        )

        // Author handle starting with `jm` must NOT hijack body ID
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "@jm099: 1502543"),
            JMClipboardMatch(albumId: "1502543", kind: .embeddedDigits)
        )
        XCTAssertNil(JMClipboardParser.extractMatch(from: "@jm099: 666"))

        // Multi-line author mention headers
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "@Spark099\n1502543"),
            JMClipboardMatch(albumId: "1502543", kind: .embeddedDigits)
        )
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "@Spark099:\n12级\n48拳\n799伤害"),
            JMClipboardMatch(albumId: "1248799", kind: .scatteredDigits)
        )
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "@Spark099:\r\n12级\r\n48拳\r\n799伤害"),
            JMClipboardMatch(albumId: "1248799", kind: .scatteredDigits)
        )

        // Leading `@<digits>` on line 1 must NOT be stripped as a handle
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "@1502543\n很好看"),
            JMClipboardMatch(albumId: "1502543", kind: .embeddedDigits)
        )

        // Chat timestamp header line
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "张三 14:30\n1502543"),
            JMClipboardMatch(albumId: "1502543", kind: .embeddedDigits)
        )
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "@User12 12:30\n1502543"),
            JMClipboardMatch(albumId: "1502543", kind: .embeddedDigits)
        )
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "@A: jm1502543 12:30\n哈哈"),
            JMClipboardMatch(albumId: "1502543", kind: .jmToken)
        )

        // Inline ASCII mention
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "谢谢 @Spark099 分享 1502543"),
            JMClipboardMatch(albumId: "1502543", kind: .embeddedDigits)
        )
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "回复 @jm099 1502543"),
            JMClipboardMatch(albumId: "1502543", kind: .embeddedDigits)
        )
    }

    func testNormalizationSeparatorsNoiseAndEmotes() {
        // Full-width digits and zero-width characters
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "１５０２５４３"),
            JMClipboardMatch(albumId: "1502543", kind: .pureDigits)
        )
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "1\u{200B}502543"),
            JMClipboardMatch(albumId: "1502543", kind: .pureDigits)
        )
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "@测试: １２级４８拳７９９"),
            JMClipboardMatch(albumId: "1248799", kind: .scatteredDigits)
        )
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "@测试: 12\u{200C}级48\u{200D}拳799\u{FEFF}"),
            JMClipboardMatch(albumId: "1248799", kind: .scatteredDigits)
        )

        // Separator-only joins (Case A)
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "150 2543"),
            JMClipboardMatch(albumId: "1502543", kind: .scatteredDigits)
        )
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "12-48-799"),
            JMClipboardMatch(albumId: "1248799", kind: .scatteredDigits)
        )
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "12_48_799"),
            JMClipboardMatch(albumId: "1248799", kind: .scatteredDigits)
        )
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "12·48·799"),
            JMClipboardMatch(albumId: "1248799", kind: .scatteredDigits)
        )

        // Standalone 6-8 digit ID amidst smaller noise (Case C)
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "推荐1本 1502543，满分10分"),
            JMClipboardMatch(albumId: "1502543", kind: .embeddedDigits)
        )

        // Bracketed emotes containing non-digits are stripped while pure numeric brackets are preserved
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "@测试: 12级48拳799[2233娘_大哭]"),
            JMClipboardMatch(albumId: "1248799", kind: .scatteredDigits)
        )
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "推荐 [1502543] [doge]"),
            JMClipboardMatch(albumId: "1502543", kind: .embeddedDigits)
        )

        // Chinese price words (`元`/`块`) are NOT stripped (used in obfuscated comments)
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "花了12元买了48块零食共799元"),
            JMClipboardMatch(albumId: "1248799", kind: .scatteredDigits)
        )

        // Sentence-final ASCII period preserves trailing integer
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "@Spark099: 12级48拳799."),
            JMClipboardMatch(albumId: "1248799", kind: .scatteredDigits)
        )

        // Decimal currency amounts preceding an album ID must not swallow the following ID
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "¥12.50 1502543"),
            JMClipboardMatch(albumId: "1502543", kind: .embeddedDigits)
        )
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "$9.99 421926"),
            JMClipboardMatch(albumId: "421926", kind: .embeddedDigits)
        )

        // Emoji / UTF-16 surrogate pairs around handles and scattered digits
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "🔥12级的加里奥48拳799🔥"),
            JMClipboardMatch(albumId: "1248799", kind: .scatteredDigits)
        )
        XCTAssertEqual(
            JMClipboardParser.extractMatch(from: "@🔥火神099🔥: 12级的加里奥48拳799[钱]🔥"),
            JMClipboardMatch(albumId: "1248799", kind: .scatteredDigits)
        )
    }

    // MARK: - 5. Negative & False-Positive Protection

    func testRejectsEmptyZeroAndInvalidStrictInputs() {
        XCTAssertNil(JMClipboardParser.extractMatch(from: nil))
        XCTAssertNil(JMClipboardParser.extractMatch(from: ""))
        XCTAssertNil(JMClipboardParser.extractMatch(from: "   \n\t  "))
        XCTAssertNil(JMClipboardParser.extractMatch(from: "\u{200B}\u{200C}\u{FEFF}"))
        XCTAssertNil(JMClipboardParser.extractMatch(from: "0"))
        XCTAssertNil(JMClipboardParser.extractMatch(from: "000"))
        XCTAssertNil(JMClipboardParser.extractMatch(from: "JM0"))
        XCTAssertNil(JMClipboardParser.extractMatch(from: "JM3.0"))
        XCTAssertNil(JMClipboardParser.extractMatch(from: "0012345"))
        XCTAssertNil(JMClipboardParser.extractMatch(from: "@张三: 0012345"))
        XCTAssertNil(JMClipboardParser.extractMatch(from: "1234567890123"))
    }

    func testRejectsDatesTimesVersionsIPsCurrencyAndAlphanumericNoise() {
        XCTAssertNil(JMClipboardParser.extractMatch(from: "2026年11月"))
        XCTAssertNil(JMClipboardParser.extractMatch(from: "2026-01-01 12:30:00"))
        XCTAssertNil(JMClipboardParser.extractMatch(from: "14:30:22"))
        XCTAssertNil(JMClipboardParser.extractMatch(from: "abc123456"))
        XCTAssertNil(JMClipboardParser.extractMatch(from: "BV1xx411c7mD"))
        XCTAssertNil(JMClipboardParser.extractMatch(from: "UID123456"))
        XCTAssertNil(JMClipboardParser.extractMatch(from: "https://jm365.work/"))
        XCTAssertNil(JMClipboardParser.extractMatch(from: "https://jm18c.cc/"))
        XCTAssertNil(JMClipboardParser.extractMatch(from: "https://b23.tv/1234567"))
        XCTAssertNil(JMClipboardParser.extractMatch(from: "user123456@example.com"))
        XCTAssertNil(JMClipboardParser.extractMatch(from: "13800138000"))
        XCTAssertNil(JMClipboardParser.extractMatch(from: "138-0013-8000"))
        XCTAssertNil(JMClipboardParser.extractMatch(from: "010-12345678"))
        XCTAssertNil(JMClipboardParser.extractMatch(from: "192.168.1.1"))
        XCTAssertNil(JMClipboardParser.extractMatch(from: "3.14159"))
        XCTAssertNil(JMClipboardParser.extractMatch(from: "v2.1.13"))
        XCTAssertNil(JMClipboardParser.extractMatch(from: "¥1502543"))
        XCTAssertNil(JMClipboardParser.extractMatch(from: "¥12.50"))
        XCTAssertNil(JMClipboardParser.extractMatch(from: "$421926"))
    }

    func testRejectsShortCommentsSensitiveOTPsOrdersAndLongText() {
        // Short comments below 5-digit heuristic minimum (Stage 1a must NOT match after prefix stripping)
        XCTAssertNil(JMClipboardParser.extractMatch(from: "@张三: 666"))
        XCTAssertNil(JMClipboardParser.extractMatch(from: "@张三: 2333"))
        XCTAssertNil(JMClipboardParser.extractMatch(from: "@Spark099: 666"))
        XCTAssertNil(JMClipboardParser.extractMatch(from: "第1话 第23页"))

        // Sensitive OTP, order, banking, and phone keywords
        XCTAssertNil(JMClipboardParser.extractMatch(from: "【微信】您的验证码是 482916，5分钟内有效"))
        XCTAssertNil(JMClipboardParser.extractMatch(from: "订单号：1502543"))
        XCTAssertNil(JMClipboardParser.extractMatch(from: "快递单号 1502543"))
        XCTAssertNil(JMClipboardParser.extractMatch(from: "Your verification code is 482916"))
        XCTAssertNil(JMClipboardParser.extractMatch(from: "Your OTP is 482916"))
        XCTAssertNil(JMClipboardParser.extractMatch(from: "您的2FA安全验证代码为482916"))
        XCTAssertNil(JMClipboardParser.extractMatch(from: "手机号 1502543"))

        // Texts exceeding 500 characters are ignored by heuristic extraction
        let longText = String(repeating: "这是一段很长的普通文章内容", count: 40) + " 1502543"
        XCTAssertGreaterThan(longText.count, 500)
        XCTAssertNil(JMClipboardParser.extractMatch(from: longText))
    }

    // MARK: - 6. Shared Interface Contract

    func testExtractAlbumIdMirrorsExtractMatchAndKindRawValues() {
        let samples: [String?] = [
            "421926",
            "https://18comic.vip/album/123456/",
            "JM987654",
            "@发现老婆是变态，露出痞颜玩四爱: 1502543",
            "@！！！: 12级的加里奥48拳打出了799的高额伤害[钱]",
            "2026年11月",
            nil
        ]

        for sample in samples {
            XCTAssertEqual(
                JMClipboardParser.extractAlbumId(from: sample),
                JMClipboardParser.extractMatch(from: sample)?.albumId
            )
        }

        XCTAssertEqual(JMClipboardMatch.Kind.pureDigits.rawValue, "pureDigits")
        XCTAssertEqual(JMClipboardMatch.Kind.url.rawValue, "url")
        XCTAssertEqual(JMClipboardMatch.Kind.jmToken.rawValue, "jmToken")
        XCTAssertEqual(JMClipboardMatch.Kind.embeddedDigits.rawValue, "embeddedDigits")
        XCTAssertEqual(JMClipboardMatch.Kind.scatteredDigits.rawValue, "scatteredDigits")
    }
}
