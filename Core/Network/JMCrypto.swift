import Foundation
import CryptoKit
import CommonCrypto

public enum JMCryptoError: Error, LocalizedError, Sendable, Equatable {
    case invalidBase64
    case invalidKeyLength(Int)
    case invalidCiphertextLength(Int)
    case cryptorFailed(Int32)
    case invalidPadding
    case invalidUTF8

    public var errorDescription: String? {
        switch self {
        case .invalidBase64:
            return "Invalid Base64 string."
        case .invalidKeyLength(let length):
            return "Invalid AES-256 key length: \(length) bytes (expected \(kCCKeySizeAES256))."
        case .invalidCiphertextLength(let length):
            return "Invalid AES ciphertext length: \(length) bytes."
        case .cryptorFailed(let status):
            return "CommonCrypto CCCrypt failed with status \(status)."
        case .invalidPadding:
            return "Invalid AES block padding."
        case .invalidUTF8:
            return "Decrypted bytes are not valid UTF-8."
        }
    }
}

public enum JMCrypto {
    private struct DomainServerPayload: Decodable {
        let server: [String]?

        enum CodingKeys: String, CodingKey {
            case server = "Server"
        }
    }

    public static func md5Hex(_ string: String) -> String {
        md5Hex(Data(string.utf8))
    }

    public static func md5Hex(_ data: Data) -> String {
        let digest = Insecure.MD5.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func token(timestamp: Int, secret: String = JMConstants.appTokenSecret) -> String {
        md5Hex("\(timestamp)\(secret)")
    }

    public static func templateToken(timestamp: Int) -> String {
        token(timestamp: timestamp, secret: JMConstants.appTokenSecret2)
    }

    public static func tokenParam(timestamp: Int, version: String = JMConstants.appVersion) -> String {
        "\(timestamp),\(version)"
    }

    public static func decryptAES256ECB(data cipherData: Data, key: Data) throws -> Data {
        guard key.count == kCCKeySizeAES256 else {
            throw JMCryptoError.invalidKeyLength(key.count)
        }
        guard !cipherData.isEmpty, cipherData.count % kCCBlockSizeAES128 == 0 else {
            throw JMCryptoError.invalidCiphertextLength(cipherData.count)
        }

        let primary = performAES256ECB(
            operation: CCOperation(kCCDecrypt),
            options: CCOptions(kCCOptionECBMode | kCCOptionPKCS7Padding),
            input: cipherData,
            key: key
        )
        if primary.status == CCCryptorStatus(kCCSuccess) {
            // Modern CommonCrypto returns kCCSuccess with zero bytes stripped when pad byte is 0 or > 16.
            guard primary.data.count < cipherData.count else {
                throw JMCryptoError.invalidPadding
            }
            return primary.data
        }
        guard primary.status == CCCryptorStatus(kCCDecodeError) else {
            throw JMCryptoError.cryptorFailed(primary.status)
        }

        // Some endpoints emit non-PKCS#7 tail padding; fall back to raw block decryption
        // and trim by the trailing pad length byte (matches upstream `data_aes[:-data_aes[-1]]`).
        let fallback = performAES256ECB(
            operation: CCOperation(kCCDecrypt),
            options: CCOptions(kCCOptionECBMode),
            input: cipherData,
            key: key
        )
        guard fallback.status == CCCryptorStatus(kCCSuccess) else {
            throw JMCryptoError.cryptorFailed(fallback.status)
        }
        guard let lastByte = fallback.data.last else {
            throw JMCryptoError.invalidPadding
        }
        let padLen = Int(lastByte)
        guard (1...kCCBlockSizeAES128).contains(padLen), padLen <= fallback.data.count else {
            throw JMCryptoError.invalidPadding
        }
        return Data(fallback.data.dropLast(padLen))
    }

    public static func encryptAES256ECB(data plainData: Data, key: Data) throws -> Data {
        guard key.count == kCCKeySizeAES256 else {
            throw JMCryptoError.invalidKeyLength(key.count)
        }

        let result = performAES256ECB(
            operation: CCOperation(kCCEncrypt),
            options: CCOptions(kCCOptionECBMode | kCCOptionPKCS7Padding),
            input: plainData,
            key: key
        )
        guard result.status == CCCryptorStatus(kCCSuccess) else {
            throw JMCryptoError.cryptorFailed(result.status)
        }
        return result.data
    }

    public static func decryptAPIResponseData(
        _ base64String: String,
        timestamp: Int,
        secret: String = JMConstants.appDataSecret
    ) throws -> Data {
        let cipherData = try decodeBase64(base64String)
        let key = Data(md5Hex("\(timestamp)\(secret)").utf8)
        return try decryptAES256ECB(data: cipherData, key: key)
    }

    public static func decryptAPIResponseString(
        _ base64String: String,
        timestamp: Int,
        secret: String = JMConstants.appDataSecret
    ) throws -> String {
        let plainData = try decryptAPIResponseData(base64String, timestamp: timestamp, secret: secret)
        guard let string = String(data: plainData, encoding: .utf8) else {
            throw JMCryptoError.invalidUTF8
        }
        return string
    }

    public static func decryptDomainServerPayload(
        _ rawText: String,
        secret: String = JMConstants.domainServerSecret
    ) throws -> Data {
        let asciiPayload = String(rawText.drop(while: { !$0.isASCII || $0.isWhitespace || $0.isNewline }))
        let cipherData = try decodeBase64(asciiPayload)
        let key = Data(md5Hex(secret).utf8)
        return try decryptAES256ECB(data: cipherData, key: key)
    }

    public static func parseDomainServerPayload(
        _ rawText: String,
        secret: String = JMConstants.domainServerSecret
    ) throws -> [String] {
        let decryptedData = try decryptDomainServerPayload(rawText, secret: secret)
        guard let jsonText = String(data: decryptedData, encoding: .utf8) else {
            throw JMCryptoError.invalidUTF8
        }

        let trimmedJSON = String(jsonText.drop(while: { $0 == "\u{FEFF}" || $0.isWhitespace || $0.isNewline }))
        guard let jsonData = trimmedJSON.data(using: .utf8), !jsonData.isEmpty else {
            throw JMApiError.decodingFailed("Domain server payload JSON is empty.")
        }

        let decoded: DomainServerPayload
        do {
            decoded = try JSONDecoder().decode(DomainServerPayload.self, from: jsonData)
        } catch {
            throw JMApiError.decodingFailed("Failed to decode domain server payload: \(error.localizedDescription)")
        }

        guard let rawServers = decoded.server else {
            throw JMApiError.decodingFailed("Domain server payload is missing 'Server' list.")
        }

        var seen = Set<String>()
        var normalizedHosts: [String] = []
        for rawHost in rawServers {
            let host = JMIdentifier.normalizeDomain(rawHost)
            guard !host.isEmpty, seen.insert(host).inserted else { continue }
            normalizedHosts.append(host)
        }

        guard !normalizedHosts.isEmpty else {
            throw JMApiError.decodingFailed("Domain server payload 'Server' list is empty.")
        }

        return normalizedHosts
    }

    private static func decodeBase64(_ base64String: String) throws -> Data {
        let cleaned = base64String.filter { !$0.isWhitespace && !$0.isNewline }
        guard !cleaned.isEmpty,
              let decoded = Data(base64Encoded: cleaned),
              !decoded.isEmpty else {
            throw JMCryptoError.invalidBase64
        }
        return decoded
    }

    private static func performAES256ECB(
        operation: CCOperation,
        options: CCOptions,
        input: Data,
        key: Data
    ) -> (status: CCCryptorStatus, data: Data) {
        let bufferSize = input.count + kCCBlockSizeAES128
        var output = Data(count: bufferSize)
        var numBytesMoved = 0

        let status: CCCryptorStatus = key.withUnsafeBytes { keyBytes in
            output.withUnsafeMutableBytes { outputBytes in
                guard let keyBase = keyBytes.baseAddress,
                      let outputBase = outputBytes.baseAddress else {
                    return CCCryptorStatus(kCCParamError)
                }

                let invokeCrypt: (UnsafeRawPointer?) -> CCCryptorStatus = { inputBase in
                    CCCrypt(
                        operation,
                        CCAlgorithm(kCCAlgorithmAES),
                        options,
                        keyBase,
                        key.count,
                        nil,
                        inputBase,
                        input.count,
                        outputBase,
                        bufferSize,
                        &numBytesMoved
                    )
                }

                if input.isEmpty {
                    let emptyByte: UInt8 = 0
                    return withUnsafeBytes(of: emptyByte) { fallbackBytes in
                        invokeCrypt(fallbackBytes.baseAddress)
                    }
                }

                return input.withUnsafeBytes { inputBytes in
                    invokeCrypt(inputBytes.baseAddress)
                }
            }
        }

        guard status == CCCryptorStatus(kCCSuccess) else {
            return (status, Data())
        }
        output.count = numBytesMoved
        return (status, output)
    }
}
