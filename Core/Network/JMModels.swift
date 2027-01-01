import Foundation

// MARK: - HTTP Transport

public struct JMHTTPMetrics: Sendable, Equatable {
    public let connectMs: Double?
    public let ttfbMs: Double?
    public let totalMs: Double?
    public let networkProtocol: String?
    public let isReusedConnection: Bool

    public init(
        connectMs: Double? = nil,
        ttfbMs: Double? = nil,
        totalMs: Double? = nil,
        networkProtocol: String? = nil,
        isReusedConnection: Bool = false
    ) {
        self.connectMs = connectMs
        self.ttfbMs = ttfbMs
        self.totalMs = totalMs
        self.networkProtocol = networkProtocol
        self.isReusedConnection = isReusedConnection
    }
}

public protocol JMHTTPTransport: Sendable {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse)
    func dataWithMetrics(for request: URLRequest) async throws -> (Data, HTTPURLResponse, JMHTTPMetrics?)
}

public extension JMHTTPTransport {
    func dataWithMetrics(for request: URLRequest) async throws -> (Data, HTTPURLResponse, JMHTTPMetrics?) {
        let (data, response) = try await data(for: request)
        return (data, response, nil)
    }
}

private final class JMTaskMetricsCollector: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var collectedMetrics: JMHTTPMetrics?

    func snapshot() -> JMHTTPMetrics? {
        lock.lock()
        defer { lock.unlock() }
        return collectedMetrics
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didFinishCollecting metrics: URLSessionTaskMetrics
    ) {
        let parsed = Self.extractMetrics(from: metrics)
        lock.lock()
        collectedMetrics = parsed
        lock.unlock()
    }

    private static func extractMetrics(from taskMetrics: URLSessionTaskMetrics) -> JMHTTPMetrics? {
        let transactions = taskMetrics.transactionMetrics
        let selectedMetric = transactions.last(where: { $0.resourceFetchType == .networkLoad })
            ?? transactions.last(where: { $0.resourceFetchType != .localCache })
            ?? transactions.last
        guard let metric = selectedMetric else {
            let duration = taskMetrics.taskInterval.duration
            guard duration.isFinite, duration >= 0 else { return nil }
            return JMHTTPMetrics(totalMs: duration * 1000.0)
        }

        let isReused = metric.isReusedConnection

        let connectMs: Double?
        if isReused {
            connectMs = 0
        } else {
            var connectSeconds = 0.0
            var hasConnectTiming = false
            if let dnsStart = metric.domainLookupStartDate, let dnsEnd = metric.domainLookupEndDate {
                let delta = dnsEnd.timeIntervalSince(dnsStart)
                if delta.isFinite, delta >= 0 {
                    connectSeconds += delta
                    hasConnectTiming = true
                }
            }
            // URLSessionTaskTransactionMetrics.connectEndDate includes TLS handshake completion.
            if let tcpStart = metric.connectStartDate, let tcpEnd = metric.connectEndDate {
                let delta = tcpEnd.timeIntervalSince(tcpStart)
                if delta.isFinite, delta >= 0 {
                    connectSeconds += delta
                    hasConnectTiming = true
                }
            } else if let tlsStart = metric.secureConnectionStartDate, let tlsEnd = metric.secureConnectionEndDate {
                let delta = tlsEnd.timeIntervalSince(tlsStart)
                if delta.isFinite, delta >= 0 {
                    connectSeconds += delta
                    hasConnectTiming = true
                }
            }
            connectMs = hasConnectTiming ? connectSeconds * 1000.0 : nil
        }

        let ttfbMs: Double?
        if let responseStart = metric.responseStartDate {
            if let requestEnd = metric.requestEndDate {
                let delta = responseStart.timeIntervalSince(requestEnd)
                if delta.isFinite, delta >= 0 {
                    ttfbMs = delta * 1000.0
                } else if let requestStart = metric.requestStartDate {
                    let startDelta = responseStart.timeIntervalSince(requestStart)
                    ttfbMs = (startDelta.isFinite && startDelta >= 0) ? startDelta * 1000.0 : nil
                } else {
                    ttfbMs = nil
                }
            } else if let requestStart = metric.requestStartDate {
                let startDelta = responseStart.timeIntervalSince(requestStart)
                ttfbMs = (startDelta.isFinite && startDelta >= 0) ? startDelta * 1000.0 : nil
            } else {
                ttfbMs = nil
            }
        } else {
            ttfbMs = nil
        }

        let totalMs: Double?
        if let fetchStart = metric.fetchStartDate, let responseEnd = metric.responseEndDate {
            let delta = responseEnd.timeIntervalSince(fetchStart)
            if delta.isFinite, delta >= 0 {
                totalMs = delta * 1000.0
            } else {
                let duration = taskMetrics.taskInterval.duration
                totalMs = (duration.isFinite && duration >= 0) ? duration * 1000.0 : nil
            }
        } else {
            let duration = taskMetrics.taskInterval.duration
            totalMs = (duration.isFinite && duration >= 0) ? duration * 1000.0 : nil
        }

        return JMHTTPMetrics(
            connectMs: connectMs,
            ttfbMs: ttfbMs,
            totalMs: totalMs,
            networkProtocol: metric.networkProtocolName,
            isReusedConnection: isReused
        )
    }
}

public struct URLSessionHTTPTransport: JMHTTPTransport, Sendable {
    public static let defaultSession: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.httpMaximumConnectionsPerHost = 12
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 60
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        return URLSession(configuration: configuration)
    }()

    private let session: URLSession

    /// Creates an HTTP transport backed by `session`.
    /// - Note: `dataWithMetrics(for:)` expects `session.delegateQueue` to be serial (as in `defaultSession`
    ///   and standard `URLSession(configuration:)`) so `urlSession(_:task:didFinishCollecting:)` completes
    ///   before `session.data(for:delegate:)` resumes. With a concurrent custom `delegateQueue`, `metrics`
    ///   may safely degrade to `nil` and callers fall back to wall-clock timing.
    public init(session: URLSession = URLSessionHTTPTransport.defaultSession) {
        self.session = session
    }

    public func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw JMApiError.nonHTTPResponse
        }
        return (data, httpResponse)
    }

    public func dataWithMetrics(for request: URLRequest) async throws -> (Data, HTTPURLResponse, JMHTTPMetrics?) {
        let collector = JMTaskMetricsCollector()
        let (data, response) = try await session.data(for: request, delegate: collector)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw JMApiError.nonHTTPResponse
        }
        return (data, httpResponse, collector.snapshot())
    }
}

// MARK: - Query Options

public enum JMSortOrder: String, Codable, Sendable, CaseIterable {
    case latest = "mr"
    case views = "mv"
    case pictures = "mp"
    case likes = "tf"
    case monthlyRanking = "mv_m"
    case weeklyRanking = "mv_w"
    case dailyRanking = "mv_t"
}

public enum JMTimeRange: String, Codable, Sendable, CaseIterable, Identifiable {
    case all = "a"
    case today = "t"
    case week = "w"
    case month = "m"

    public var id: String { rawValue }

    public var displayTitle: String {
        switch self {
        case .all:
            return "全部"
        case .today:
            return "今日"
        case .week:
            return "本周"
        case .month:
            return "本月"
        }
    }
}

public enum JMSearchScope: Int, CaseIterable, Codable, Sendable, Identifiable {
    case all = 0
    case title = 1
    case author = 2
    case tag = 3
    case actor = 4

    public var id: Int { rawValue }

    public var displayTitle: String {
        switch self {
        case .all:
            return "全文"
        case .title:
            return "作品"
        case .author:
            return "作者"
        case .tag:
            return "标签"
        case .actor:
            return "角色"
        }
    }
}

// MARK: - Identifier & Version Utilities

public enum JMIdentifier {
    public static func parse(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw JMApiError.invalidIdentifier(raw)
        }

        if trimmed.allSatisfy({ $0.isASCII && $0.isNumber }) {
            return trimmed
        }

        let lower = trimmed.lowercased()
        if lower.hasPrefix("jm") {
            let suffix = String(trimmed.dropFirst(2))
            if !suffix.isEmpty, suffix.allSatisfy({ $0.isASCII && $0.isNumber }) {
                return suffix
            }
        }

        let patterns = [
            #"(?:photos?|albums?)/(\d+)"#,
            #"(?:[?&#]|^)id=(\d+)"#
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                let nsRange = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
                if let match = regex.firstMatch(in: trimmed, options: [], range: nsRange),
                   match.numberOfRanges > 1,
                   let range = Range(match.range(at: 1), in: trimmed) {
                    let digits = String(trimmed[range])
                    if !digits.isEmpty {
                        return digits
                    }
                }
            }
        }

        throw JMApiError.invalidIdentifier(raw)
    }

    public static func normalizeDomain(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return "" }

        let lower = value.lowercased()
        if lower.hasPrefix("https://") {
            value = String(value.dropFirst("https://".count))
        } else if lower.hasPrefix("http://") {
            value = String(value.dropFirst("http://".count))
        } else if value.hasPrefix("//") {
            value = String(value.drop(while: { $0 == "/" }))
        }

        if let endIndex = value.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) {
            value = String(value[..<endIndex])
        }

        return value
            .trimmingCharacters(in: CharacterSet(charactersIn: "/").union(.whitespacesAndNewlines))
            .lowercased()
    }

    public static func compareVersions(_ lhs: String, _ rhs: String) -> Int {
        func parse(_ version: String) -> [Int] {
            version
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .split(separator: ".", omittingEmptySubsequences: false)
                .map { segment in
                    let digits = segment.prefix(while: { $0.isASCII && $0.isNumber })
                    return Int(digits) ?? 0
                }
        }

        let lhsParts = parse(lhs)
        let rhsParts = parse(rhs)
        let count = max(lhsParts.count, rhsParts.count)

        for idx in 0..<count {
            let left = idx < lhsParts.count ? lhsParts[idx] : 0
            let right = idx < rhsParts.count ? rhsParts[idx] : 0
            if left < right { return -1 }
            if left > right { return 1 }
        }
        return 0
    }
}

// MARK: - API Errors

public enum JMApiError: Error, LocalizedError, Sendable, Equatable {
    case invalidIdentifier(String)
    case invalidURL(String)
    case nonHTTPResponse
    case httpStatus(Int, domain: String, message: String?)
    case apiError(code: Int, message: String)
    case emptyResponseData
    case nonJSONResponse(domain: String, preview: String)
    case decodingFailed(String)
    case allDomainsFailed(lastError: String)

    public var errorDescription: String? {
        switch self {
        case let .invalidIdentifier(raw):
            return "Invalid JM identifier: \(raw)"
        case let .invalidURL(urlString):
            return "Invalid URL: \(urlString)"
        case .nonHTTPResponse:
            return "Received non-HTTP response"
        case let .httpStatus(code, domain, message):
            if let message, !message.isEmpty {
                return "HTTP \(code) from \(domain): \(message)"
            }
            return "HTTP \(code) from \(domain)"
        case let .apiError(code, message):
            return "API error (\(code)): \(message)"
        case .emptyResponseData:
            return "API response data is empty"
        case let .nonJSONResponse(domain, preview):
            return "Non-JSON response from \(domain): \(preview)"
        case let .decodingFailed(reason):
            return "Decoding failed: \(reason)"
        case let .allDomainsFailed(lastError):
            return "All API domains failed. Last error: \(lastError)"
        }
    }
}

// MARK: - Tolerant JSON Decoding Helpers

private struct JMLossyString: Decodable {
    let value: String

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let str = try? container.decode(String.self) {
            self.value = str
        } else if let intVal = try? container.decode(Int.self) {
            self.value = String(intVal)
        } else if let doubleVal = try? container.decode(Double.self) {
            self.value = String(doubleVal)
        } else if let boolVal = try? container.decode(Bool.self) {
            self.value = boolVal ? "true" : "false"
        } else {
            throw DecodingError.typeMismatch(
                String.self,
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Expected scalar convertible to String")
            )
        }
    }
}

internal enum JMJSONDecode {
    static func string<K: CodingKey>(in container: KeyedDecodingContainer<K>, forKey key: K) -> String? {
        guard container.contains(key), (try? container.decodeNil(forKey: key)) != true else {
            return nil
        }
        return (try? container.decode(JMLossyString.self, forKey: key))?.value
    }

    static func int<K: CodingKey>(in container: KeyedDecodingContainer<K>, forKey key: K) -> Int? {
        guard container.contains(key), (try? container.decodeNil(forKey: key)) != true else {
            return nil
        }
        if let intVal = try? container.decode(Int.self, forKey: key) {
            return intVal
        }
        if let strVal = try? container.decode(String.self, forKey: key) {
            let trimmed = strVal.trimmingCharacters(in: .whitespacesAndNewlines)
            if let parsed = Int(trimmed) {
                return parsed
            }
            if let dbl = Double(trimmed), dbl.isFinite {
                return Int(dbl)
            }
        }
        if let dblVal = try? container.decode(Double.self, forKey: key), dblVal.isFinite {
            return Int(dblVal)
        }
        return nil
    }

    static func double<K: CodingKey>(in container: KeyedDecodingContainer<K>, forKey key: K) -> Double? {
        guard container.contains(key), (try? container.decodeNil(forKey: key)) != true else {
            return nil
        }
        if let intVal = try? container.decode(Int.self, forKey: key) {
            return Double(intVal)
        }
        if let dblVal = try? container.decode(Double.self, forKey: key), dblVal.isFinite {
            return dblVal
        }
        if let strVal = try? container.decode(String.self, forKey: key) {
            let trimmed = strVal.trimmingCharacters(in: .whitespacesAndNewlines)
            if let parsed = Double(trimmed), parsed.isFinite {
                return parsed
            }
        }
        return nil
    }

    static func bool<K: CodingKey>(in container: KeyedDecodingContainer<K>, forKey key: K) -> Bool? {
        guard container.contains(key), (try? container.decodeNil(forKey: key)) != true else {
            return nil
        }
        if let boolVal = try? container.decode(Bool.self, forKey: key) {
            return boolVal
        }
        if let intVal = try? container.decode(Int.self, forKey: key) {
            return intVal != 0
        }
        if let strVal = try? container.decode(String.self, forKey: key) {
            let lower = strVal.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if ["1", "true", "yes"].contains(lower) { return true }
            if ["0", "false", "no", ""].contains(lower) { return false }
        }
        return nil
    }

    static func stringArray<K: CodingKey>(
        in container: KeyedDecodingContainer<K>,
        forKey key: K,
        splitSingleString: Bool
    ) -> [String] {
        guard container.contains(key), (try? container.decodeNil(forKey: key)) != true else {
            return []
        }
        if let items = try? container.decode([JMLossyString].self, forKey: key) {
            return items
                .map { $0.value.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }
        if let rawString = try? container.decode(String.self, forKey: key) {
            if splitSingleString {
                let separators = CharacterSet(charactersIn: ",").union(.whitespacesAndNewlines)
                return rawString
                    .components(separatedBy: separators)
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
            }
            let trimmed = rawString.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? [] : [trimmed]
        }
        return []
    }

    static func lossyArray<T: Decodable, K: CodingKey>(
        _ type: T.Type,
        in container: KeyedDecodingContainer<K>,
        forKey key: K
    ) -> [T]? {
        guard container.contains(key), (try? container.decodeNil(forKey: key)) != true else {
            return nil
        }
        if let exact = try? container.decode([T].self, forKey: key) {
            return exact
        }
        guard var unkeyed = try? container.nestedUnkeyedContainer(forKey: key) else {
            return nil
        }
        var items: [T] = []
        while !unkeyed.isAtEnd {
            if let value = try? unkeyed.decode(T.self) {
                items.append(value)
            } else {
                _ = try? unkeyed.decode(JMDiscardValue.self)
            }
        }
        return items
    }

    static func lossyUnkeyedArray<T: Decodable>(_ type: T.Type, from decoder: any Decoder) -> [T]? {
        guard var unkeyed = try? decoder.unkeyedContainer() else {
            return nil
        }
        var items: [T] = []
        while !unkeyed.isAtEnd {
            if let value = try? unkeyed.decode(T.self) {
                items.append(value)
            } else {
                _ = try? unkeyed.decode(JMDiscardValue.self)
            }
        }
        return items
    }
}

internal struct JMLossyArray<Element: Decodable>: Decodable {
    let elements: [Element]

    init(from decoder: any Decoder) throws {
        var unkeyed = try decoder.unkeyedContainer()
        var items: [Element] = []
        while !unkeyed.isAtEnd {
            if let value = try? unkeyed.decode(Element.self) {
                items.append(value)
            } else {
                _ = try? unkeyed.decode(JMDiscardValue.self)
            }
        }
        self.elements = items
    }
}

private struct JMDiscardValue: Decodable {
    init(from decoder: any Decoder) throws {
        if var array = try? decoder.unkeyedContainer() {
            while !array.isAtEnd {
                _ = try? array.decode(JMDiscardValue.self)
            }
        } else if let dict = try? decoder.container(keyedBy: AnyCodingKey.self) {
            for key in dict.allKeys {
                _ = try? dict.decode(JMDiscardValue.self, forKey: key)
            }
        } else {
            _ = try? decoder.singleValueContainer()
        }
    }

    private struct AnyCodingKey: CodingKey {
        let stringValue: String
        let intValue: Int?

        init?(stringValue: String) {
            self.stringValue = stringValue
            self.intValue = nil
        }

        init?(intValue: Int) {
            self.stringValue = String(intValue)
            self.intValue = intValue
        }
    }
}

// MARK: - API Models

public struct JMApiEnvelope: Decodable, Sendable, Equatable {
    public let code: Int
    public let data: String?
    public let errorMsg: String?

    private enum CodingKeys: String, CodingKey {
        case code
        case data
        case errorMsg
        case msg
        case info
    }

    public init(code: Int, data: String? = nil, errorMsg: String? = nil) {
        self.code = code
        self.data = data
        self.errorMsg = errorMsg
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard let decodedCode = JMJSONDecode.int(in: container, forKey: .code) else {
            throw DecodingError.keyNotFound(
                CodingKeys.code,
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Missing or non-integer envelope code")
            )
        }
        self.code = decodedCode

        if !container.contains(.data) || (try? container.decodeNil(forKey: .data)) == true {
            self.data = nil
        } else if let strData = try? container.decode(String.self, forKey: .data) {
            self.data = strData
        } else if (try? container.nestedUnkeyedContainer(forKey: .data)) != nil {
            self.data = nil
        } else {
            self.data = nil
        }

        let candidates = [
            JMJSONDecode.string(in: container, forKey: .errorMsg),
            JMJSONDecode.string(in: container, forKey: .msg),
            JMJSONDecode.string(in: container, forKey: .info)
        ].compactMap { $0 }
        self.errorMsg = candidates.first(where: { !$0.isEmpty }) ?? candidates.first
    }
}

public struct JMImageShunt: Codable, Sendable, Equatable, Identifiable {
    public var id: Int { key }
    public let key: Int
    public let title: String

    private enum CodingKeys: String, CodingKey {
        case key
        case id
        case value
        case title
        case name
    }

    public init(key: Int, title: String) {
        self.key = key
        self.title = title
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard let decodedKey = JMJSONDecode.int(in: container, forKey: .key)
            ?? JMJSONDecode.int(in: container, forKey: .id)
            ?? JMJSONDecode.int(in: container, forKey: .value) else {
            throw DecodingError.keyNotFound(
                CodingKeys.key,
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Missing or non-integer image shunt key"
                )
            )
        }
        self.key = decodedKey
        let decodedTitle = JMJSONDecode.string(in: container, forKey: .title)
            ?? JMJSONDecode.string(in: container, forKey: .name)
            ?? ""
        self.title = decodedTitle.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(key, forKey: .key)
        try container.encode(title, forKey: .title)
    }
}

public struct JMSetting: Codable, Sendable, Equatable {
    public let jm3Version: String?
    public let imgHost: String?
    public let logoPath: String?
    public let mainWebHost: String?
    public let appShunts: [JMImageShunt]

    private enum CodingKeys: String, CodingKey {
        case jm3Version = "jm3_version"
        case imgHost = "img_host"
        case logoPath = "logo_path"
        case mainWebHost = "main_web_host"
        case appShunts = "app_shunts"
    }

    public init(
        jm3Version: String? = nil,
        imgHost: String? = nil,
        logoPath: String? = nil,
        mainWebHost: String? = nil,
        appShunts: [JMImageShunt] = []
    ) {
        self.jm3Version = jm3Version
        self.imgHost = imgHost
        self.logoPath = logoPath
        self.mainWebHost = mainWebHost
        self.appShunts = appShunts
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.jm3Version = JMJSONDecode.string(in: container, forKey: .jm3Version)
        self.imgHost = JMJSONDecode.string(in: container, forKey: .imgHost)
        self.logoPath = JMJSONDecode.string(in: container, forKey: .logoPath)
        self.mainWebHost = JMJSONDecode.string(in: container, forKey: .mainWebHost)
        self.appShunts = JMJSONDecode.lossyArray(JMImageShunt.self, in: container, forKey: .appShunts) ?? []
    }
}

public struct JMCategoryRef: Codable, Sendable, Equatable {
    public let id: String?
    public let title: String?

    private enum CodingKeys: String, CodingKey {
        case id
        case title
    }

    public init(id: String? = nil, title: String? = nil) {
        self.id = id
        self.title = title
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = JMJSONDecode.string(in: container, forKey: .id)
        self.title = JMJSONDecode.string(in: container, forKey: .title)
    }
}

public struct JMAlbumSummary: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let author: String
    public let description: String
    public let image: String
    public let category: JMCategoryRef?
    public let categorySub: JMCategoryRef?
    public let tags: [String]

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case author
        case description
        case image
        case category
        case categorySub = "category_sub"
        case tags
    }

    public init(
        id: String,
        name: String,
        author: String = "",
        description: String = "",
        image: String = "",
        category: JMCategoryRef? = nil,
        categorySub: JMCategoryRef? = nil,
        tags: [String] = []
    ) {
        self.id = id
        self.name = name
        self.author = author
        self.description = description
        self.image = image
        self.category = category
        self.categorySub = categorySub
        self.tags = tags
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard let decodedId = JMJSONDecode.string(in: container, forKey: .id), !decodedId.isEmpty else {
            throw DecodingError.keyNotFound(
                CodingKeys.id,
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Missing album summary id")
            )
        }
        self.id = decodedId.trimmingCharacters(in: .whitespacesAndNewlines)
        self.name = (JMJSONDecode.string(in: container, forKey: .name) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let authors = JMJSONDecode.stringArray(in: container, forKey: .author, splitSingleString: false)
        self.author = authors.joined(separator: ", ")

        self.description = JMJSONDecode.string(in: container, forKey: .description) ?? ""
        self.image = JMJSONDecode.string(in: container, forKey: .image) ?? ""
        self.category = try? container.decodeIfPresent(JMCategoryRef.self, forKey: .category)
        self.categorySub = try? container.decodeIfPresent(JMCategoryRef.self, forKey: .categorySub)
        self.tags = JMJSONDecode.stringArray(in: container, forKey: .tags, splitSingleString: true)
    }
}

public struct JMChapterSummary: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let sort: Int
    public let name: String
    public let sortOrder: Double?

    private enum CodingKeys: String, CodingKey {
        case id
        case sort
        case name
    }

    public init(id: String, sort: Int, name: String, sortOrder: Double? = nil) {
        self.id = id
        self.sort = sort
        self.name = name
        self.sortOrder = sortOrder
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard let decodedId = JMJSONDecode.string(in: container, forKey: .id), !decodedId.isEmpty else {
            throw DecodingError.keyNotFound(
                CodingKeys.id,
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Missing chapter summary id")
            )
        }
        self.id = decodedId.trimmingCharacters(in: .whitespacesAndNewlines)
        if let parsedSortOrder = JMJSONDecode.double(in: container, forKey: .sort) {
            self.sortOrder = parsedSortOrder
            self.sort = Int(parsedSortOrder)
        } else {
            self.sortOrder = nil
            self.sort = JMJSONDecode.int(in: container, forKey: .sort) ?? 1
        }
        self.name = (JMJSONDecode.string(in: container, forKey: .name) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        if let sortOrder, sortOrder != Double(sort) {
            try container.encode(sortOrder, forKey: .sort)
        } else {
            try container.encode(sort, forKey: .sort)
        }
        try container.encode(name, forKey: .name)
    }

    public static func == (lhs: JMChapterSummary, rhs: JMChapterSummary) -> Bool {
        lhs.id == rhs.id
            && lhs.sort == rhs.sort
            && lhs.name == rhs.name
            && (lhs.sortOrder ?? Double(lhs.sort)) == (rhs.sortOrder ?? Double(rhs.sort))
    }
}

public struct JMAlbumDetail: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let authors: [String]
    public let description: String
    public let totalViews: String
    public let likes: String
    public let commentTotal: Int
    public let pageCount: Int
    public let addTime: Int?
    public let seriesId: String
    public let tags: [String]
    public let works: [String]
    public let actors: [String]
    public let chapters: [JMChapterSummary]
    public let relatedList: [JMAlbumSummary]
    public let isFavorite: Bool
    public let isLiked: Bool

    public var primaryAuthor: String {
        authors.first ?? JMConstants.defaultAuthor
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case authors = "author"
        case description
        case totalViews = "total_views"
        case likes
        case commentTotal = "comment_total"
        case pageCount = "total_photos"
        case addTime = "addtime"
        case seriesId = "series_id"
        case tags
        case works
        case actors
        case chapters = "series"
        case relatedList = "related_list"
        case isFavorite = "is_favorite"
        case isLiked = "liked"
    }

    public init(
        id: String,
        name: String,
        authors: [String] = [],
        description: String = "",
        totalViews: String = "0",
        likes: String = "0",
        commentTotal: Int = 0,
        pageCount: Int = 0,
        addTime: Int? = nil,
        seriesId: String = "0",
        tags: [String] = [],
        works: [String] = [],
        actors: [String] = [],
        chapters: [JMChapterSummary] = [],
        relatedList: [JMAlbumSummary] = [],
        isFavorite: Bool = false,
        isLiked: Bool = false
    ) {
        self.id = id
        self.name = name
        self.authors = authors
        self.description = description
        self.totalViews = totalViews
        self.likes = likes
        self.commentTotal = commentTotal
        self.pageCount = pageCount
        self.addTime = addTime
        self.seriesId = seriesId
        self.tags = tags
        self.works = works
        self.actors = actors
        self.chapters = chapters
        self.relatedList = relatedList
        self.isFavorite = isFavorite
        self.isLiked = isLiked
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard let decodedId = JMJSONDecode.string(in: container, forKey: .id), !decodedId.isEmpty else {
            throw DecodingError.keyNotFound(
                CodingKeys.id,
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Missing album detail id")
            )
        }
        let cleanId = decodedId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanName = (JMJSONDecode.string(in: container, forKey: .name) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        self.id = cleanId
        self.name = cleanName
        self.authors = JMJSONDecode.stringArray(in: container, forKey: .authors, splitSingleString: false)
        self.description = (JMJSONDecode.string(in: container, forKey: .description) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.totalViews = JMJSONDecode.string(in: container, forKey: .totalViews) ?? "0"
        self.likes = JMJSONDecode.string(in: container, forKey: .likes) ?? "0"
        self.commentTotal = JMJSONDecode.int(in: container, forKey: .commentTotal) ?? 0
        self.pageCount = JMJSONDecode.int(in: container, forKey: .pageCount) ?? 0
        self.addTime = JMJSONDecode.int(in: container, forKey: .addTime)

        let rawSeriesId = JMJSONDecode.string(in: container, forKey: .seriesId)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.seriesId = (rawSeriesId?.isEmpty == false) ? rawSeriesId! : "0"

        self.tags = JMJSONDecode.stringArray(in: container, forKey: .tags, splitSingleString: true)
        self.works = JMJSONDecode.stringArray(in: container, forKey: .works, splitSingleString: false)
        self.actors = JMJSONDecode.stringArray(in: container, forKey: .actors, splitSingleString: false)

        let rawSeries = JMJSONDecode.lossyArray(JMChapterSummary.self, in: container, forKey: .chapters) ?? []
        if rawSeries.isEmpty {
            self.chapters = [
                JMChapterSummary(id: cleanId, sort: 1, name: cleanName.isEmpty ? "第1話" : cleanName)
            ]
        } else {
            var seenIds = Set<String>()
            var indexedUnique: [(offset: Int, chapter: JMChapterSummary)] = []
            indexedUnique.reserveCapacity(rawSeries.count)
            for (offset, chapter) in rawSeries.enumerated() where seenIds.insert(chapter.id).inserted {
                indexedUnique.append((offset, chapter))
            }
            indexedUnique.sort { lhs, rhs in
                let leftKey = lhs.chapter.sortOrder ?? .infinity
                let rightKey = rhs.chapter.sortOrder ?? .infinity
                if leftKey != rightKey {
                    return leftKey < rightKey
                }
                return lhs.offset < rhs.offset
            }
            self.chapters = indexedUnique.map(\.chapter)
        }

        self.relatedList = JMJSONDecode.lossyArray(JMAlbumSummary.self, in: container, forKey: .relatedList) ?? []
        self.isFavorite = JMJSONDecode.bool(in: container, forKey: .isFavorite) ?? false
        self.isLiked = JMJSONDecode.bool(in: container, forKey: .isLiked) ?? false
    }
}

public struct JMSearchPage: Codable, Sendable, Equatable {
    public let searchQuery: String
    public let total: Int
    public let page: Int
    public let redirectAid: String?
    public let items: [JMAlbumSummary]
    public let redirectedAlbum: JMAlbumDetail?

    public var pageCount: Int {
        guard total > 0 else { return 0 }
        return (total + JMConstants.searchPageSize - 1) / JMConstants.searchPageSize
    }

    private enum CodingKeys: String, CodingKey {
        case searchQuery = "search_query"
        case total
        case page
        case redirectAid = "redirect_aid"
        case items = "content"
        case redirectedAlbum = "redirected_album"
    }

    public init(
        searchQuery: String,
        total: Int,
        page: Int,
        redirectAid: String?,
        items: [JMAlbumSummary],
        redirectedAlbum: JMAlbumDetail? = nil
    ) {
        self.searchQuery = searchQuery
        self.total = total
        self.page = page
        self.redirectAid = redirectAid
        self.items = items
        self.redirectedAlbum = redirectedAlbum
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.searchQuery = JMJSONDecode.string(in: container, forKey: .searchQuery) ?? ""
        self.total = JMJSONDecode.int(in: container, forKey: .total) ?? 0
        self.page = JMJSONDecode.int(in: container, forKey: .page) ?? 1

        if let rawRedirect = JMJSONDecode.string(in: container, forKey: .redirectAid)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !rawRedirect.isEmpty {
            self.redirectAid = rawRedirect
        } else {
            self.redirectAid = nil
        }

        self.items = JMJSONDecode.lossyArray(JMAlbumSummary.self, in: container, forKey: .items) ?? []
        self.redirectedAlbum = try? container.decodeIfPresent(JMAlbumDetail.self, forKey: .redirectedAlbum)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(searchQuery, forKey: .searchQuery)
        try container.encode(total, forKey: .total)
        try container.encode(page, forKey: .page)
        try container.encodeIfPresent(redirectAid, forKey: .redirectAid)
        try container.encode(items, forKey: .items)
        try container.encodeIfPresent(redirectedAlbum, forKey: .redirectedAlbum)
    }
}

public struct JMChapterDetail: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let seriesId: String
    public let sort: Int
    public let images: [String]
    public let series: [JMChapterSummary]
    public let tags: [String]
    public let isFavorite: Bool
    public let isLiked: Bool

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case seriesId = "series_id"
        case albumId = "album_id"
        case sort
        case images
        case series
        case tags
        case isFavorite = "is_favorite"
        case isLiked = "liked"
    }

    public init(
        id: String,
        name: String,
        seriesId: String = "0",
        sort: Int = 1,
        images: [String] = [],
        series: [JMChapterSummary] = [],
        tags: [String] = [],
        isFavorite: Bool = false,
        isLiked: Bool = false
    ) {
        self.id = id
        self.name = name
        self.seriesId = seriesId
        self.sort = sort
        self.images = images
        self.series = series
        self.tags = tags
        self.isFavorite = isFavorite
        self.isLiked = isLiked
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard let decodedId = JMJSONDecode.string(in: container, forKey: .id), !decodedId.isEmpty else {
            throw DecodingError.keyNotFound(
                CodingKeys.id,
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Missing chapter detail id")
            )
        }
        let cleanId = decodedId.trimmingCharacters(in: .whitespacesAndNewlines)
        self.id = cleanId
        self.name = (JMJSONDecode.string(in: container, forKey: .name) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let resolvedSeriesId = JMJSONDecode.string(in: container, forKey: .seriesId)
            ?? JMJSONDecode.string(in: container, forKey: .albumId)
            ?? "0"
        let trimmedSeriesId = resolvedSeriesId.trimmingCharacters(in: .whitespacesAndNewlines)
        self.seriesId = trimmedSeriesId.isEmpty ? "0" : trimmedSeriesId

        let decodedSeries = JMJSONDecode.lossyArray(JMChapterSummary.self, in: container, forKey: .series) ?? []
        self.series = decodedSeries

        if let matched = decodedSeries.first(where: {
            $0.id == cleanId || (Int($0.id) != nil && Int($0.id) == Int(cleanId))
        }) {
            self.sort = matched.sort
        } else if let directSort = JMJSONDecode.int(in: container, forKey: .sort) {
            self.sort = directSort
        } else {
            self.sort = 1
        }

        self.images = JMJSONDecode.stringArray(in: container, forKey: .images, splitSingleString: false)
        self.tags = JMJSONDecode.stringArray(in: container, forKey: .tags, splitSingleString: true)
        self.isFavorite = JMJSONDecode.bool(in: container, forKey: .isFavorite) ?? false
        self.isLiked = JMJSONDecode.bool(in: container, forKey: .isLiked) ?? false
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(seriesId, forKey: .seriesId)
        try container.encode(sort, forKey: .sort)
        try container.encode(images, forKey: .images)
        try container.encode(series, forKey: .series)
        try container.encode(tags, forKey: .tags)
        try container.encode(isFavorite, forKey: .isFavorite)
        try container.encode(isLiked, forKey: .isLiked)
    }
}

// MARK: - Account, Favorites & Watch History Models

public enum JMFavoriteSortOrder: String, Codable, Sendable, CaseIterable, Identifiable {
    case favoriteTime = "mr"
    case updateTime = "mp"

    public var id: String { rawValue }

    public var displayTitle: String {
        switch self {
        case .favoriteTime:
            return "最新收藏"
        case .updateTime:
            return "最近更新"
        }
    }
}

public struct JMUserProfile: Codable, Sendable, Equatable {
    public let uid: String
    public let username: String
    public let email: String
    public let photo: String
    public let isVip: Bool
    public let coin: Int
    public let exp: Int
    public let nextLevelExp: Int
    public let level: Int
    public let levelName: String
    public let gender: String
    public let albumFavorites: Int
    public let albumFavoritesMax: Int
    public let jwtToken: String
    public let sessionId: String

    private enum CodingKeys: String, CodingKey {
        case uid
        case id
        case username
        case email
        case photo
        case isVipSnake = "is_vip"
        case isVipCamel = "isVip"
        case coin
        case exp
        case nextLevelExp
        case nextLevelExpSnake = "next_level_exp"
        case level
        case levelNameSnake = "level_name"
        case levelNameCamel = "levelName"
        case gender
        case albumFavoritesSnake = "album_favorites"
        case albumFavoritesCamel = "albumFavorites"
        case albumFavoritesMaxSnake = "album_favorites_max"
        case albumFavoritesMaxCamel = "albumFavoritesMax"
        case jwttoken
        case jwtTokenSnake = "jwt_token"
        case jwtTokenUpper = "JWT_TOKEN"
        case jwtTokenCamel = "jwtToken"
        case s
        case avsUpper = "AVS"
        case avsLower = "avs"
        case sessionId
    }

    public init(
        uid: String,
        username: String,
        email: String = "",
        photo: String = "",
        isVip: Bool = false,
        coin: Int = 0,
        exp: Int = 0,
        nextLevelExp: Int = 0,
        level: Int = 0,
        levelName: String = "",
        gender: String = "",
        albumFavorites: Int = 0,
        albumFavoritesMax: Int = 0,
        jwtToken: String = "",
        sessionId: String = ""
    ) {
        self.uid = uid
        self.username = username
        self.email = email
        self.photo = photo
        self.isVip = isVip
        self.coin = coin
        self.exp = exp
        self.nextLevelExp = nextLevelExp
        self.level = level
        self.levelName = levelName
        self.gender = gender
        self.albumFavorites = albumFavorites
        self.albumFavoritesMax = albumFavoritesMax
        self.jwtToken = jwtToken
        self.sessionId = sessionId
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        let decodedUid = [
            JMJSONDecode.string(in: container, forKey: .uid),
            JMJSONDecode.string(in: container, forKey: .id)
        ]
        .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
        .first { !$0.isEmpty }

        guard let resolvedUid = decodedUid else {
            throw DecodingError.keyNotFound(
                CodingKeys.uid,
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Missing user uid")
            )
        }

        self.uid = resolvedUid
        self.username = (JMJSONDecode.string(in: container, forKey: .username) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.email = (JMJSONDecode.string(in: container, forKey: .email) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.photo = (JMJSONDecode.string(in: container, forKey: .photo) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.isVip = JMJSONDecode.bool(in: container, forKey: .isVipSnake)
            ?? JMJSONDecode.bool(in: container, forKey: .isVipCamel)
            ?? false
        self.coin = JMJSONDecode.int(in: container, forKey: .coin) ?? 0
        self.exp = JMJSONDecode.int(in: container, forKey: .exp) ?? 0
        self.nextLevelExp = JMJSONDecode.int(in: container, forKey: .nextLevelExp)
            ?? JMJSONDecode.int(in: container, forKey: .nextLevelExpSnake)
            ?? 0
        self.level = JMJSONDecode.int(in: container, forKey: .level) ?? 0
        self.levelName = (JMJSONDecode.string(in: container, forKey: .levelNameSnake)
            ?? JMJSONDecode.string(in: container, forKey: .levelNameCamel)
            ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.gender = (JMJSONDecode.string(in: container, forKey: .gender) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.albumFavorites = JMJSONDecode.int(in: container, forKey: .albumFavoritesSnake)
            ?? JMJSONDecode.int(in: container, forKey: .albumFavoritesCamel)
            ?? 0
        self.albumFavoritesMax = JMJSONDecode.int(in: container, forKey: .albumFavoritesMaxSnake)
            ?? JMJSONDecode.int(in: container, forKey: .albumFavoritesMaxCamel)
            ?? 0

        let decodedJWT = [
            JMJSONDecode.string(in: container, forKey: .jwttoken),
            JMJSONDecode.string(in: container, forKey: .jwtTokenSnake),
            JMJSONDecode.string(in: container, forKey: .jwtTokenUpper),
            JMJSONDecode.string(in: container, forKey: .jwtTokenCamel)
        ]
        .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
        .first { !$0.isEmpty }
        self.jwtToken = decodedJWT ?? ""

        let decodedSession = [
            JMJSONDecode.string(in: container, forKey: .s),
            JMJSONDecode.string(in: container, forKey: .avsUpper),
            JMJSONDecode.string(in: container, forKey: .avsLower),
            JMJSONDecode.string(in: container, forKey: .sessionId)
        ]
        .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
        .first { !$0.isEmpty }
        self.sessionId = decodedSession ?? ""
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(uid, forKey: .uid)
        try container.encode(username, forKey: .username)
        try container.encode(email, forKey: .email)
        try container.encode(photo, forKey: .photo)
        try container.encode(isVip, forKey: .isVipSnake)
        try container.encode(coin, forKey: .coin)
        try container.encode(exp, forKey: .exp)
        try container.encode(nextLevelExp, forKey: .nextLevelExp)
        try container.encode(level, forKey: .level)
        try container.encode(levelName, forKey: .levelNameSnake)
        try container.encode(gender, forKey: .gender)
        try container.encode(albumFavorites, forKey: .albumFavoritesSnake)
        try container.encode(albumFavoritesMax, forKey: .albumFavoritesMaxSnake)
        try container.encode(jwtToken, forKey: .jwttoken)
        try container.encode(sessionId, forKey: .s)
    }

    public func updatingSession(jwtToken: String? = nil, sessionId: String? = nil) -> JMUserProfile {
        JMUserProfile(
            uid: uid,
            username: username,
            email: email,
            photo: photo,
            isVip: isVip,
            coin: coin,
            exp: exp,
            nextLevelExp: nextLevelExp,
            level: level,
            levelName: levelName,
            gender: gender,
            albumFavorites: albumFavorites,
            albumFavoritesMax: albumFavoritesMax,
            jwtToken: jwtToken ?? self.jwtToken,
            sessionId: sessionId ?? self.sessionId
        )
    }
}

public struct JMFavoriteFolder: Codable, Sendable, Equatable, Hashable, Identifiable {
    public let id: String
    public let name: String

    private enum CodingKeys: String, CodingKey {
        case fidUpper = "FID"
        case fidLower = "fid"
        case id
        case name
    }

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedId = [
            JMJSONDecode.string(in: container, forKey: .fidUpper),
            JMJSONDecode.string(in: container, forKey: .fidLower),
            JMJSONDecode.string(in: container, forKey: .id)
        ]
        .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
        .first { !$0.isEmpty }

        guard let resolvedId = decodedId else {
            throw DecodingError.keyNotFound(
                CodingKeys.id,
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Missing favorite folder id")
            )
        }

        self.id = resolvedId
        self.name = (JMJSONDecode.string(in: container, forKey: .name) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .fidUpper)
        try container.encode(name, forKey: .name)
    }
}

public struct JMFavoritePage: Codable, Sendable, Equatable {
    public let items: [JMAlbumSummary]
    public let folders: [JMFavoriteFolder]
    public let total: Int
    public let count: Int
    public let page: Int
    public let hasMore: Bool

    private enum CodingKeys: String, CodingKey {
        case list
        case items
        case content
        case folderList = "folder_list"
        case folders
        case total
        case count
        case page
        case hasMore
        case hasMoreSnake = "has_more"
    }

    public init(
        items: [JMAlbumSummary] = [],
        folders: [JMFavoriteFolder] = [],
        total: Int = 0,
        count: Int = 0,
        page: Int = 1,
        hasMore: Bool = false
    ) {
        self.items = items
        self.folders = folders
        self.total = total
        self.count = count
        self.page = page
        self.hasMore = hasMore
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        let decodedItems = JMJSONDecode.lossyArray(JMAlbumSummary.self, in: container, forKey: .list)
            ?? JMJSONDecode.lossyArray(JMAlbumSummary.self, in: container, forKey: .items)
            ?? JMJSONDecode.lossyArray(JMAlbumSummary.self, in: container, forKey: .content)
            ?? []
        let decodedFolders = JMJSONDecode.lossyArray(JMFavoriteFolder.self, in: container, forKey: .folderList)
            ?? JMJSONDecode.lossyArray(JMFavoriteFolder.self, in: container, forKey: .folders)
            ?? []
        let decodedTotal = JMJSONDecode.int(in: container, forKey: .total) ?? decodedItems.count
        let decodedCount = JMJSONDecode.int(in: container, forKey: .count) ?? decodedItems.count
        let decodedPage = max(1, JMJSONDecode.int(in: container, forKey: .page) ?? 1)
        let decodedHasMore = JMJSONDecode.bool(in: container, forKey: .hasMore)
            ?? JMJSONDecode.bool(in: container, forKey: .hasMoreSnake)
            ?? Self.computeHasMore(
                itemCount: decodedItems.count,
                total: decodedTotal,
                count: decodedCount,
                page: decodedPage
            )

        self.items = decodedItems
        self.folders = decodedFolders
        self.total = decodedTotal
        self.count = decodedCount
        self.page = decodedPage
        self.hasMore = decodedHasMore
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(items, forKey: .items)
        try container.encode(folders, forKey: .folders)
        try container.encode(total, forKey: .total)
        try container.encode(count, forKey: .count)
        try container.encode(page, forKey: .page)
        try container.encode(hasMore, forKey: .hasMore)
    }

    public static func computeHasMore(itemCount: Int, total: Int, count: Int, page: Int) -> Bool {
        guard itemCount > 0 else { return false }
        let currentPage = max(1, page)
        if total <= 0 {
            return count > 0 ? itemCount >= count : itemCount >= 20
        }
        if currentPage == 1 {
            return itemCount < total
        }
        if count > itemCount {
            return (currentPage - 1) * count + itemCount < total
        }
        if currentPage * itemCount >= total {
            return false
        }
        if total > 20, itemCount < 20, (currentPage - 1) * 20 + itemCount >= total {
            return false
        }
        return true
    }
}

public enum JMFavoriteToggleAction: String, Codable, Sendable, Equatable {
    case added = "add"
    case removed = "remove"
    case unknown = ""
}

public struct JMFavoriteToggleResult: Codable, Sendable, Equatable {
    public let status: String
    public let action: JMFavoriteToggleAction
    public let message: String
    public let isSuccess: Bool

    private enum CodingKeys: String, CodingKey {
        case status
        case action
        case type
        case message
        case msg
        case errorMsg
        case isSuccess
        case isSuccessSnake = "is_success"
    }

    public init(
        status: String = "ok",
        action: JMFavoriteToggleAction = .unknown,
        message: String = "",
        isSuccess: Bool = true
    ) {
        self.status = status
        self.action = action
        self.message = message
        self.isSuccess = isSuccess
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedStatus = (JMJSONDecode.string(in: container, forKey: .status) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let rawAction = (JMJSONDecode.string(in: container, forKey: .action)
            ?? JMJSONDecode.string(in: container, forKey: .type)
            ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let decodedAction = JMFavoriteToggleAction(rawValue: rawAction) ?? .unknown

        let decodedMessage = [
            JMJSONDecode.string(in: container, forKey: .message),
            JMJSONDecode.string(in: container, forKey: .msg),
            JMJSONDecode.string(in: container, forKey: .errorMsg)
        ]
        .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
        .first { !$0.isEmpty } ?? ""

        let normalizedStatus = decodedStatus.lowercased()
        let inferredSuccess = ["ok", "success", "1", "true"].contains(normalizedStatus)
            || (normalizedStatus.isEmpty && decodedAction != .unknown)
        let decodedSuccess = JMJSONDecode.bool(in: container, forKey: .isSuccess)
            ?? JMJSONDecode.bool(in: container, forKey: .isSuccessSnake)
            ?? inferredSuccess

        self.status = decodedStatus
        self.action = decodedAction
        self.message = decodedMessage
        self.isSuccess = decodedSuccess
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(status, forKey: .status)
        try container.encode(action.rawValue, forKey: .action)
        try container.encode(message, forKey: .message)
        try container.encode(isSuccess, forKey: .isSuccess)
    }
}

public struct JMWatchHistoryPage: Codable, Sendable, Equatable {
    public let items: [JMAlbumSummary]
    public let total: Int
    public let page: Int

    private enum CodingKeys: String, CodingKey {
        case list
        case items
        case content
        case total
        case page
    }

    public init(
        items: [JMAlbumSummary] = [],
        total: Int = 0,
        page: Int = 1
    ) {
        self.items = items
        self.total = total
        self.page = page
    }

    public init(from decoder: any Decoder) throws {
        if let bareArray = JMJSONDecode.lossyUnkeyedArray(JMAlbumSummary.self, from: decoder) {
            self.items = bareArray
            self.total = bareArray.count
            self.page = 1
            return
        }

        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedItems = JMJSONDecode.lossyArray(JMAlbumSummary.self, in: container, forKey: .list)
            ?? JMJSONDecode.lossyArray(JMAlbumSummary.self, in: container, forKey: .items)
            ?? JMJSONDecode.lossyArray(JMAlbumSummary.self, in: container, forKey: .content)
            ?? []
        let decodedTotal = JMJSONDecode.int(in: container, forKey: .total) ?? decodedItems.count
        let decodedPage = max(1, JMJSONDecode.int(in: container, forKey: .page) ?? 1)

        self.items = decodedItems
        self.total = decodedTotal
        self.page = decodedPage
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(items, forKey: .items)
        try container.encode(total, forKey: .total)
        try container.encode(page, forKey: .page)
    }
}

// MARK: - Daily Check-In Models

public struct JMDailyRecordDay: Codable, Sendable, Equatable, Hashable {
    public let date: String
    /// `true` = signed in, `false` = missed past day, `nil` = today (not yet checked in) or future day.
    public let signed: Bool?
    public let bonus: Bool

    private enum CodingKeys: String, CodingKey {
        case date
        case signed
        case bonus
    }

    public init(date: String, signed: Bool? = nil, bonus: Bool = false) {
        self.date = date
        self.signed = signed
        self.bonus = bonus
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.date = (JMJSONDecode.string(in: container, forKey: .date) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.signed = JMJSONDecode.bool(in: container, forKey: .signed)
        self.bonus = JMJSONDecode.bool(in: container, forKey: .bonus) ?? false
    }

    public var dayNumber: Int? {
        let trimmed = date.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let direct = Int(trimmed) {
            return direct
        }
        let separators = CharacterSet(charactersIn: "-/. ")
        if let lastToken = trimmed.components(separatedBy: separators).last(where: { !$0.isEmpty }),
           let parsed = Int(lastToken) {
            return parsed
        }
        return nil
    }
}

public struct JMDailyCheckInInfo: Codable, Sendable, Equatable {
    public static let serverTimeZone: TimeZone = TimeZone(identifier: "Asia/Taipei")
        ?? TimeZone(secondsFromGMT: 8 * 3600)
        ?? .current

    public let dailyId: String
    public let eventName: String
    public let currentProgress: String
    public let threeDaysCoin: Int
    public let threeDaysExp: Int
    public let sevenDaysCoin: Int
    public let sevenDaysExp: Int
    public let backgroundPC: String
    public let backgroundPhone: String
    public let record: [[JMDailyRecordDay]]
    public let makeupUsed: Int
    public let makeupLimit: Int
    public let makeupAvailable: Bool

    private enum CodingKeys: String, CodingKey {
        case dailyId = "daily_id"
        case eventName = "event_name"
        case currentProgress
        case currentProgressSnake = "current_progress"
        case threeDaysCoin = "three_days_coin"
        case threeDaysExp = "three_days_exp"
        case sevenDaysCoin = "seven_days_coin"
        case sevenDaysExp = "seven_days_exp"
        case backgroundPC = "background_pc"
        case backgroundPhone = "background_phone"
        case record
        case makeupUsed = "makeup_used"
        case makeupLimit = "makeup_limit"
        case makeupAvailable = "makeup_available"
    }

    public init(
        dailyId: String,
        eventName: String = "",
        currentProgress: String = "",
        threeDaysCoin: Int = 0,
        threeDaysExp: Int = 0,
        sevenDaysCoin: Int = 0,
        sevenDaysExp: Int = 0,
        backgroundPC: String = "",
        backgroundPhone: String = "",
        record: [[JMDailyRecordDay]] = [],
        makeupUsed: Int = 0,
        makeupLimit: Int = 0,
        makeupAvailable: Bool = false
    ) {
        self.dailyId = dailyId
        self.eventName = eventName
        self.currentProgress = currentProgress
        self.threeDaysCoin = threeDaysCoin
        self.threeDaysExp = threeDaysExp
        self.sevenDaysCoin = sevenDaysCoin
        self.sevenDaysExp = sevenDaysExp
        self.backgroundPC = backgroundPC
        self.backgroundPhone = backgroundPhone
        self.record = record
        self.makeupUsed = makeupUsed
        self.makeupLimit = makeupLimit
        self.makeupAvailable = makeupAvailable
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.dailyId = (JMJSONDecode.string(in: container, forKey: .dailyId) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.eventName = (JMJSONDecode.string(in: container, forKey: .eventName) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.currentProgress = (JMJSONDecode.string(in: container, forKey: .currentProgress)
            ?? JMJSONDecode.string(in: container, forKey: .currentProgressSnake)
            ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.threeDaysCoin = JMJSONDecode.int(in: container, forKey: .threeDaysCoin) ?? 0
        self.threeDaysExp = JMJSONDecode.int(in: container, forKey: .threeDaysExp) ?? 0
        self.sevenDaysCoin = JMJSONDecode.int(in: container, forKey: .sevenDaysCoin) ?? 0
        self.sevenDaysExp = JMJSONDecode.int(in: container, forKey: .sevenDaysExp) ?? 0
        self.backgroundPC = (JMJSONDecode.string(in: container, forKey: .backgroundPC) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.backgroundPhone = (JMJSONDecode.string(in: container, forKey: .backgroundPhone) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if let nested = try? container.decodeIfPresent([[JMDailyRecordDay]].self, forKey: .record) {
            self.record = nested
        } else if let flat = try? container.decodeIfPresent([JMDailyRecordDay].self, forKey: .record), !flat.isEmpty {
            self.record = [flat]
        } else {
            self.record = []
        }

        self.makeupUsed = JMJSONDecode.int(in: container, forKey: .makeupUsed) ?? 0
        self.makeupLimit = JMJSONDecode.int(in: container, forKey: .makeupLimit) ?? 0
        self.makeupAvailable = JMJSONDecode.bool(in: container, forKey: .makeupAvailable) ?? false
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(dailyId, forKey: .dailyId)
        try container.encode(eventName, forKey: .eventName)
        try container.encode(currentProgress, forKey: .currentProgress)
        try container.encode(threeDaysCoin, forKey: .threeDaysCoin)
        try container.encode(threeDaysExp, forKey: .threeDaysExp)
        try container.encode(sevenDaysCoin, forKey: .sevenDaysCoin)
        try container.encode(sevenDaysExp, forKey: .sevenDaysExp)
        try container.encode(backgroundPC, forKey: .backgroundPC)
        try container.encode(backgroundPhone, forKey: .backgroundPhone)
        try container.encode(record, forKey: .record)
        try container.encode(makeupUsed, forKey: .makeupUsed)
        try container.encode(makeupLimit, forKey: .makeupLimit)
        try container.encode(makeupAvailable, forKey: .makeupAvailable)
    }

    public var allDays: [JMDailyRecordDay] {
        record.flatMap { $0 }
    }

    public var signedDaysCount: Int {
        allDays.filter { $0.signed == true }.count
    }

    public var missedDaysCount: Int {
        allDays.filter { $0.signed == false }.count
    }

    public var progressFraction: Double {
        let cleaned = currentProgress
            .replacingOccurrences(of: "%", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let raw = Double(cleaned), raw.isFinite else {
            return 0
        }
        let normalized = raw > 1.0 ? (raw / 100.0) : max(0.0, raw)
        return min(max(normalized, 0.0), 1.0)
    }

    public static func todayDayNumber(
        referenceDate: Date = Date(),
        timeZone: TimeZone = JMDailyCheckInInfo.serverTimeZone
    ) -> Int {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar.component(.day, from: referenceDate)
    }

    public static func serverDateKey(
        referenceDate: Date = Date(),
        timeZone: TimeZone = JMDailyCheckInInfo.serverTimeZone
    ) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let comps = calendar.dateComponents([.year, .month, .day], from: referenceDate)
        let y = comps.year ?? 1970
        let m = comps.month ?? 1
        let d = comps.day ?? 1
        return String(format: "%04d-%02d-%02d", y, m, d)
    }

    public func isTodayCheckedIn(
        referenceDate: Date = Date(),
        timeZone: TimeZone = JMDailyCheckInInfo.serverTimeZone
    ) -> Bool {
        let today = Self.todayDayNumber(referenceDate: referenceDate, timeZone: timeZone)
        return allDays.first(where: { $0.dayNumber == today })?.signed == true
    }
}

public enum JMDailyCheckInOutcome: String, Codable, Sendable, Equatable {
    case checkedIn
    case alreadyCheckedIn
}

public struct JMDailyCheckInResult: Codable, Sendable, Equatable {
    /// Aligned with JMComic-Crawler-Python's `DAILY_ALREADY_CHECKED_IN_KEYWORDS`.
    public static let alreadyCheckedInKeywords: [String] = [
        "今天已經簽到過了",
        "今天已经签到过了",
        "已完成打卡",
        "今天已经签到",
        "今日已完成",
        "已簽到",
        "簽到過",
        "已完成",
        "已签到",
        "签到过",
        "已经签到",
        "已打卡"
    ]

    public let outcome: JMDailyCheckInOutcome
    public let message: String
    public let confirmedByServerMessage: Bool

    public init(
        outcome: JMDailyCheckInOutcome,
        message: String,
        confirmedByServerMessage: Bool = true
    ) {
        self.outcome = outcome
        self.message = message
        self.confirmedByServerMessage = confirmedByServerMessage
    }

    public var isAlreadyCheckedIn: Bool {
        outcome == .alreadyCheckedIn
    }

    public static func matchesAlreadyCheckedIn(_ message: String) -> Bool {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return alreadyCheckedInKeywords.contains { trimmed.contains($0) }
    }
}

// MARK: - Discovery Models

public struct JMCategoryItem: Codable, Sendable, Equatable, Identifiable, Hashable {
    public let id: String
    public let name: String
    public let slug: String
    public let totalAlbums: Int

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case title
        case slug
        case totalAlbums = "total_albums"
        case totalAlbumsCamel = "totalAlbums"
        case total
    }

    public init(
        id: String,
        name: String,
        slug: String,
        totalAlbums: Int = 0
    ) {
        self.id = id
        self.name = name
        self.slug = slug
        self.totalAlbums = totalAlbums
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        let rawId = JMJSONDecode.string(in: container, forKey: .id)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let rawSlug = JMJSONDecode.string(in: container, forKey: .slug)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let rawName = (JMJSONDecode.string(in: container, forKey: .name)
            ?? JMJSONDecode.string(in: container, forKey: .title)
            ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let resolvedId = !rawId.isEmpty ? rawId : (!rawSlug.isEmpty ? rawSlug : rawName)
        guard !resolvedId.isEmpty else {
            throw DecodingError.keyNotFound(
                CodingKeys.id,
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Missing category id")
            )
        }

        self.id = resolvedId
        self.name = rawName.isEmpty ? resolvedId : rawName
        self.slug = rawSlug.isEmpty ? resolvedId : rawSlug
        self.totalAlbums = JMJSONDecode.int(in: container, forKey: .totalAlbums)
            ?? JMJSONDecode.int(in: container, forKey: .totalAlbumsCamel)
            ?? JMJSONDecode.int(in: container, forKey: .total)
            ?? 0
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(slug, forKey: .slug)
        try container.encode(totalAlbums, forKey: .totalAlbums)
    }
}

public struct JMCategoryBlock: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let title: String
    public let tags: [String]

    private enum CodingKeys: String, CodingKey {
        case id
        case title
        case name
        case tags
        case content
    }

    private struct TagObject: Decodable {
        let name: String?
        let title: String?
    }

    public init(id: String, title: String, tags: [String] = []) {
        self.id = id
        self.title = title
        self.tags = tags
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedTitle = (JMJSONDecode.string(in: container, forKey: .title)
            ?? JMJSONDecode.string(in: container, forKey: .name)
            ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        var decodedTags = JMJSONDecode.stringArray(in: container, forKey: .tags, splitSingleString: false)
        if decodedTags.isEmpty {
            decodedTags = JMJSONDecode.stringArray(in: container, forKey: .content, splitSingleString: false)
        }
        if decodedTags.isEmpty {
            let objects = JMJSONDecode.lossyArray(TagObject.self, in: container, forKey: .content)
                ?? JMJSONDecode.lossyArray(TagObject.self, in: container, forKey: .tags)
                ?? []
            decodedTags = objects
                .compactMap { ($0.name ?? $0.title)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }

        var seen = Set<String>()
        let uniqueTags = decodedTags.filter { seen.insert($0).inserted }

        let rawId = JMJSONDecode.string(in: container, forKey: .id)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !rawId.isEmpty {
            self.id = rawId
        } else if !decodedTitle.isEmpty {
            self.id = decodedTitle
        } else if !uniqueTags.isEmpty {
            self.id = uniqueTags.joined(separator: "|")
        } else {
            self.id = UUID().uuidString
        }

        self.title = decodedTitle
        self.tags = uniqueTags
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(title, forKey: .title)
        try container.encode(tags, forKey: .tags)
    }
}

public struct JMCategoriesResponse: Codable, Sendable, Equatable {
    public let categories: [JMCategoryItem]
    public let blocks: [JMCategoryBlock]

    private enum CodingKeys: String, CodingKey {
        case categories
        case category
        case blocks
    }

    public init(categories: [JMCategoryItem] = [], blocks: [JMCategoryBlock] = []) {
        self.categories = categories
        self.blocks = blocks
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.categories = JMJSONDecode.lossyArray(JMCategoryItem.self, in: container, forKey: .categories)
            ?? JMJSONDecode.lossyArray(JMCategoryItem.self, in: container, forKey: .category)
            ?? []
        self.blocks = (JMJSONDecode.lossyArray(JMCategoryBlock.self, in: container, forKey: .blocks) ?? [])
            .filter { !$0.title.isEmpty || !$0.tags.isEmpty }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(categories, forKey: .categories)
        try container.encode(blocks, forKey: .blocks)
    }
}

public struct JMCategoryFilterPage: Codable, Sendable, Equatable {
    public let total: Int
    public let page: Int
    public let items: [JMAlbumSummary]
    public let tags: [String]

    private enum CodingKeys: String, CodingKey {
        case total
        case page
        case content
        case items
        case list
        case tags
    }

    public init(
        total: Int = 0,
        page: Int = 1,
        items: [JMAlbumSummary] = [],
        tags: [String] = []
    ) {
        self.total = total
        self.page = page
        self.items = items
        self.tags = tags
    }

    public init(from decoder: any Decoder) throws {
        if let bareArray = JMJSONDecode.lossyUnkeyedArray(JMAlbumSummary.self, from: decoder) {
            self.total = bareArray.count
            self.page = 1
            self.items = bareArray
            self.tags = []
            return
        }

        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedItems = JMJSONDecode.lossyArray(JMAlbumSummary.self, in: container, forKey: .content)
            ?? JMJSONDecode.lossyArray(JMAlbumSummary.self, in: container, forKey: .items)
            ?? JMJSONDecode.lossyArray(JMAlbumSummary.self, in: container, forKey: .list)
            ?? []
        self.items = decodedItems
        self.total = JMJSONDecode.int(in: container, forKey: .total) ?? decodedItems.count
        self.page = max(1, JMJSONDecode.int(in: container, forKey: .page) ?? 1)
        self.tags = JMJSONDecode.stringArray(in: container, forKey: .tags, splitSingleString: false)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(total, forKey: .total)
        try container.encode(page, forKey: .page)
        try container.encode(items, forKey: .content)
        try container.encode(tags, forKey: .tags)
    }
}

// MARK: - Community & Comments Models

public struct JMCommentItem: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let albumId: String
    public let userId: String
    public let username: String
    public let nickname: String
    public let photo: String
    public let content: String
    public let createdAtText: String
    public let likes: Int
    public let parentId: String?
    public let replies: [JMCommentItem]

    private enum CodingKeys: String, CodingKey {
        case cidUpper = "CID"
        case cidLower = "cid"
        case id
        case commentIdSnake = "comment_id"
        case aidUpper = "AID"
        case aidLower = "aid"
        case albumIdSnake = "album_id"
        case albumIdCamel = "albumId"
        case uidUpper = "UID"
        case uidLower = "uid"
        case userIdSnake = "user_id"
        case userIdCamel = "userId"
        case username
        case nickname
        case photo
        case avatar
        case content
        case comment
        case text
        case addtime
        case createdAtText
        case createdAtSnake = "created_at"
        case time
        case likes
        case likeCount = "like_count"
        case parentCidUpper = "parent_CID"
        case parentCidLower = "parent_cid"
        case parentIdCamel = "parentId"
        case parentIdSnake = "parent_id"
        case replys
        case replies
    }

    private static let lineBreakTagRegex = try? NSRegularExpression(
        pattern: #"(?:<br\s*/?>|</(?:p|div|li|tr)>)"#,
        options: [.caseInsensitive]
    )
    private static let htmlTagRegex = try? NSRegularExpression(
        pattern: #"</?[A-Za-z][^>]*>"#,
        options: []
    )
    private static let numericEntityRegex = try? NSRegularExpression(
        pattern: #"&#(?:x([0-9A-Fa-f]+)|([0-9]+));"#,
        options: [.caseInsensitive]
    )
    private static let extraNewlinesRegex = try? NSRegularExpression(
        pattern: #"\n{3,}"#,
        options: []
    )

    public init(
        id: String,
        albumId: String = "",
        userId: String = "",
        username: String = "",
        nickname: String = "",
        photo: String = "",
        content: String,
        createdAtText: String = "",
        likes: Int = 0,
        parentId: String? = nil,
        replies: [JMCommentItem] = []
    ) {
        self.id = id
        self.albumId = albumId
        self.userId = userId
        self.username = username
        self.nickname = nickname
        self.photo = photo
        self.content = content
        self.createdAtText = createdAtText
        self.likes = likes
        self.parentId = Self.normalizedParentId(parentId)
        self.replies = replies
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        let decodedId = [
            JMJSONDecode.string(in: container, forKey: .cidUpper),
            JMJSONDecode.string(in: container, forKey: .cidLower),
            JMJSONDecode.string(in: container, forKey: .id),
            JMJSONDecode.string(in: container, forKey: .commentIdSnake)
        ]
        .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
        .first { !$0.isEmpty }

        guard let resolvedId = decodedId else {
            throw DecodingError.keyNotFound(
                CodingKeys.id,
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Missing comment id")
            )
        }

        let decodedAlbumId = [
            JMJSONDecode.string(in: container, forKey: .aidUpper),
            JMJSONDecode.string(in: container, forKey: .aidLower),
            JMJSONDecode.string(in: container, forKey: .albumIdSnake),
            JMJSONDecode.string(in: container, forKey: .albumIdCamel)
        ]
        .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
        .first { !$0.isEmpty } ?? ""

        let decodedUserId = [
            JMJSONDecode.string(in: container, forKey: .uidUpper),
            JMJSONDecode.string(in: container, forKey: .uidLower),
            JMJSONDecode.string(in: container, forKey: .userIdSnake),
            JMJSONDecode.string(in: container, forKey: .userIdCamel)
        ]
        .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
        .first { !$0.isEmpty } ?? ""

        let rawContent = JMJSONDecode.string(in: container, forKey: .content)
            ?? JMJSONDecode.string(in: container, forKey: .comment)
            ?? JMJSONDecode.string(in: container, forKey: .text)
            ?? ""

        let decodedCreatedAt = [
            JMJSONDecode.string(in: container, forKey: .addtime),
            JMJSONDecode.string(in: container, forKey: .createdAtText),
            JMJSONDecode.string(in: container, forKey: .createdAtSnake),
            JMJSONDecode.string(in: container, forKey: .time)
        ]
        .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
        .first { !$0.isEmpty } ?? ""

        let rawParentId = [
            JMJSONDecode.string(in: container, forKey: .parentCidUpper),
            JMJSONDecode.string(in: container, forKey: .parentCidLower),
            JMJSONDecode.string(in: container, forKey: .parentIdCamel),
            JMJSONDecode.string(in: container, forKey: .parentIdSnake)
        ]
        .compactMap { $0 }
        .first

        let decodedReplies = JMJSONDecode.lossyArray(JMCommentItem.self, in: container, forKey: .replys)
            ?? JMJSONDecode.lossyArray(JMCommentItem.self, in: container, forKey: .replies)
            ?? []

        self.id = resolvedId
        self.albumId = decodedAlbumId
        self.userId = decodedUserId
        self.username = (JMJSONDecode.string(in: container, forKey: .username) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.nickname = (JMJSONDecode.string(in: container, forKey: .nickname) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.photo = (JMJSONDecode.string(in: container, forKey: .photo)
            ?? JMJSONDecode.string(in: container, forKey: .avatar)
            ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.content = Self.sanitizeContent(rawContent)
        self.createdAtText = decodedCreatedAt
        self.likes = JMJSONDecode.int(in: container, forKey: .likes)
            ?? JMJSONDecode.int(in: container, forKey: .likeCount)
            ?? 0
        self.parentId = Self.normalizedParentId(rawParentId)
        self.replies = decodedReplies
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .cidUpper)
        try container.encode(albumId, forKey: .aidUpper)
        try container.encode(userId, forKey: .uidUpper)
        try container.encode(username, forKey: .username)
        try container.encode(nickname, forKey: .nickname)
        try container.encode(photo, forKey: .photo)
        try container.encode(content, forKey: .content)
        try container.encode(createdAtText, forKey: .addtime)
        try container.encode(likes, forKey: .likes)
        try container.encodeIfPresent(parentId, forKey: .parentCidUpper)
        try container.encode(replies, forKey: .replies)
    }

    public func withReplies(_ updatedReplies: [JMCommentItem]) -> JMCommentItem {
        JMCommentItem(
            id: id,
            albumId: albumId,
            userId: userId,
            username: username,
            nickname: nickname,
            photo: photo,
            content: content,
            createdAtText: createdAtText,
            likes: likes,
            parentId: parentId,
            replies: updatedReplies
        )
    }

    internal var totalCommentCount: Int {
        1 + replies.reduce(0) { $0 + $1.totalCommentCount }
    }

    private static func normalizedParentId(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              trimmed != "0" else {
            return nil
        }
        return trimmed
    }

    public static func sanitizeContent(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        var text = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        if text.contains("<") {
            if let lineBreakTagRegex {
                let range = NSRange(text.startIndex..<text.endIndex, in: text)
                text = lineBreakTagRegex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "\n")
            }
            if let htmlTagRegex {
                let range = NSRange(text.startIndex..<text.endIndex, in: text)
                text = htmlTagRegex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "")
            }
        }

        if text.contains("&") {
            if let numericEntityRegex {
                let nsText = text as NSString
                let matches = numericEntityRegex.matches(
                    in: text,
                    options: [],
                    range: NSRange(location: 0, length: nsText.length)
                )
                if !matches.isEmpty {
                    var mutable = text
                    for match in matches.reversed() {
                        guard let fullRange = Range(match.range, in: mutable) else { continue }
                        let scalarValue: UInt32?
                        if match.range(at: 1).location != NSNotFound,
                           let hexRange = Range(match.range(at: 1), in: mutable) {
                            scalarValue = UInt32(mutable[hexRange], radix: 16)
                        } else if match.range(at: 2).location != NSNotFound,
                                  let decRange = Range(match.range(at: 2), in: mutable) {
                            scalarValue = UInt32(mutable[decRange], radix: 10)
                        } else {
                            scalarValue = nil
                        }
                        if let scalarValue, let scalar = UnicodeScalar(scalarValue) {
                            mutable.replaceSubrange(fullRange, with: String(scalar))
                        }
                    }
                    text = mutable
                }
            }

            text = text
                .replacingOccurrences(of: "&nbsp;", with: " ")
                .replacingOccurrences(of: "&lt;", with: "<")
                .replacingOccurrences(of: "&gt;", with: ">")
                .replacingOccurrences(of: "&quot;", with: "\"")
                .replacingOccurrences(of: "&apos;", with: "'")
                .replacingOccurrences(of: "&amp;", with: "&")
        }

        if let extraNewlinesRegex {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            text = extraNewlinesRegex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "\n\n")
        }

        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

public struct JMCommentPage: Codable, Sendable, Equatable {
    public let total: Int
    public let page: Int
    public let items: [JMCommentItem]
    public let hasMore: Bool

    private enum CodingKeys: String, CodingKey {
        case list
        case items
        case content
        case total
        case page
        case hasMore
        case hasMoreSnake = "has_more"
    }

    public init(
        total: Int = 0,
        page: Int = 1,
        items: [JMCommentItem] = [],
        hasMore: Bool = false
    ) {
        self.total = total
        self.page = page
        self.items = items
        self.hasMore = hasMore
    }

    public init(from decoder: any Decoder) throws {
        if let bareArray = JMJSONDecode.lossyUnkeyedArray(JMCommentItem.self, from: decoder) {
            let grouped = Self.groupFlatComments(bareArray)
            let count = grouped.reduce(0) { $0 + $1.totalCommentCount }
            self.total = count
            self.page = 1
            self.items = grouped
            self.hasMore = false
            return
        }

        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawItems = JMJSONDecode.lossyArray(JMCommentItem.self, in: container, forKey: .list)
            ?? JMJSONDecode.lossyArray(JMCommentItem.self, in: container, forKey: .items)
            ?? JMJSONDecode.lossyArray(JMCommentItem.self, in: container, forKey: .content)
            ?? []
        let grouped = Self.groupFlatComments(rawItems)
        let effectiveCount = grouped.reduce(0) { $0 + $1.totalCommentCount }
        let decodedTotal = JMJSONDecode.int(in: container, forKey: .total) ?? effectiveCount
        let decodedPage = max(1, JMJSONDecode.int(in: container, forKey: .page) ?? 1)
        let decodedHasMore = JMJSONDecode.bool(in: container, forKey: .hasMore)
            ?? JMJSONDecode.bool(in: container, forKey: .hasMoreSnake)
            ?? Self.computeHasMore(rawItemCount: effectiveCount, total: decodedTotal, page: decodedPage)

        self.total = decodedTotal
        self.page = decodedPage
        self.items = grouped
        self.hasMore = decodedHasMore
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(total, forKey: .total)
        try container.encode(page, forKey: .page)
        try container.encode(items, forKey: .items)
        try container.encode(hasMore, forKey: .hasMore)
    }

    internal var totalLoadedCommentCount: Int {
        items.reduce(0) { $0 + $1.totalCommentCount }
    }

    /// Groups flat `/forum` comment lists using `parentId` (`parent_CID`) so child replies attach under
    /// their parent comment while preserving chronological/appearance order and any pre-nested replies.
    public static func groupFlatComments(_ rawItems: [JMCommentItem]) -> [JMCommentItem] {
        guard !rawItems.isEmpty else { return [] }

        var globalSeenIds = Set<String>()
        var topLevelOrder: [String] = []
        var topLevelById: [String: JMCommentItem] = [:]
        var parentLink: [String: String] = [:]
        var preNestedRootById: [String: String] = [:]
        var flatChildren: [JMCommentItem] = []

        func sanitizePreNestedReplies(
            _ replies: [JMCommentItem],
            rootId: String,
            seen: inout Set<String>
        ) -> [JMCommentItem] {
            var sanitized: [JMCommentItem] = []
            sanitized.reserveCapacity(replies.count)
            for reply in replies {
                guard seen.insert(reply.id).inserted else { continue }
                preNestedRootById[reply.id] = rootId
                let nested = sanitizePreNestedReplies(reply.replies, rootId: rootId, seen: &seen)
                sanitized.append(reply.withReplies(nested))
            }
            return sanitized
        }

        for item in rawItems {
            if let parentId = item.parentId {
                if parentId == item.id {
                    if globalSeenIds.insert(item.id).inserted {
                        let cleanReplies = sanitizePreNestedReplies(item.replies, rootId: item.id, seen: &globalSeenIds)
                        topLevelOrder.append(item.id)
                        topLevelById[item.id] = JMCommentItem(
                            id: item.id,
                            albumId: item.albumId,
                            userId: item.userId,
                            username: item.username,
                            nickname: item.nickname,
                            photo: item.photo,
                            content: item.content,
                            createdAtText: item.createdAtText,
                            likes: item.likes,
                            parentId: nil,
                            replies: cleanReplies
                        )
                    }
                } else {
                    if parentLink[item.id] == nil {
                        parentLink[item.id] = parentId
                    }
                    flatChildren.append(item)
                }
            } else if globalSeenIds.insert(item.id).inserted {
                let cleanReplies = sanitizePreNestedReplies(item.replies, rootId: item.id, seen: &globalSeenIds)
                topLevelOrder.append(item.id)
                topLevelById[item.id] = item.withReplies(cleanReplies)
            }
        }

        func resolveRootParentId(for child: JMCommentItem) -> String? {
            var currentParent = child.parentId
            var visited: Set<String> = [child.id]
            while let parentId = currentParent {
                guard visited.insert(parentId).inserted else {
                    return nil
                }
                if topLevelById[parentId] != nil {
                    return parentId
                }
                if let preRoot = preNestedRootById[parentId], topLevelById[preRoot] != nil {
                    return preRoot
                }
                currentParent = parentLink[parentId]
            }
            return nil
        }

        var repliesByRootId: [String: [JMCommentItem]] = [:]
        for rootId in topLevelOrder {
            repliesByRootId[rootId] = topLevelById[rootId]?.replies ?? []
        }

        var orphanReplies: [JMCommentItem] = []

        for child in flatChildren {
            guard globalSeenIds.insert(child.id).inserted else {
                continue
            }
            if let rootId = resolveRootParentId(for: child) {
                let cleanNested = sanitizePreNestedReplies(child.replies, rootId: rootId, seen: &globalSeenIds)
                preNestedRootById[child.id] = rootId
                repliesByRootId[rootId, default: []].append(child.withReplies(cleanNested))
            } else {
                let cleanNested = sanitizePreNestedReplies(child.replies, rootId: child.id, seen: &globalSeenIds)
                orphanReplies.append(child.withReplies(cleanNested))
            }
        }

        var result: [JMCommentItem] = []
        result.reserveCapacity(topLevelOrder.count + orphanReplies.count)
        for rootId in topLevelOrder {
            guard let root = topLevelById[rootId] else { continue }
            let attachedReplies = repliesByRootId[rootId] ?? root.replies
            result.append(root.withReplies(attachedReplies))
        }
        result.append(contentsOf: orphanReplies)
        return result
    }

    public static func computeHasMore(
        rawItemCount: Int,
        total: Int,
        page: Int,
        pageSize: Int = 10,
        loadedCount: Int? = nil
    ) -> Bool {
        guard rawItemCount > 0 else { return false }
        let currentPage = max(1, page)
        let safePageSize = max(1, pageSize)
        if total <= 0 {
            return rawItemCount >= safePageSize
        }
        if let loadedCount {
            return loadedCount < total
        }
        if currentPage == 1 {
            return rawItemCount < total
        }
        if rawItemCount >= total {
            return false
        }
        return (currentPage - 1) + rawItemCount < total
    }
}

public struct JMCommentPostResult: Codable, Sendable, Equatable {
    public let status: String
    public let message: String
    public let commentId: String?
    public let isSuccess: Bool

    private enum CodingKeys: String, CodingKey {
        case status
        case message
        case msg
        case errorMsg
        case info
        case cidLower = "cid"
        case cidUpper = "CID"
        case commentIdSnake = "comment_id"
        case commentIdCamel = "commentId"
        case id
        case isSuccess
        case isSuccessSnake = "is_success"
    }

    public init(
        status: String = "ok",
        message: String = "",
        commentId: String? = nil,
        isSuccess: Bool = true
    ) {
        self.status = status
        self.message = message
        let trimmedId = commentId?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.commentId = (trimmedId?.isEmpty == false && trimmedId != "0") ? trimmedId : nil
        self.isSuccess = isSuccess
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedStatus = (JMJSONDecode.string(in: container, forKey: .status) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let decodedMessage = [
            JMJSONDecode.string(in: container, forKey: .msg),
            JMJSONDecode.string(in: container, forKey: .message),
            JMJSONDecode.string(in: container, forKey: .errorMsg),
            JMJSONDecode.string(in: container, forKey: .info)
        ]
        .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
        .first { !$0.isEmpty } ?? ""

        let decodedCommentId = [
            JMJSONDecode.string(in: container, forKey: .cidLower),
            JMJSONDecode.string(in: container, forKey: .cidUpper),
            JMJSONDecode.string(in: container, forKey: .commentIdSnake),
            JMJSONDecode.string(in: container, forKey: .commentIdCamel),
            JMJSONDecode.string(in: container, forKey: .id)
        ]
        .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
        .first { !$0.isEmpty && $0 != "0" }

        let normalizedStatus = decodedStatus.lowercased()
        let inferredSuccess: Bool
        if ["ok", "success", "1", "true"].contains(normalizedStatus) {
            inferredSuccess = true
        } else if ["fail", "error", "0", "false"].contains(normalizedStatus) {
            inferredSuccess = false
        } else {
            inferredSuccess = decodedCommentId != nil || Self.looksLikeSuccessMessage(decodedMessage)
        }

        let decodedSuccess = JMJSONDecode.bool(in: container, forKey: .isSuccess)
            ?? JMJSONDecode.bool(in: container, forKey: .isSuccessSnake)
            ?? inferredSuccess

        self.status = decodedStatus
        self.message = decodedMessage
        self.commentId = decodedCommentId
        self.isSuccess = decodedSuccess
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(status, forKey: .status)
        try container.encode(message, forKey: .message)
        try container.encodeIfPresent(commentId, forKey: .commentIdCamel)
        try container.encode(isSuccess, forKey: .isSuccess)
    }

    internal static func looksLikeSuccessMessage(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let lower = trimmed.lowercased()
        if lower == "ok" || lower == "success" {
            return true
        }
        let negativeKeywords = [
            "失敗", "失败", "錯誤", "错误", "無權", "无权", "不可", "無法", "无法",
            "頻繁", "频繁", "禁止", "不能", "請先登入", "请先登录", "error", "fail", "denied"
        ]
        if negativeKeywords.contains(where: { lower.contains($0) || trimmed.contains($0) }) {
            return false
        }
        let positiveKeywords = ["成功", "已刪除", "已删除", "已發表", "已发表", "已留言", "已回覆", "已回复"]
        return positiveKeywords.contains(where: { trimmed.contains($0) })
    }
}

public struct JMLikeResult: Codable, Sendable, Equatable {
    public let status: String
    public let message: String
    public let isLiked: Bool?
    public let isSuccess: Bool

    private enum CodingKeys: String, CodingKey {
        case status
        case message
        case msg
        case errorMsg
        case info
        case isLiked
        case isLikedSnake = "is_liked"
        case liked
        case isSuccess
        case isSuccessSnake = "is_success"
    }

    public init(
        status: String = "ok",
        message: String = "",
        isLiked: Bool? = nil,
        isSuccess: Bool = true
    ) {
        self.status = status
        self.message = message
        self.isLiked = isLiked
        self.isSuccess = isSuccess
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedStatus = (JMJSONDecode.string(in: container, forKey: .status) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let decodedMessage = [
            JMJSONDecode.string(in: container, forKey: .msg),
            JMJSONDecode.string(in: container, forKey: .message),
            JMJSONDecode.string(in: container, forKey: .errorMsg),
            JMJSONDecode.string(in: container, forKey: .info)
        ]
        .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
        .first { !$0.isEmpty } ?? ""

        let explicitLiked = JMJSONDecode.bool(in: container, forKey: .isLiked)
            ?? JMJSONDecode.bool(in: container, forKey: .isLikedSnake)
            ?? JMJSONDecode.bool(in: container, forKey: .liked)

        let normalizedStatus = decodedStatus.lowercased()
        let inferredSuccess: Bool
        if ["ok", "success", "1", "true"].contains(normalizedStatus) {
            inferredSuccess = true
        } else if ["fail", "error", "0", "false"].contains(normalizedStatus) {
            inferredSuccess = false
        } else {
            inferredSuccess = Self.looksLikeSuccessMessage(decodedMessage)
                || (decodedMessage.isEmpty && explicitLiked != nil)
        }

        let decodedSuccess = JMJSONDecode.bool(in: container, forKey: .isSuccess)
            ?? JMJSONDecode.bool(in: container, forKey: .isSuccessSnake)
            ?? inferredSuccess

        let resolvedLiked: Bool? = explicitLiked ?? Self.inferLiked(from: decodedMessage, isSuccess: decodedSuccess)

        self.status = decodedStatus
        self.message = decodedMessage
        self.isLiked = resolvedLiked
        self.isSuccess = decodedSuccess
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(status, forKey: .status)
        try container.encode(message, forKey: .message)
        try container.encodeIfPresent(isLiked, forKey: .isLiked)
        try container.encode(isSuccess, forKey: .isSuccess)
    }

    internal static func looksLikeSuccessMessage(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let lower = trimmed.lowercased()
        if lower == "ok" || lower == "success" {
            return true
        }
        let negativeKeywords = [
            "失敗", "失败", "錯誤", "错误", "已經喜歡", "已经喜欢", "已喜歡過", "已喜欢过",
            "過了", "过了", "不可", "無法", "无法", "請先登入", "请先登录", "error", "fail"
        ]
        if negativeKeywords.contains(where: { lower.contains($0) || trimmed.contains($0) }) {
            return false
        }
        let positiveKeywords = ["成功", "喜歡", "喜欢", "點讚", "点赞", "愛心", "爱心"]
        return positiveKeywords.contains(where: { trimmed.contains($0) })
    }

    internal static func inferLiked(from message: String, isSuccess: Bool) -> Bool? {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.contains("取消") {
            return false
        }
        if trimmed.contains("已經喜歡") || trimmed.contains("已经喜欢") || trimmed.contains("已喜歡") || trimmed.contains("已喜欢") || trimmed.contains("已點讚") || trimmed.contains("已点赞") {
            return true
        }
        if isSuccess && (trimmed.contains("喜歡") || trimmed.contains("喜欢") || trimmed.contains("點讚") || trimmed.contains("点赞") || trimmed.contains("愛心") || trimmed.contains("爱心")) {
            return true
        }
        return nil
    }
}

public enum JMCommentCarPlateParser {
    private static let carPlateRegex = try? NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9_])(?:jm[ \t\u3000\-:#：]*([1-9][0-9]{1,8})(?![A-Za-z0-9_])(?![.][0-9])|(?<![0-9][.\-])(?<!#)([1-9][0-9]{4,6})(?![A-Za-z0-9_])(?![.][0-9]))"#,
        options: [.caseInsensitive]
    )

    /// Extracts deduplicated JM album IDs in order of appearance from comment text.
    /// Matches `JM123456` / `jm 123456` / `jm　1234` / `jm-123456` (2–9 digits, excluding app versions
    /// like `JM3` or `JM2.1.13`) as well as standalone 5–7 digit numbers not embedded in longer numbers,
    /// dates, hex colors (`#123456`), hyphenated numbers (`2024-123456`), or identifier tokens (`user_123456`).
    public static func extractAlbumIds(from text: String) -> [String] {
        guard !text.isEmpty, let regex = carPlateRegex else { return [] }
        let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)
        var seen = Set<String>()
        var result: [String] = []

        for match in regex.matches(in: text, options: [], range: fullRange) {
            let candidateRange: NSRange
            if match.range(at: 1).location != NSNotFound {
                candidateRange = match.range(at: 1)
            } else if match.range(at: 2).location != NSNotFound {
                candidateRange = match.range(at: 2)
            } else {
                continue
            }

            guard let swiftRange = Range(candidateRange, in: text) else { continue }
            let digits = String(text[swiftRange])
            if let numericValue = Int(digits), numericValue > 0, seen.insert(digits).inserted {
                result.append(digits)
            }
        }

        return result
    }
}
