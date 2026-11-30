import XCTest
import CommonCrypto
@testable import JMReader

final class JMCryptoTests: XCTestCase {
    func testMD5HexVectorsAndTokenHelpers() {
        XCTAssertEqual(JMCrypto.md5Hex(""), "d41d8cd98f00b204e9800998ecf8427e")
        XCTAssertEqual(JMCrypto.md5Hex(Data()), "d41d8cd98f00b204e9800998ecf8427e")

        XCTAssertEqual(JMCrypto.md5Hex("170056680518comicAPP"), "81498a20feea7fbb7149c637e49702e3")
        XCTAssertEqual(JMCrypto.md5Hex("1700566805185Hcomic3PAPP7R"), "cce2cb071cd0cf371a2e34fd5ad66fd6")
        XCTAssertEqual(JMCrypto.token(timestamp: 1700566805), "cce2cb071cd0cf371a2e34fd5ad66fd6")
        XCTAssertEqual(JMCrypto.md5Hex(Data("1700566805185Hcomic3PAPP7R".utf8)), "cce2cb071cd0cf371a2e34fd5ad66fd6")

        XCTAssertEqual(JMCrypto.md5Hex("170056680518comicAPPContent"), "68afe23a1ff9e7a3f9c0a846bbf87e6f")
        XCTAssertEqual(JMCrypto.templateToken(timestamp: 1700566805), "68afe23a1ff9e7a3f9c0a846bbf87e6f")

        XCTAssertEqual(JMCrypto.md5Hex("diosfjckwpqpdfjkvnqQjsik"), "6ae6b037507edb82ee4699827c4b4066")
        XCTAssertEqual(JMCrypto.tokenParam(timestamp: 1700566805), "1700566805,\(JMConstants.appVersion)")
        XCTAssertEqual(JMCrypto.tokenParam(timestamp: 1700566805, version: "1.6.3"), "1700566805,1.6.3")
    }

    func testAES256ECBPKCS7RoundTrips() throws {
        let key = Data(JMCrypto.md5Hex("1700566805\(JMConstants.appDataSecret)").utf8)
        XCTAssertEqual(key.count, kCCKeySizeAES256)

        let payloads: [Data] = [
            Data(),
            Data(repeating: 0x41, count: 15),
            Data(0..<16),
            Data(#"{"code":200,"title":"測試漫畫標題","tags":["中文","長篇","彩色"],"items":[1,2,3]}"#.utf8)
        ]

        for plain in payloads {
            let encrypted = try JMCrypto.encryptAES256ECB(data: plain, key: key)
            XCTAssertFalse(encrypted.isEmpty)
            XCTAssertEqual(encrypted.count % kCCBlockSizeAES128, 0)

            let decrypted = try JMCrypto.decryptAES256ECB(data: encrypted, key: key)
            XCTAssertEqual(decrypted, plain)
        }
    }

    func testAES256ECBValidationErrors() throws {
        let validKey = Data(JMCrypto.md5Hex("key-seed").utf8)
        let shortKey = Data(repeating: 0x01, count: 16)

        XCTAssertThrowsError(try JMCrypto.encryptAES256ECB(data: Data("abc".utf8), key: shortKey)) { error in
            XCTAssertEqual(error as? JMCryptoError, .invalidKeyLength(16))
        }
        XCTAssertThrowsError(try JMCrypto.decryptAES256ECB(data: Data(repeating: 0x00, count: 16), key: shortKey)) { error in
            XCTAssertEqual(error as? JMCryptoError, .invalidKeyLength(16))
        }
        XCTAssertThrowsError(try JMCrypto.decryptAES256ECB(data: Data(), key: validKey)) { error in
            XCTAssertEqual(error as? JMCryptoError, .invalidCiphertextLength(0))
        }
        XCTAssertThrowsError(try JMCrypto.decryptAES256ECB(data: Data(repeating: 0x00, count: 15), key: validKey)) { error in
            XCTAssertEqual(error as? JMCryptoError, .invalidCiphertextLength(15))
        }
    }

    func testCustomTailPaddingFallbackRecoversPlaintext() throws {
        let key = Data(JMCrypto.md5Hex("1763812800\(JMConstants.appDataSecret)").utf8)
        let expectedPlain = Data(#"{"id":43210}"#.utf8) // 12 bytes
        XCTAssertEqual(expectedPlain.count, 12)

        // Non-PKCS7 custom tail padding: [0x00, 0x00, 0x00, 0x04]
        var rawPadded = expectedPlain
        rawPadded.append(contentsOf: [0x00, 0x00, 0x00, 0x04])
        XCTAssertEqual(rawPadded.count, 16)

        let cipherData = try encryptRawAES256ECBNoPadding(plainData: rawPadded, key: key)
        let recovered = try JMCrypto.decryptAES256ECB(data: cipherData, key: key)
        XCTAssertEqual(recovered, expectedPlain)

        // Full 16-byte custom non-PKCS7 padding block ending in 0x10 -> empty plaintext
        let fullPadBlock = Data(0..<15) + Data([0x10])
        let fullPadCipher = try encryptRawAES256ECBNoPadding(plainData: fullPadBlock, key: key)
        XCTAssertEqual(try JMCrypto.decryptAES256ECB(data: fullPadCipher, key: key), Data())
    }

    func testInvalidTailPaddingThrowsInvalidPadding() throws {
        let key = Data(JMCrypto.md5Hex("1763812800\(JMConstants.appDataSecret)").utf8)

        for badPadByte: UInt8 in [0x00, 0x11, 0xFF] {
            var block = Data(repeating: 0x41, count: 15)
            block.append(badPadByte)
            let cipherData = try encryptRawAES256ECBNoPadding(plainData: block, key: key)

            XCTAssertThrowsError(try JMCrypto.decryptAES256ECB(data: cipherData, key: key)) { error in
                XCTAssertEqual(error as? JMCryptoError, .invalidPadding)
            }
        }
    }

    func testDecryptAPIResponseStringAndBase64Validation() throws {
        let ts = 1763812800
        let json = #"{"name":"測試作品","total_views":"12345"}"#
        let key = Data(JMCrypto.md5Hex("\(ts)\(JMConstants.appDataSecret)").utf8)
        let cipher = try JMCrypto.encryptAES256ECB(data: Data(json.utf8), key: key)
        let base64 = cipher.base64EncodedString()

        let decoded = try JMCrypto.decryptAPIResponseString(base64, timestamp: ts)
        XCTAssertEqual(decoded, json)

        let wrappedBase64 = " \n\(base64.prefix(16))\n\(base64.dropFirst(16))\r\n "
        let decodedWrapped = try JMCrypto.decryptAPIResponseString(wrappedBase64, timestamp: ts)
        XCTAssertEqual(decodedWrapped, json)

        for badInput in ["", "   \n\t ", "not-valid-base64!", "@@@"] {
            XCTAssertThrowsError(try JMCrypto.decryptAPIResponseData(badInput, timestamp: ts)) { error in
                XCTAssertEqual(error as? JMCryptoError, .invalidBase64)
            }
        }

        let invalidUTF8Bytes = Data([0xFF, 0xFE, 0x80, 0x81])
        let invalidUTF8Cipher = try JMCrypto.encryptAES256ECB(data: invalidUTF8Bytes, key: key)
        XCTAssertThrowsError(
            try JMCrypto.decryptAPIResponseString(invalidUTF8Cipher.base64EncodedString(), timestamp: ts)
        ) { error in
            XCTAssertEqual(error as? JMCryptoError, .invalidUTF8)
        }
    }

    func testDecryptAndParseDomainServerPayloadWithNonASCIIPrefix() throws {
        let payloadJSON = #"{"Server":["https://a.example.com/","b.example.com","https://A.example.com/path","  "]}"#
        let key = Data(JMCrypto.md5Hex(JMConstants.domainServerSecret).utf8)
        let encrypted = try JMCrypto.encryptAES256ECB(data: Data(payloadJSON.utf8), key: key)
        let rawText = "\u{FEFF}🔥測試" + encrypted.base64EncodedString() + "\n"

        let decryptedData = try JMCrypto.decryptDomainServerPayload(rawText)
        XCTAssertEqual(String(data: decryptedData, encoding: .utf8), payloadJSON)

        let domains = try JMCrypto.parseDomainServerPayload(rawText)
        XCTAssertEqual(domains, ["a.example.com", "b.example.com"])

        // Independent OpenSSL AES-256-ECB ciphertext for {"Server":["https://a.example.com/","b.example.com"]}
        let openSSLRawText = "\u{FEFF}🔥測試syXgbZzHtqyjvIx1jkMPjjkkts3zav2fQqnXGFoWAzCtop2XzGzTm7YgmpHEstVxnZTeoKOpbkIQcR+fceYnaQ=="
        XCTAssertEqual(try JMCrypto.parseDomainServerPayload(openSSLRawText), ["a.example.com", "b.example.com"])
    }

    func testParseDomainServerPayloadRejectsMissingOrEmptyServerList() throws {
        let key = Data(JMCrypto.md5Hex(JMConstants.domainServerSecret).utf8)

        for badJSON in [#"{"Other":["a.example.com"]}"#, #"{"Server":[]}"#, #"{"Server":["   "]}"#, "not-json"] {
            let encrypted = try JMCrypto.encryptAES256ECB(data: Data(badJSON.utf8), key: key)
            let rawText = "\u{FEFF}" + encrypted.base64EncodedString()
            XCTAssertThrowsError(try JMCrypto.parseDomainServerPayload(rawText))
        }
    }

    // MARK: - Helpers

    private func encryptRawAES256ECBNoPadding(plainData: Data, key: Data) throws -> Data {
        let bufferSize = plainData.count
        var out = Data(count: bufferSize)
        var moved = 0
        let status: CCCryptorStatus = key.withUnsafeBytes { keyBytes in
            plainData.withUnsafeBytes { inBytes in
                out.withUnsafeMutableBytes { outBytes in
                    CCCrypt(
                        CCOperation(kCCEncrypt),
                        CCAlgorithm(kCCAlgorithmAES),
                        CCOptions(kCCOptionECBMode),
                        keyBytes.baseAddress,
                        key.count,
                        nil,
                        inBytes.baseAddress,
                        plainData.count,
                        outBytes.baseAddress,
                        bufferSize,
                        &moved
                    )
                }
            }
        }
        XCTAssertEqual(status, CCCryptorStatus(kCCSuccess))
        out.count = moved
        return out
    }
}
