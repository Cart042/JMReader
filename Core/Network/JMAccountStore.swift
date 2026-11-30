import Foundation
import Security

public struct JMAccountSessionRecord: Codable, Sendable, Equatable {
    public let profile: JMUserProfile
    public let username: String
    public let savedPassword: String?
    public let jwtToken: String
    public let avsCookie: String
    public let sessionCookies: [String: String]
    public let updatedAt: Date

    public init(
        profile: JMUserProfile,
        username: String,
        savedPassword: String? = nil,
        jwtToken: String = "",
        avsCookie: String = "",
        sessionCookies: [String: String] = [:],
        updatedAt: Date = Date()
    ) {
        self.profile = profile
        self.username = username
        self.savedPassword = savedPassword
        self.jwtToken = jwtToken
        self.avsCookie = avsCookie
        self.sessionCookies = sessionCookies
        self.updatedAt = updatedAt
    }
}

public final class JMAccountStore: Sendable {
    public static let shared = JMAccountStore()

    private static let defaultServiceName = "com.jmcomic.JMReader.account"
    private static let accountKey = "session"
    private static let fallbackFileName = "account_session.json"
    internal static let fallbackFileWriteOptions: Data.WritingOptions = [
        .atomic,
        .completeFileProtectionUntilFirstUserAuthentication
    ]

    private let serviceName: String
    private let fallbackDirectoryURL: URL?
    private let lock = NSLock()
    private let keychainLoadHandler: (@Sendable (String) -> Data?)?
    private let keychainSaveHandler: (@Sendable (String, Data) -> OSStatus)?
    private let keychainDeleteHandler: (@Sendable (String) -> Void)?

    public init(
        serviceName: String = "com.jmcomic.JMReader.account",
        fallbackDirectoryURL: URL? = nil
    ) {
        self.serviceName = serviceName
        self.fallbackDirectoryURL = fallbackDirectoryURL
        self.keychainLoadHandler = nil
        self.keychainSaveHandler = nil
        self.keychainDeleteHandler = nil
    }

    internal init(
        serviceName: String = "com.jmcomic.JMReader.account",
        fallbackDirectoryURL: URL? = nil,
        keychainLoadHandler: (@Sendable (String) -> Data?)? = nil,
        keychainSaveHandler: (@Sendable (String, Data) -> OSStatus)? = nil,
        keychainDeleteHandler: (@Sendable (String) -> Void)? = nil
    ) {
        self.serviceName = serviceName
        self.fallbackDirectoryURL = fallbackDirectoryURL
        self.keychainLoadHandler = keychainLoadHandler
        self.keychainSaveHandler = keychainSaveHandler
        self.keychainDeleteHandler = keychainDeleteHandler
    }

    private var shouldUseKeychain: Bool {
        fallbackDirectoryURL == nil || serviceName != Self.defaultServiceName
    }

    public func loadSession() -> JMAccountSessionRecord? {
        lock.lock()
        defer { lock.unlock() }

        let decoder = JSONDecoder()
        let fileRecord: JMAccountSessionRecord? = loadFromFallbackFile().flatMap {
            try? decoder.decode(JMAccountSessionRecord.self, from: $0)
        }

        guard shouldUseKeychain else {
            return fileRecord
        }

        let keychainRecord: JMAccountSessionRecord? = loadFromKeychain().flatMap {
            try? decoder.decode(JMAccountSessionRecord.self, from: $0)
        }

        switch (keychainRecord, fileRecord) {
        case let (.some(kc), .some(file)):
            if fallbackDirectoryURL != nil {
                return file.updatedAt >= kc.updatedAt ? file : kc
            }
            return file.updatedAt > kc.updatedAt ? file : kc
        case let (.some(kc), .none):
            return kc
        case let (.none, .some(file)):
            return file
        case (.none, .none):
            return nil
        }
    }

    public func saveSession(_ record: JMAccountSessionRecord) throws {
        let data = try JSONEncoder().encode(record)

        lock.lock()
        defer { lock.unlock() }

        guard shouldUseKeychain else {
            try saveToFallbackFile(data)
            return
        }

        let keychainStatus = saveToKeychain(data)
        if keychainStatus != errSecSuccess {
            try saveToFallbackFile(data)
            deleteFromKeychain()
        } else if fallbackDirectoryURL != nil {
            try saveToFallbackFile(data)
        } else {
            removeFallbackFileIfPresent()
        }
    }

    public func clearSession() {
        lock.lock()
        defer { lock.unlock() }

        if shouldUseKeychain {
            deleteFromKeychain()
        }
        removeFallbackFileIfPresent()
    }

    // MARK: - Keychain Helpers

    private var baseKeychainQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: Self.accountKey
        ]
    }

    private func loadFromKeychain() -> Data? {
        if let keychainLoadHandler {
            return keychainLoadHandler(serviceName)
        }
        var query = baseKeychainQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else {
            return nil
        }
        return data
    }

    private func saveToKeychain(_ data: Data) -> OSStatus {
        if let keychainSaveHandler {
            return keychainSaveHandler(serviceName, data)
        }
        var addQuery = baseKeychainQuery
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

        let status = SecItemAdd(addQuery as CFDictionary, nil)
        if status == errSecDuplicateItem {
            let attributesToUpdate: [String: Any] = [
                kSecValueData as String: data
            ]
            return SecItemUpdate(baseKeychainQuery as CFDictionary, attributesToUpdate as CFDictionary)
        }
        return status
    }

    private func deleteFromKeychain() {
        if let keychainDeleteHandler {
            keychainDeleteHandler(serviceName)
            return
        }
        _ = SecItemDelete(baseKeychainQuery as CFDictionary)
    }

    // MARK: - Fallback File Helpers

    private func resolvedFallbackDirectoryURL() -> URL {
        if let fallbackDirectoryURL {
            return fallbackDirectoryURL
        }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return appSupport.appendingPathComponent("JMReader", isDirectory: true)
    }

    private func resolvedFallbackFileURL() -> URL {
        resolvedFallbackDirectoryURL().appendingPathComponent(Self.fallbackFileName, isDirectory: false)
    }

    private func loadFromFallbackFile() -> Data? {
        let fileURL = resolvedFallbackFileURL()
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return nil
        }
        return try? Data(contentsOf: fileURL)
    }

    private func saveToFallbackFile(_ data: Data) throws {
        let directoryURL = resolvedFallbackDirectoryURL()
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        var fileURL = directoryURL.appendingPathComponent(Self.fallbackFileName, isDirectory: false)
        try data.write(to: fileURL, options: Self.fallbackFileWriteOptions)
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        try? fileURL.setResourceValues(resourceValues)
    }

    private func removeFallbackFileIfPresent() {
        let fileURL = resolvedFallbackFileURL()
        if FileManager.default.fileExists(atPath: fileURL.path) {
            try? FileManager.default.removeItem(at: fileURL)
        }
    }
}
