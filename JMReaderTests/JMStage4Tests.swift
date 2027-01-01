import Foundation
import LocalAuthentication
import PDFKit
import SwiftData
import SwiftUI
import UIKit
import UserNotifications
import XCTest
@testable import JMReader

// MARK: - Test Transport & Helpers

private struct Stage4RecordedRequest: Sendable {
    let url: URL
    let path: String
    let queryItems: [String: String]
    let headers: [String: String]
    let httpShouldHandleCookies: Bool

    func header(_ name: String) -> String? {
        if let exact = headers[name] {
            return exact
        }
        return headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }
}

private struct Stage4MockResponse: Sendable {
    let statusCode: Int
    let data: Data
}

private actor Stage4MockTransport: JMHTTPTransport {
    typealias Handler = @Sendable (_ request: Stage4RecordedRequest) async throws -> Stage4MockResponse

    private var handler: Handler
    private var recordedRequests: [Stage4RecordedRequest] = []
    private var currentActiveImageCount: Int = 0
    private var peakImageCount: Int = 0

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    func setHandler(_ newHandler: @escaping Handler) {
        self.handler = newHandler
    }

    func resetMetrics() {
        recordedRequests.removeAll()
        currentActiveImageCount = 0
        peakImageCount = 0
    }

    func requests() -> [Stage4RecordedRequest] {
        recordedRequests
    }

    func imageRequests() -> [Stage4RecordedRequest] {
        recordedRequests.filter { $0.path.hasPrefix("/media/photos/") }
    }

    func peakConcurrentImageRequests() -> Int {
        peakImageCount
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url else {
            throw JMApiError.invalidURL("<nil>")
        }
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        var queryMap: [String: String] = [:]
        for item in components?.queryItems ?? [] {
            queryMap[item.name] = item.value ?? ""
        }

        let snapshot = Stage4RecordedRequest(
            url: url,
            path: url.path,
            queryItems: queryMap,
            headers: request.allHTTPHeaderFields ?? [:],
            httpShouldHandleCookies: request.httpShouldHandleCookies
        )
        recordedRequests.append(snapshot)

        let isImage = snapshot.path.hasPrefix("/media/photos/")
        if isImage {
            currentActiveImageCount += 1
            if currentActiveImageCount > peakImageCount {
                peakImageCount = currentActiveImageCount
            }
        }
        defer {
            if isImage {
                currentActiveImageCount = max(0, currentActiveImageCount - 1)
            }
        }

        let responsePayload = try await handler(snapshot)
        let httpResponse = HTTPURLResponse(
            url: url,
            statusCode: responsePayload.statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        )!
        return (responsePayload.data, httpResponse)
    }
}

private final class MockLocalAuthEvaluator: JMLocalAuthEvaluating, @unchecked Sendable {
    private let lock = NSLock()
    private var _biometricKind: JMBiometricKind
    private var _canEvaluate: (allowed: Bool, errorMessage: String?)
    private var _evaluateResult: Result<Bool, Error>
    private var _evaluateCallCount: Int = 0

    init(
        biometricKind: JMBiometricKind = .faceID,
        canEvaluate: (allowed: Bool, errorMessage: String?) = (true, nil),
        evaluateResult: Result<Bool, Error> = .success(true)
    ) {
        self._biometricKind = biometricKind
        self._canEvaluate = canEvaluate
        self._evaluateResult = evaluateResult
    }

    func setEvaluateResult(_ result: Result<Bool, Error>) {
        lock.lock()
        _evaluateResult = result
        lock.unlock()
    }

    func evaluateCallCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return _evaluateCallCount
    }

    func availableBiometricKind() -> JMBiometricKind {
        lock.lock()
        defer { lock.unlock() }
        return _biometricKind
    }

    func canEvaluateDeviceOwnerAuth() -> (allowed: Bool, errorMessage: String?) {
        lock.lock()
        defer { lock.unlock() }
        return _canEvaluate
    }

    func evaluateDeviceOwnerAuth(reason: String) async throws -> Bool {
        let result = consumeEvaluateResult()
        switch result {
        case let .success(value):
            return value
        case let .failure(error):
            throw error
        }
    }

    private func consumeEvaluateResult() -> Result<Bool, Error> {
        lock.lock()
        defer { lock.unlock() }
        _evaluateCallCount += 1
        return _evaluateResult
    }
}

final class JMStage4Tests: XCTestCase {
    private let fixedTimestamp = 1_763_812_800

    // MARK: - Environment Factories

    private func makeIsolatedDirectories() throws -> (docsURL: URL, exportURL: URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("JMStage4Tests-\(UUID().uuidString)", isDirectory: true)
        let docs = root.appendingPathComponent("Documents", isDirectory: true)
        let exports = root.appendingPathComponent("Exports", isDirectory: true)
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: exports, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: root)
        }
        return (docs, exports)
    }

    private func makeDownloadEnvironment(
        docsURL: URL,
        maxConcurrentImages: Int = DownloadManager.defaultMaxConcurrentImages,
        handler: @escaping Stage4MockTransport.Handler
    ) throws -> (
        container: ModelContainer,
        manager: DownloadManager,
        apiClient: JMApiClient,
        domainManager: JMDomainManager,
        transport: Stage4MockTransport
    ) {
        let suiteName = "test.JMStage4Tests.domain.\(UUID().uuidString)"
        addTeardownBlock {
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }

        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(
            for: DownloadedAlbum.self, DownloadedChapter.self,
            configurations: config
        )

        let transport = Stage4MockTransport(handler: handler)
        let domainManager = JMDomainManager(
            transport: transport,
            userDefaultsSuiteName: suiteName
        )
        let ts = fixedTimestamp
        let apiClient = JMApiClient(
            domainManager: domainManager,
            transport: transport,
            appVersion: JMConstants.appVersion,
            timestampProvider: { ts }
        )
        let manager = DownloadManager(
            modelContainer: container,
            apiClient: apiClient,
            domainManager: domainManager,
            transport: transport,
            documentsURL: docsURL,
            maxConcurrentImages: maxConcurrentImages,
            userDefaultsSuiteName: suiteName
        )
        return (container, manager, apiClient, domainManager, transport)
    }

    private static func makeEncryptedEnvelope(
        jsonObject: Any,
        timestamp: Int
    ) throws -> Data {
        let plainData = try JSONSerialization.data(withJSONObject: jsonObject)
        let keyData = Data(JMCrypto.md5Hex("\(timestamp)\(JMConstants.appDataSecret)").utf8)
        let encrypted = try JMCrypto.encryptAES256ECB(data: plainData, key: keyData)
        let envelope: [String: Any] = [
            "code": 200,
            "data": encrypted.base64EncodedString()
        ]
        return try JSONSerialization.data(withJSONObject: envelope)
    }

    private func makeSolidJPEGData(width: Int, height: Int, color: UIColor = .systemBlue) throws -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let image = UIGraphicsImageRenderer(
            size: CGSize(width: width, height: height),
            format: format
        ).image { ctx in
            color.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        return try XCTUnwrap(image.jpegData(compressionQuality: 0.92))
    }

    /// Creates a PNG whose horizontal strips are scrambled identically to JMComic's server order
    /// (top-to-bottom original segments become bottom-to-top in the scrambled PNG).
    private func makeScrambledPNGData(aid: Int, filename: String, width: Int, height: Int) throws -> Data {
        let segments = JMImageDescrambler.segmentationCount(
            aid: aid,
            scrambleId: JMConstants.defaultScrambleId,
            filename: filename
        )
        XCTAssertGreaterThan(segments, 1, "Expected scrambled segment count > 1 for aid \(aid)")

        let segH = height / segments
        let rem = height % segments

        // Original image: top half red, bottom half blue.
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let original = UIGraphicsImageRenderer(
            size: CGSize(width: width, height: height),
            format: format
        ).image { ctx in
            UIColor.red.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height / 2))
            UIColor.blue.setFill()
            ctx.fill(CGRect(x: 0, y: height / 2, width: width, height: height - height / 2))
        }
        let originalCG = try XCTUnwrap(original.cgImage)

        // Scramble: take slices from original top-down with bottom absorbing remainder,
        // and lay them out in reverse order in scrambled image? Wait:
        // JMImageDescrambler.descrambleCGImage takes segment `index` at `srcY = index * segH`
        // with height `(index == segments - 1) ? (segH + rem) : segH` and draws from `index = segments - 1` down to `0`.
        // So to construct the scrambled input that descrambles back to `original`:
        // scrambled slice `index` (from top `index * segH`) must equal original slice `segments - 1 - index`.
        // Wait: specifically, slice `segments - 1` of scrambled (at bottom, height segH+rem) becomes top of descrambled!
        let scrambled = UIGraphicsImageRenderer(
            size: CGSize(width: width, height: height),
            format: format
        ).image { _ in
            var origY = 0
            var slicesFromTop: [(cg: CGImage, h: Int)] = []
            for idx in stride(from: segments - 1, through: 0, by: -1) {
                let h = (idx == segments - 1) ? (segH + rem) : segH
                let rect = CGRect(x: 0, y: origY, width: width, height: h)
                if let crop = originalCG.cropping(to: rect) {
                    slicesFromTop.append((crop, h))
                }
                origY += h
            }
            // Put slice for index `0` at y=0 ... up to `segments-1` at bottom.
            var dstY = 0
            for (crop, h) in slicesFromTop.reversed() {
                UIImage(cgImage: crop, scale: 1.0, orientation: .up)
                    .draw(in: CGRect(x: 0, y: dstY, width: width, height: h))
                dstY += h
            }
        }
        return try XCTUnwrap(scrambled.pngData())
    }

    private func pixelRGB(at x: Int, y: Int, in cgImage: CGImage) -> (r: UInt8, g: UInt8, b: UInt8)? {
        guard x >= 0, y >= 0, x < cgImage.width, y < cgImage.height else { return nil }
        var pixel: [UInt8] = [0, 0, 0, 0]
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &pixel,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        ctx.draw(cgImage, in: CGRect(x: -x, y: -(cgImage.height - 1 - y), width: cgImage.width, height: cgImage.height))
        return (pixel[0], pixel[1], pixel[2])
    }

    // MARK: - 1. DownloadManager Concurrency <= 4, Descrambling, Paths & metadata.json

    func testDownloadManagerConcurrencyCapDescrambleByPhotoIdAndMetadataPersistence() async throws {
        let (docsURL, _) = try makeIsolatedDirectories()
        let parentAlbumId = "100000" // < 220980 (must NOT be used for descrambling)
        let chapterPhotoId = "421926" // >= 421926 (must be used for descrambling)
        let albumTitle = "Test: Comic/Series"
        let pageNames = (1...12).map { String(format: "%05d.png", $0) }
        let scrambledPage1 = try makeScrambledPNGData(aid: 421926, filename: "00001.png", width: 28, height: 56)
        let solidJPEG = try makeSolidJPEGData(width: 28, height: 56)
        let ts = fixedTimestamp

        let env = try makeDownloadEnvironment(docsURL: docsURL) { request in
            if request.path == "/chapter" {
                let payload: [String: Any] = [
                    "id": chapterPhotoId,
                    "name": "第1話 初回",
                    "series_id": parentAlbumId,
                    "sort": 1,
                    "images": pageNames,
                    "series": [
                        ["id": chapterPhotoId, "sort": 1, "name": "第1話 初回"]
                    ]
                ]
                let data = try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts)
                return Stage4MockResponse(statusCode: 200, data: data)
            }
            if request.path == "/chapter_view_template" {
                let html = "<script>var scramble_id = 220980;</script>"
                return Stage4MockResponse(statusCode: 200, data: Data(html.utf8))
            }
            if request.path.hasPrefix("/media/photos/") {
                try await Task.sleep(for: .milliseconds(35))
                if request.path.hasSuffix("/00001.png") {
                    return Stage4MockResponse(statusCode: 200, data: scrambledPage1)
                }
                return Stage4MockResponse(statusCode: 200, data: solidJPEG)
            }
            return Stage4MockResponse(statusCode: 404, data: Data())
        }

        let album = JMAlbumDetail(
            id: parentAlbumId,
            name: albumTitle,
            authors: ["Author One"],
            description: "Offline description",
            pageCount: 12,
            tags: ["纯爱", "全彩"],
            chapters: [JMChapterSummary(id: chapterPhotoId, sort: 1, name: "第1話 初回")]
        )

        let snapshots = try await env.manager.enqueue(album: album, chapters: album.chapters)
        XCTAssertEqual(snapshots.count, 1)

        await env.manager.waitForIdle()

        let peakConcurrency = await env.transport.peakConcurrentImageRequests()
        XCTAssertLessThanOrEqual(peakConcurrency, 4)
        XCTAssertGreaterThanOrEqual(peakConcurrency, 2)

        let finalSnapshots = await env.manager.snapshots()
        XCTAssertEqual(finalSnapshots.count, 1)
        XCTAssertEqual(finalSnapshots[0].status, .completed)
        XCTAssertEqual(finalSnapshots[0].completedPages, 12)
        XCTAssertEqual(finalSnapshots[0].totalPages, 12)

        let sanitized = JMOfflineLocator.sanitizeTitle(albumTitle)
        let expectedAlbumDir = docsURL
            .appendingPathComponent("Comics", isDirectory: true)
            .appendingPathComponent("JM\(parentAlbumId)_\(sanitized)", isDirectory: true)
        let expectedChapterDir = expectedAlbumDir.appendingPathComponent("001_\(chapterPhotoId)", isDirectory: true)

        for index in 1...12 {
            let fileURL = expectedChapterDir.appendingPathComponent(String(format: "%05d.jpg", index))
            XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path), "Missing \(fileURL.lastPathComponent)")
            XCTAssertTrue(JMOfflineLocator.isValidLocalImageFile(at: fileURL))
        }

        // Verify page 1 was descrambled using chapterPhotoId (421926): top is red, bottom is blue.
        let page1Data = try Data(contentsOf: expectedChapterDir.appendingPathComponent("00001.jpg"))
        let restoredCG = try JMImageDescrambler.decodeCGImage(page1Data)
        let topPixel = try XCTUnwrap(pixelRGB(at: 14, y: 2, in: restoredCG))
        let bottomPixel = try XCTUnwrap(pixelRGB(at: 14, y: 53, in: restoredCG))
        XCTAssertGreaterThan(topPixel.r, 180)
        XCTAssertLessThan(topPixel.b, 80)
        XCTAssertGreaterThan(bottomPixel.b, 180)
        XCTAssertLessThan(bottomPixel.r, 80)

        // Verify metadata.json
        let metadataURL = expectedAlbumDir.appendingPathComponent("metadata.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: metadataURL.path))
        let loadedMetadata = try XCTUnwrap(
            JMOfflineLocator.loadMetadata(albumId: parentAlbumId, albumTitle: albumTitle, documentsURL: docsURL)
        )
        XCTAssertEqual(loadedMetadata.albumId, parentAlbumId)
        XCTAssertEqual(loadedMetadata.title, albumTitle)
        XCTAssertEqual(loadedMetadata.authors, ["Author One"])
        XCTAssertEqual(loadedMetadata.tags, ["纯爱", "全彩"])
        XCTAssertEqual(loadedMetadata.chapters.count, 1)
        XCTAssertEqual(loadedMetadata.chapters[0].chapterId, chapterPhotoId)
        XCTAssertEqual(loadedMetadata.chapters[0].completedPages, 12)
        XCTAssertTrue(loadedMetadata.chapters[0].isCompleted)
    }

    // MARK: - 2. Breakpoint Resume & Pause/Resume Lifecycle

    func testBreakpointResumeSkipsValidPagesAndSupportsPauseResume() async throws {
        let (docsURL, _) = try makeIsolatedDirectories()
        let albumId = "210000"
        let chapterId = "210001"
        let albumTitle = "Resume Test"
        let pageNames = (1...6).map { String(format: "%05d.jpg", $0) }
        let validJPEG = try makeSolidJPEGData(width: 20, height: 30)
        let ts = fixedTimestamp

        // Pre-populate pages 1, 2, 3 as valid local JPEGs.
        let chapterDir = try XCTUnwrap(
            JMOfflineLocator.chapterDirectoryURL(
                albumId: albumId,
                albumTitle: albumTitle,
                chapterSort: 1,
                photoId: chapterId,
                documentsURL: docsURL
            )
        )
        try FileManager.default.createDirectory(at: chapterDir, withIntermediateDirectories: true)
        for idx in 1...3 {
            let pageURL = chapterDir.appendingPathComponent(String(format: "%05d.jpg", idx))
            try validJPEG.write(to: pageURL)
        }

        let env = try makeDownloadEnvironment(docsURL: docsURL) { request in
            if request.path == "/chapter" {
                let payload: [String: Any] = [
                    "id": chapterId,
                    "name": "第1話",
                    "series_id": albumId,
                    "sort": 1,
                    "images": pageNames,
                    "series": [["id": chapterId, "sort": 1, "name": "第1話"]]
                ]
                return Stage4MockResponse(statusCode: 200, data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts))
            }
            if request.path == "/chapter_view_template" {
                return Stage4MockResponse(statusCode: 200, data: Data("<script>var scramble_id = 999999;</script>".utf8))
            }
            if request.path.hasPrefix("/media/photos/") {
                try await Task.sleep(for: .milliseconds(25))
                return Stage4MockResponse(statusCode: 200, data: validJPEG)
            }
            return Stage4MockResponse(statusCode: 404, data: Data())
        }

        let album = JMAlbumDetail(
            id: albumId,
            name: albumTitle,
            chapters: [JMChapterSummary(id: chapterId, sort: 1, name: "第1話")]
        )
        _ = try await env.manager.enqueue(album: album, chapters: album.chapters)
        await env.manager.waitForIdle()

        let requestedPaths = await env.transport.imageRequests().map { URL(fileURLWithPath: $0.path).lastPathComponent }
        XCTAssertEqual(Set(requestedPaths), Set(["00004.jpg", "00005.jpg", "00006.jpg"]))
        XCTAssertFalse(requestedPaths.contains("00001.jpg"))
        XCTAssertFalse(requestedPaths.contains("00002.jpg"))
        XCTAssertFalse(requestedPaths.contains("00003.jpg"))

        let completedSnapshot = await env.manager.snapshots().first
        XCTAssertEqual(completedSnapshot?.status, .completed)
        XCTAssertEqual(completedSnapshot?.completedPages, 6)

        // Now verify pause & resume lifecycle on a second 8-page chapter.
        let chapter2Id = "210002"
        let chapter2Pages = (1...8).map { String(format: "%05d.jpg", $0) }
        await env.transport.resetMetrics()
        await env.transport.setHandler { request in
            if request.path == "/chapter" {
                let payload: [String: Any] = [
                    "id": chapter2Id,
                    "name": "第2話",
                    "series_id": albumId,
                    "sort": 2,
                    "images": chapter2Pages,
                    "series": [["id": chapter2Id, "sort": 2, "name": "第2話"]]
                ]
                return Stage4MockResponse(statusCode: 200, data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts))
            }
            if request.path == "/chapter_view_template" {
                return Stage4MockResponse(statusCode: 200, data: Data("<script>var scramble_id = 999999;</script>".utf8))
            }
            if request.path.hasPrefix("/media/photos/") {
                try await Task.sleep(for: .milliseconds(90))
                return Stage4MockResponse(statusCode: 200, data: validJPEG)
            }
            return Stage4MockResponse(statusCode: 404, data: Data())
        }

        let ch2 = JMChapterSummary(id: chapter2Id, sort: 2, name: "第2話")
        _ = try await env.manager.enqueue(album: album, chapters: [ch2])
        try await Task.sleep(for: .milliseconds(45))
        await env.manager.pauseChapter(albumId: albumId, chapterId: chapter2Id)
        await env.manager.waitForIdle()

        let pausedSnapshot = await env.manager.snapshots().first { $0.chapterId == chapter2Id }
        XCTAssertEqual(pausedSnapshot?.status, .paused)

        await env.transport.setHandler { request in
            if request.path == "/chapter" {
                let payload: [String: Any] = [
                    "id": chapter2Id,
                    "name": "第2話",
                    "series_id": albumId,
                    "sort": 2,
                    "images": chapter2Pages,
                    "series": [["id": chapter2Id, "sort": 2, "name": "第2話"]]
                ]
                return Stage4MockResponse(statusCode: 200, data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts))
            }
            if request.path == "/chapter_view_template" {
                return Stage4MockResponse(statusCode: 200, data: Data("<script>var scramble_id = 999999;</script>".utf8))
            }
            if request.path.hasPrefix("/media/photos/") {
                return Stage4MockResponse(statusCode: 200, data: validJPEG)
            }
            return Stage4MockResponse(statusCode: 404, data: Data())
        }

        await env.manager.resumeChapter(albumId: albumId, chapterId: chapter2Id)
        await env.manager.waitForIdle()

        let resumedSnapshot = await env.manager.snapshots().first { $0.chapterId == chapter2Id }
        XCTAssertEqual(resumedSnapshot?.status, .completed)
        XCTAssertEqual(resumedSnapshot?.completedPages, 8)
    }

    // MARK: - 3. Integrity Check & Selective Auto-Repair

    func testIntegrityCheckDetectsMissingZeroByteAndHTMLCorruptPagesAndRepairsOnlyBrokenPages() async throws {
        let (docsURL, _) = try makeIsolatedDirectories()
        let albumId = "310000"
        let chapterId = "310001"
        let albumTitle = "Integrity Test"
        let pageNames = (1...5).map { String(format: "%05d.jpg", $0) }
        let validJPEG = try makeSolidJPEGData(width: 24, height: 36)
        let ts = fixedTimestamp

        let env = try makeDownloadEnvironment(docsURL: docsURL) { request in
            if request.path == "/chapter" {
                let payload: [String: Any] = [
                    "id": chapterId,
                    "name": "第1話",
                    "series_id": albumId,
                    "sort": 1,
                    "images": pageNames,
                    "series": [["id": chapterId, "sort": 1, "name": "第1話"]]
                ]
                return Stage4MockResponse(statusCode: 200, data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts))
            }
            if request.path == "/chapter_view_template" {
                return Stage4MockResponse(statusCode: 200, data: Data("<script>var scramble_id = 999999;</script>".utf8))
            }
            if request.path.hasPrefix("/media/photos/") {
                return Stage4MockResponse(statusCode: 200, data: validJPEG)
            }
            return Stage4MockResponse(statusCode: 404, data: Data())
        }

        let album = JMAlbumDetail(
            id: albumId,
            name: albumTitle,
            chapters: [JMChapterSummary(id: chapterId, sort: 1, name: "第1話")]
        )
        _ = try await env.manager.enqueue(album: album, chapters: album.chapters)
        await env.manager.waitForIdle()

        let chapterDir = try XCTUnwrap(
            JMOfflineLocator.chapterDirectoryURL(
                albumId: albumId,
                albumTitle: albumTitle,
                chapterSort: 1,
                photoId: chapterId,
                documentsURL: docsURL
            )
        )

        // Corrupt pages 2 (missing), 3 (0-byte), 4 (HTML payload). Keep 1 and 5 valid.
        try FileManager.default.removeItem(at: chapterDir.appendingPathComponent("00002.jpg"))
        try Data().write(to: chapterDir.appendingPathComponent("00003.jpg"))
        try Data("<html><body>502 Bad Gateway</body></html>".utf8).write(
            to: chapterDir.appendingPathComponent("00004.jpg")
        )

        await env.transport.resetMetrics()
        let report = try await env.manager.verifyChapterIntegrity(
            albumId: albumId,
            chapterId: chapterId,
            autoRepair: true
        )

        XCTAssertFalse(report.isHealthy)
        XCTAssertEqual(report.totalPages, 5)
        XCTAssertEqual(report.validPages, 2)
        XCTAssertEqual(report.missingPageNumbers, [2])
        XCTAssertEqual(report.corruptedPageNumbers, [3, 4])
        XCTAssertEqual(report.issuePageNumbers, [2, 3, 4])

        await env.manager.waitForIdle()

        let repairedImageRequests = await env.transport.imageRequests().map {
            URL(fileURLWithPath: $0.path).lastPathComponent
        }
        XCTAssertEqual(Set(repairedImageRequests), Set(["00002.jpg", "00003.jpg", "00004.jpg"]))
        XCTAssertFalse(repairedImageRequests.contains("00001.jpg"))
        XCTAssertFalse(repairedImageRequests.contains("00005.jpg"))

        let postRepairReport = try await env.manager.verifyChapterIntegrity(
            albumId: albumId,
            chapterId: chapterId,
            autoRepair: false
        )
        XCTAssertTrue(postRepairReport.isHealthy)
        XCTAssertEqual(postRepairReport.validPages, 5)
    }

    // MARK: - 4. Offline Instant-Open in AlbumDetailViewModel & ComicReaderViewModel

    @MainActor
    func testOfflineInstantOpenWhenTransportThrowsNotConnectedToInternet() async throws {
        let (docsURL, _) = try makeIsolatedDirectories()
        let albumId = "456789"
        let albumTitle = "Offline Instant Read"
        let ch1Id = "456790"
        let ch2Id = "456791"

        let ch1Dir = try XCTUnwrap(
            JMOfflineLocator.chapterDirectoryURL(
                albumId: albumId,
                albumTitle: albumTitle,
                chapterSort: 1,
                photoId: ch1Id,
                documentsURL: docsURL
            )
        )
        let ch2Dir = try XCTUnwrap(
            JMOfflineLocator.chapterDirectoryURL(
                albumId: albumId,
                albumTitle: albumTitle,
                chapterSort: 2,
                photoId: ch2Id,
                documentsURL: docsURL
            )
        )
        try FileManager.default.createDirectory(at: ch1Dir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: ch2Dir, withIntermediateDirectories: true)

        let pageData = try makeSolidJPEGData(width: 40, height: 60)
        try pageData.write(to: ch1Dir.appendingPathComponent("00001.jpg"))
        try pageData.write(to: ch1Dir.appendingPathComponent("00002.jpg"))
        try pageData.write(to: ch2Dir.appendingPathComponent("00001.jpg"))

        let metadata = JMOfflineMetadata(
            albumId: albumId,
            title: albumTitle,
            sanitizedTitle: JMOfflineLocator.sanitizeTitle(albumTitle),
            authors: ["Offline Author"],
            albumDescription: "Saved offline description",
            tags: ["全彩"],
            totalChapters: 2,
            totalPages: 3,
            chapters: [
                JMOfflineChapterMetadata(
                    chapterId: ch1Id,
                    chapterOrder: 1,
                    chapterTitle: "第一章 本地",
                    pageCount: 2,
                    completedPages: 2,
                    isCompleted: true
                ),
                JMOfflineChapterMetadata(
                    chapterId: ch2Id,
                    chapterOrder: 2,
                    chapterTitle: "第二章 完结",
                    pageCount: 1,
                    completedPages: 1,
                    isCompleted: true
                )
            ]
        )
        _ = try JMOfflineLocator.saveMetadata(metadata, documentsURL: docsURL)

        let suiteName = "test.JMStage4Tests.offline.\(UUID().uuidString)"
        addTeardownBlock {
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }

        let offlineTransport = Stage4MockTransport { _ in
            throw URLError(.notConnectedToInternet)
        }
        let domainManager = JMDomainManager(
            transport: offlineTransport,
            userDefaultsSuiteName: suiteName
        )
        let apiClient = JMApiClient(domainManager: domainManager, transport: offlineTransport)
        let imageLoader = JMImageLoader(
            domainManager: domainManager,
            transport: offlineTransport,
            cacheDirectoryURL: docsURL.appendingPathComponent("Cache", isDirectory: true)
        )

        let detailVM = AlbumDetailViewModel(
            albumId: albumId,
            apiClient: apiClient,
            documentsURL: docsURL
        )
        await detailVM.load()

        XCTAssertNotNil(detailVM.detail)
        XCTAssertEqual(detailVM.detail?.id, albumId)
        XCTAssertEqual(detailVM.detail?.name, albumTitle)
        XCTAssertEqual(detailVM.detail?.chapters.count, 2)
        XCTAssertTrue(detailVM.isOfflineDetail)
        XCTAssertNil(detailVM.errorMessage)
        XCTAssertFalse(detailVM.isLoading)

        let initialRequests = await offlineTransport.requests()
        await offlineTransport.resetMetrics()

        // Reader opened with minimal context (no chapters list, empty chapter title) must hydrate from metadata.json
        let readerContext = JMReaderContext(
            albumId: albumId,
            albumTitle: albumTitle,
            chapterId: ch1Id,
            chapterTitle: "",
            chapterSort: 1,
            chapters: []
        )
        let readerVM = ComicReaderViewModel(
            appState: AppState(),
            context: readerContext,
            apiClient: apiClient,
            imageLoader: imageLoader,
            domainManager: domainManager,
            documentsURL: docsURL
        )

        await readerVM.loadChapter()

        XCTAssertTrue(readerVM.isOfflineChapter)
        XCTAssertNil(readerVM.chapterErrorMessage)
        XCTAssertEqual(readerVM.totalPages, 2)
        XCTAssertEqual(readerVM.chapters.count, 2)
        XCTAssertEqual(readerVM.currentChapterTitle, "第一章 本地")
        XCTAssertTrue(readerVM.hasNextChapter)
        XCTAssertEqual(readerVM.nextChapter?.id, ch2Id)

        await readerVM.loadPageIfNeeded(index: 0)
        XCTAssertNotNil(readerVM.pageState(for: 0).image)

        let readerRequests = await offlineTransport.requests()
        XCTAssertTrue(readerRequests.isEmpty, "Offline reader should make 0 network calls, got \(readerRequests.count)")
        XCTAssertFalse(initialRequests.isEmpty)
    }

    // MARK: - 5. ArchiveExporter (.cbz STORE ZIP & .pdf) + Info.plist Keys

    func testArchiveExporterCRC32StoreZIPPDFAndInfoPlist() async throws {
        // 1. CRC-32 IEEE 802.3 vector
        XCTAssertEqual(ArchiveExporter.crc32(Data("123456789".utf8)), 0xCBF4_3926)

        // 2. Export multi-chapter album to .cbz and .pdf
        let (docsURL, exportURL) = try makeIsolatedDirectories()
        let albumId = "555111"
        let albumTitle = "Export: Album/Vol.1"

        let ch1Dir = try XCTUnwrap(
            JMOfflineLocator.chapterDirectoryURL(
                albumId: albumId,
                albumTitle: albumTitle,
                chapterSort: 1,
                photoId: "555112",
                documentsURL: docsURL
            )
        )
        let ch2Dir = try XCTUnwrap(
            JMOfflineLocator.chapterDirectoryURL(
                albumId: albumId,
                albumTitle: albumTitle,
                chapterSort: 2,
                photoId: "555113",
                documentsURL: docsURL
            )
        )
        try FileManager.default.createDirectory(at: ch1Dir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: ch2Dir, withIntermediateDirectories: true)

        let page1 = try makeSolidJPEGData(width: 24, height: 32, color: .red)
        let page2 = try makeSolidJPEGData(width: 24, height: 32, color: .green)
        let page3 = try makeSolidJPEGData(width: 24, height: 32, color: .blue)

        try page1.write(to: ch1Dir.appendingPathComponent("00001.jpg"))
        try page2.write(to: ch1Dir.appendingPathComponent("00002.jpg"))
        try page3.write(to: ch2Dir.appendingPathComponent("00001.jpg"))

        let cbzResult = try await ArchiveExporter.exportAlbum(
            albumId: albumId,
            albumTitle: albumTitle,
            format: .cbz,
            documentsURL: docsURL,
            outputDirectoryURL: exportURL
        )
        XCTAssertEqual(cbzResult.format, .cbz)
        XCTAssertEqual(cbzResult.pageCount, 3)
        XCTAssertGreaterThan(cbzResult.byteSize, 0)
        XCTAssertEqual(cbzResult.fileURL.pathExtension.lowercased(), "cbz")

        let zipData = try Data(contentsOf: cbzResult.fileURL)
        let parsedEntries = parseUncompressedZIPEntries(from: zipData)
        XCTAssertEqual(parsedEntries.count, 4, "Expected 3 page images + ComicInfo.xml")

        let expectedPayloads = [
            ("001_555112/00001.jpg", page1),
            ("001_555112/00002.jpg", page2),
            ("002_555113/00001.jpg", page3)
        ]

        for (index, (expectedPath, expectedPayload)) in expectedPayloads.enumerated() {
            XCTAssertEqual(parsedEntries[index].path, expectedPath)
            XCTAssertEqual(parsedEntries[index].data, expectedPayload)
        }
        XCTAssertEqual(parsedEntries[3].path, "ComicInfo.xml")
        let fallbackComicInfo = try parseComicInfoXML(parsedEntries[3].data)
        XCTAssertEqual(fallbackComicInfo["PageCount"], "3")
        XCTAssertEqual(fallbackComicInfo["Notes"], "JM\(albumId)")

        // 3. Export to .pdf and verify PDFDocument page count
        let pdfResult = try await ArchiveExporter.exportAlbum(
            albumId: albumId,
            albumTitle: albumTitle,
            format: .pdf,
            documentsURL: docsURL,
            outputDirectoryURL: exportURL
        )
        XCTAssertEqual(pdfResult.format, .pdf)
        XCTAssertEqual(pdfResult.pageCount, 3)
        XCTAssertGreaterThan(pdfResult.byteSize, 0)
        let pdfDoc = try XCTUnwrap(PDFDocument(url: pdfResult.fileURL))
        XCTAssertEqual(pdfDoc.pageCount, 3)

        // 4. Single chapter export
        let ch1CBZ = try await ArchiveExporter.exportChapter(
            albumId: albumId,
            albumTitle: albumTitle,
            chapterOrder: 1,
            chapterId: "555112",
            format: .cbz,
            documentsURL: docsURL,
            outputDirectoryURL: exportURL
        )
        XCTAssertEqual(ch1CBZ.pageCount, 2)
        XCTAssertTrue(ch1CBZ.fileURL.lastPathComponent.contains("_Ch001.cbz"))

        // 5. Verify Info.plist keys on the JMReader host app bundle
        let info = Bundle.main.infoDictionary ?? [:]
        XCTAssertEqual(info["UIFileSharingEnabled"] as? Bool, true)
        XCTAssertEqual(info["LSSupportsOpeningDocumentsInPlace"] as? Bool, true)
        let faceIdUsage = info["NSFaceIDUsageDescription"] as? String
        XCTAssertNotNil(faceIdUsage)
        XCTAssertFalse(faceIdUsage?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    func testStreamingBuildPDFDimensionsPageCountAndOrientation() throws {
        let (_, exportURL) = try makeIsolatedDirectories()
        let pagesDir = exportURL.appendingPathComponent("SourcePages", isDirectory: true)
        try FileManager.default.createDirectory(at: pagesDir, withIntermediateDirectories: true)

        // Page 1: 120x180 two-tone image (top red, bottom blue) to verify upright orientation.
        let page1URL = pagesDir.appendingPathComponent("00001.jpg")
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let twoTone = UIGraphicsImageRenderer(size: CGSize(width: 120, height: 180), format: format).image { ctx in
            UIColor.red.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 120, height: 90))
            UIColor.blue.setFill()
            ctx.fill(CGRect(x: 0, y: 90, width: 120, height: 90))
        }
        try XCTUnwrap(twoTone.jpegData(compressionQuality: 0.95)).write(to: page1URL)

        // Page 2 & 3 with distinct aspect ratios.
        let page2URL = pagesDir.appendingPathComponent("00002.jpg")
        let page3URL = pagesDir.appendingPathComponent("00003.jpg")
        try makeSolidJPEGData(width: 200, height: 100, color: .green).write(to: page2URL)
        try makeSolidJPEGData(width: 84, height: 140, color: .orange).write(to: page3URL)

        let pdfURL = exportURL.appendingPathComponent("streaming_test.pdf")
        let byteSize = try ArchiveExporter.buildPDF(
            pageFileURLs: [page1URL, page2URL, page3URL],
            destinationURL: pdfURL
        )
        XCTAssertGreaterThan(byteSize, 0)

        let pdfData = try Data(contentsOf: pdfURL)
        XCTAssertEqual(pdfData.prefix(5), Data("%PDF-".utf8))

        let pdfDoc = try XCTUnwrap(PDFDocument(url: pdfURL))
        XCTAssertEqual(pdfDoc.pageCount, 3)

        let expectedSizes = [
            CGSize(width: 120, height: 180),
            CGSize(width: 200, height: 100),
            CGSize(width: 84, height: 140)
        ]
        for (idx, expectedSize) in expectedSizes.enumerated() {
            let page = try XCTUnwrap(pdfDoc.page(at: idx))
            let bounds = page.bounds(for: .mediaBox)
            XCTAssertEqual(bounds.width, expectedSize.width, accuracy: 0.5)
            XCTAssertEqual(bounds.height, expectedSize.height, accuracy: 0.5)
        }

        // Render page 0 via PDFPage thumbnail and verify top is red, bottom is blue (upright).
        let firstPage = try XCTUnwrap(pdfDoc.page(at: 0))
        let rendered = firstPage.thumbnail(of: CGSize(width: 120, height: 180), for: .mediaBox)
        let renderedCG = try XCTUnwrap(rendered.cgImage)
        let topPixel = try XCTUnwrap(pixelRGB(at: renderedCG.width / 2, y: 10, in: renderedCG))
        let bottomPixel = try XCTUnwrap(pixelRGB(at: renderedCG.width / 2, y: renderedCG.height - 10, in: renderedCG))
        XCTAssertGreaterThan(topPixel.r, 180)
        XCTAssertLessThan(topPixel.b, 80)
        XCTAssertGreaterThan(bottomPixel.b, 180)
        XCTAssertLessThan(bottomPixel.r, 80)

        // Invalid source image must throw invalidSourceImage and clean up temporary .part files.
        let corruptURL = pagesDir.appendingPathComponent("corrupt.jpg")
        try Data("<html>not an image</html>".utf8).write(to: corruptURL)
        let failedPDFURL = exportURL.appendingPathComponent("should_fail.pdf")
        XCTAssertThrowsError(
            try ArchiveExporter.buildPDF(pageFileURLs: [page1URL, corruptURL], destinationURL: failedPDFURL)
        ) { error in
            XCTAssertEqual(error as? JMArchiveExportError, .invalidSourceImage(path: corruptURL.path))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: failedPDFURL.path))
        let remainingPartFiles = (try FileManager.default.contentsOfDirectory(
            at: exportURL,
            includingPropertiesForKeys: nil,
            options: []
        )).filter { $0.pathExtension == "part" }
        XCTAssertTrue(remainingPartFiles.isEmpty)
    }

    @MainActor
    func testCBZExportIncludesEscapedComicInfoXMLForAlbumAndChapter() async throws {
        let (docsURL, exportURL) = try makeIsolatedDirectories()
        let albumId = "666222"
        let albumTitle = #"Tom & Jerry <Vol.1> "Special" 'Ed'"#
        let chapterId = "666223"
        let chapterTitle = #"第1话 <序章> & "开始" 'A'"#

        let chDir = try XCTUnwrap(
            JMOfflineLocator.chapterDirectoryURL(
                albumId: albumId,
                albumTitle: albumTitle,
                chapterSort: 1,
                photoId: chapterId,
                documentsURL: docsURL
            )
        )
        try FileManager.default.createDirectory(at: chDir, withIntermediateDirectories: true)

        let page1 = try makeSolidJPEGData(width: 30, height: 40, color: .red)
        let page2 = try makeSolidJPEGData(width: 30, height: 40, color: .blue)
        try page1.write(to: chDir.appendingPathComponent("00001.jpg"))
        try page2.write(to: chDir.appendingPathComponent("00002.jpg"))

        let metadata = JMOfflineMetadata(
            albumId: albumId,
            title: albumTitle,
            sanitizedTitle: JMOfflineLocator.sanitizeTitle(albumTitle),
            authors: ["Alice & Bob", "C<D>"],
            albumDescription: #"Summary with <tags> & "quotes" 'single'"#,
            tags: ["纯爱 & 甜", "A<B>"],
            totalChapters: 1,
            totalPages: 2,
            chapters: [
                JMOfflineChapterMetadata(
                    chapterId: chapterId,
                    chapterOrder: 1,
                    chapterTitle: chapterTitle,
                    pageCount: 2,
                    completedPages: 2,
                    isCompleted: true
                )
            ]
        )
        _ = try JMOfflineLocator.saveMetadata(metadata, documentsURL: docsURL)

        // 1. Album CBZ export automatically loads metadata.json and embeds escaped ComicInfo.xml
        let albumCBZ = try await ArchiveExporter.exportAlbum(
            albumId: albumId,
            albumTitle: albumTitle,
            format: .cbz,
            documentsURL: docsURL,
            outputDirectoryURL: exportURL
        )
        XCTAssertEqual(albumCBZ.pageCount, 2)

        let albumZipEntries = parseUncompressedZIPEntries(from: try Data(contentsOf: albumCBZ.fileURL))
        XCTAssertEqual(albumZipEntries.count, 3)
        XCTAssertEqual(albumZipEntries[0].path, "001_\(chapterId)/00001.jpg")
        XCTAssertEqual(albumZipEntries[0].data, page1)
        XCTAssertEqual(albumZipEntries[1].path, "001_\(chapterId)/00002.jpg")
        XCTAssertEqual(albumZipEntries[1].data, page2)
        XCTAssertEqual(albumZipEntries[2].path, "ComicInfo.xml")

        let albumXMLRaw = try XCTUnwrap(String(data: albumZipEntries[2].data, encoding: .utf8))
        XCTAssertTrue(albumXMLRaw.contains("&amp;"))
        XCTAssertTrue(albumXMLRaw.contains("&lt;"))
        XCTAssertTrue(albumXMLRaw.contains("&gt;"))
        XCTAssertTrue(albumXMLRaw.contains("&quot;"))
        XCTAssertTrue(albumXMLRaw.contains("&apos;"))

        let albumInfo = try parseComicInfoXML(albumZipEntries[2].data)
        XCTAssertEqual(albumInfo["Title"], albumTitle)
        XCTAssertEqual(albumInfo["Series"], albumTitle)
        XCTAssertNil(albumInfo["Number"])
        XCTAssertEqual(albumInfo["Writer"], "Alice & Bob, C<D>")
        XCTAssertEqual(albumInfo["Summary"], #"Summary with <tags> & "quotes" 'single'"#)
        XCTAssertEqual(albumInfo["Tags"], "纯爱 & 甜, A<B>")
        XCTAssertEqual(albumInfo["PageCount"], "2")
        XCTAssertEqual(albumInfo["Web"], "https://18comic.vip/album/\(albumId)")
        XCTAssertEqual(albumInfo["Notes"], "JM\(albumId)")

        // 2. Single chapter CBZ export includes <Number> and chapter title in <Title>
        let chapterCBZ = try await ArchiveExporter.exportChapter(
            albumId: albumId,
            albumTitle: albumTitle,
            chapterOrder: 1,
            chapterId: chapterId,
            format: .cbz,
            documentsURL: docsURL,
            outputDirectoryURL: exportURL
        )
        XCTAssertEqual(chapterCBZ.pageCount, 2)

        let chapterZipEntries = parseUncompressedZIPEntries(from: try Data(contentsOf: chapterCBZ.fileURL))
        let chapterComicInfoEntry = try XCTUnwrap(chapterZipEntries.first { $0.path == "ComicInfo.xml" })
        let chapterInfo = try parseComicInfoXML(chapterComicInfoEntry.data)
        XCTAssertEqual(chapterInfo["Title"], chapterTitle)
        XCTAssertEqual(chapterInfo["Series"], albumTitle)
        XCTAssertEqual(chapterInfo["Number"], "1")
        XCTAssertEqual(chapterInfo["Writer"], "Alice & Bob, C<D>")
        XCTAssertEqual(chapterInfo["PageCount"], "2")
        XCTAssertEqual(chapterInfo["Notes"], "JM\(albumId)")

        // 3. BookshelfViewModel.exportMetadata merges DownloadedAlbum fields when metadata.json lacks them
        let sparseMetadata = JMOfflineMetadata(
            albumId: "777333",
            title: "Sparse Album",
            sanitizedTitle: "Sparse Album",
            authors: [],
            albumDescription: "",
            tags: [],
            totalChapters: 1,
            totalPages: 1,
            chapters: []
        )
        _ = try JMOfflineLocator.saveMetadata(sparseMetadata, documentsURL: docsURL)

        let modelChapter = DownloadedChapter(
            albumId: "777333",
            chapterId: "777334",
            chapterTitle: "第一章 来自数据库",
            chapterOrder: 1,
            status: .completed,
            totalPages: 5,
            completedPages: 5
        )
        let modelAlbum = DownloadedAlbum(
            albumId: "777333",
            title: "Sparse Album",
            sanitizedTitle: "Sparse Album",
            author: "Model Author A, Model Author B",
            albumDescription: "Model description",
            tags: ["TagA", "TagB"],
            totalChaptersCount: 1,
            chapters: [modelChapter]
        )
        let bookshelfVM = BookshelfViewModel(appState: AppState())
        let merged = bookshelfVM.exportMetadata(for: modelAlbum, documentsURL: docsURL)
        XCTAssertEqual(merged.authors, ["Model Author A", "Model Author B"])
        XCTAssertEqual(merged.albumDescription, "Model description")
        XCTAssertEqual(merged.tags, ["TagA", "TagB"])
        XCTAssertEqual(merged.chapters.count, 1)
        XCTAssertEqual(merged.chapters[0].chapterTitle, "第一章 来自数据库")
    }

    func testCleanupTemporaryExportsRemovesExpiredAndKeepsFreshFiles() throws {
        let (_, exportURL) = try makeIsolatedDirectories()
        let fileManager = FileManager.default

        let expiredCBZ = exportURL.appendingPathComponent("JM100_Old.cbz")
        let expiredPart = exportURL.appendingPathComponent(".JM100_Old.pdf.1234.part")
        let freshPDF = exportURL.appendingPathComponent("JM200_Fresh.pdf")
        let nestedDir = exportURL.appendingPathComponent("NestedDir", isDirectory: true)

        try Data("old cbz".utf8).write(to: expiredCBZ)
        try Data("old part".utf8).write(to: expiredPart)
        try Data("fresh pdf".utf8).write(to: freshPDF)
        try fileManager.createDirectory(at: nestedDir, withIntermediateDirectories: true)

        let twoHoursAgo = Date().addingTimeInterval(-7200)
        try fileManager.setAttributes([.modificationDate: twoHoursAgo], ofItemAtPath: expiredCBZ.path)
        try fileManager.setAttributes([.modificationDate: twoHoursAgo], ofItemAtPath: expiredPart.path)

        ArchiveExporter.cleanupTemporaryExports(olderThan: 3600, outputDirectoryURL: exportURL)

        XCTAssertFalse(fileManager.fileExists(atPath: expiredCBZ.path))
        XCTAssertFalse(fileManager.fileExists(atPath: expiredPart.path))
        XCTAssertTrue(fileManager.fileExists(atPath: freshPDF.path))
        XCTAssertTrue(fileManager.fileExists(atPath: nestedDir.path))

        // maxAge <= 0 removes all remaining files inside exportURL.
        ArchiveExporter.cleanupTemporaryExports(olderThan: 0, outputDirectoryURL: exportURL)
        XCTAssertFalse(fileManager.fileExists(atPath: freshPDF.path))
        XCTAssertTrue(fileManager.fileExists(atPath: nestedDir.path))

        // Missing directory must be safely ignored.
        let missingDir = exportURL.appendingPathComponent("DoesNotExist", isDirectory: true)
        ArchiveExporter.cleanupTemporaryExports(olderThan: 3600, outputDirectoryURL: missingDir)
    }

    // MARK: - 6. AppLockManager State Transitions & ScenePhase Blur

    @MainActor
    func testAppLockManagerStateTransitionsAndGaussianBlurVisibility() async {
        let suiteName = "test.JMStage4Tests.applock.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suiteName)
        }

        // 1. Auth failure prevents enabling app lock
        let failingEvaluator = MockLocalAuthEvaluator(
            biometricKind: .faceID,
            canEvaluate: (true, nil),
            evaluateResult: .failure(LAError(.userCancel))
        )
        let manager1 = AppLockManager(userDefaults: defaults, evaluator: failingEvaluator)
        XCTAssertFalse(manager1.isAppLockEnabled)
        XCTAssertFalse(manager1.isLocked)

        let enabledOnFail = await manager1.setAppLockEnabled(true)
        XCTAssertFalse(enabledOnFail)
        XCTAssertFalse(manager1.isAppLockEnabled)
        XCTAssertNotNil(manager1.authErrorMessage)

        // 2. Auth success enables app lock and background blur
        let successEvaluator = MockLocalAuthEvaluator(
            biometricKind: .faceID,
            canEvaluate: (true, nil),
            evaluateResult: .success(true)
        )
        let manager2 = AppLockManager(userDefaults: defaults, evaluator: successEvaluator)
        let enabledOnSuccess = await manager2.setAppLockEnabled(true)
        XCTAssertTrue(enabledOnSuccess)
        XCTAssertTrue(manager2.isAppLockEnabled)
        XCTAssertTrue(manager2.isBackgroundBlurEnabled)
        XCTAssertFalse(manager2.isLocked)

        // 3. Cold launch with persisted lock enabled starts locked and shows blur overlay
        let coldLaunchManager = AppLockManager(userDefaults: defaults, evaluator: successEvaluator)
        XCTAssertTrue(coldLaunchManager.isAppLockEnabled)
        XCTAssertTrue(coldLaunchManager.isLocked)
        XCTAssertTrue(coldLaunchManager.shouldShowBlurOverlay(for: .active))

        // Unlocking clears lock and hides blur overlay in .active
        let unlocked = await coldLaunchManager.unlock()
        XCTAssertTrue(unlocked)
        XCTAssertFalse(coldLaunchManager.isLocked)
        XCTAssertFalse(coldLaunchManager.shouldShowBlurOverlay(for: .active))

        // 4. `.inactive` must NOT lock (prevents Face ID loop), while blur overlay protects App Switcher
        let callsBeforeInactive = successEvaluator.evaluateCallCount()
        coldLaunchManager.handleScenePhaseChange(to: .inactive)
        XCTAssertFalse(coldLaunchManager.isLocked)
        XCTAssertTrue(coldLaunchManager.shouldShowBlurOverlay(for: .inactive))
        XCTAssertEqual(successEvaluator.evaluateCallCount(), callsBeforeInactive)

        // Returning to `.active` from `.inactive` hides blur and does not prompt auth
        coldLaunchManager.handleScenePhaseChange(to: .active)
        XCTAssertFalse(coldLaunchManager.isLocked)
        XCTAssertFalse(coldLaunchManager.shouldShowBlurOverlay(for: .active))
        XCTAssertEqual(successEvaluator.evaluateCallCount(), callsBeforeInactive)

        // 5. `.background` DOES lock and keeps Gaussian blur visible
        coldLaunchManager.handleScenePhaseChange(to: .background)
        XCTAssertTrue(coldLaunchManager.isLocked)
        XCTAssertTrue(coldLaunchManager.shouldShowBlurOverlay(for: .background))

        // 6. Clipboard inspection is gated when AppState is locked
        let appState = AppState(isAppLocked: true)
        appState.inspectClipboardIfChanged()
        XCTAssertNil(appState.detectedClipboardAlbumId)
    }

    // MARK: - 7. P2-1 & P2-2: Wi-Fi Guard, Standalone Cover, Bookshelf Search/Sort/Batch, Update Check

    func testWifiOnlyGuardPausesActiveAndQueuedChaptersOnCellularAndAutoResumesOnWifi() async throws {
        let (docsURL, _) = try makeIsolatedDirectories()
        let albumId = "810000"
        let ch1Id = "810001"
        let ch2Id = "810002"
        let ch3Id = "810003"
        let pages = (1...6).map { String(format: "%05d.jpg", $0) }
        let validJPEG = try makeSolidJPEGData(width: 24, height: 32, color: .systemTeal)
        let ts = fixedTimestamp

        let env = try makeDownloadEnvironment(docsURL: docsURL) { request in
            if request.path == "/chapter" {
                let id = request.queryItems["id"] ?? ch1Id
                let payload: [String: Any] = [
                    "id": id,
                    "name": "第\(id)话",
                    "series_id": albumId,
                    "sort": id == ch1Id ? 1 : (id == ch2Id ? 2 : 3),
                    "images": pages,
                    "series": [
                        ["id": ch1Id, "sort": 1, "name": "第1话"],
                        ["id": ch2Id, "sort": 2, "name": "第2话"],
                        ["id": ch3Id, "sort": 3, "name": "第3话"]
                    ]
                ]
                return Stage4MockResponse(statusCode: 200, data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts))
            }
            if request.path == "/chapter_view_template" {
                return Stage4MockResponse(statusCode: 200, data: Data("<script>var scramble_id = 999999;</script>".utf8))
            }
            if request.path.hasPrefix("/media/photos/") {
                try await Task.sleep(for: .milliseconds(90))
                return Stage4MockResponse(statusCode: 200, data: validJPEG)
            }
            return Stage4MockResponse(statusCode: 404, data: Data())
        }

        let initialWifiOnly = await env.manager.isWifiOnlyEnabled()
        let initialCellularPaused = await env.manager.isPausedForCellular()
        XCTAssertFalse(initialWifiOnly)
        XCTAssertFalse(initialCellularPaused)

        await env.manager.handleNetworkPathChanged(isCellularOrExpensive: false)
        await env.manager.setWifiOnlyEnabled(true)
        let enabledWifiOnly = await env.manager.isWifiOnlyEnabled()
        XCTAssertTrue(enabledWifiOnly)

        let album = JMAlbumDetail(
            id: albumId,
            name: "Wi-Fi Guard Album",
            chapters: [
                JMChapterSummary(id: ch1Id, sort: 1, name: "第1话"),
                JMChapterSummary(id: ch2Id, sort: 2, name: "第2话"),
                JMChapterSummary(id: ch3Id, sort: 3, name: "第3话")
            ]
        )

        _ = try await env.manager.enqueue(album: album, chapters: [album.chapters[0], album.chapters[1]])
        try await Task.sleep(for: .milliseconds(50))

        // Transition to cellular while ch1 is active and ch2 is queued.
        await env.manager.handleNetworkPathChanged(isCellularOrExpensive: true)
        await env.manager.waitForIdle()

        let pausedForCellular = await env.manager.isPausedForCellular()
        XCTAssertTrue(pausedForCellular)

        let pausedSnapshots = await env.manager.snapshots()
        XCTAssertEqual(pausedSnapshots.first(where: { $0.chapterId == ch1Id })?.status, .paused)
        XCTAssertEqual(pausedSnapshots.first(where: { $0.chapterId == ch2Id })?.status, .paused)

        // Enqueueing a 3rd chapter while on cellular must remain paused without downloading pages.
        await env.transport.resetMetrics()
        _ = try await env.manager.enqueue(album: album, chapters: [album.chapters[2]])
        await env.manager.waitForIdle()
        let cellularImageRequests = await env.transport.imageRequests()
        XCTAssertTrue(cellularImageRequests.isEmpty)
        let ch3PausedStatus = await env.manager.snapshots().first(where: { $0.chapterId == ch3Id })?.status
        XCTAssertEqual(ch3PausedStatus, .paused)

        // Speed up responses and return to Wi-Fi: all paused-for-cellular chapters must auto-resume and complete.
        await env.transport.setHandler { request in
            if request.path == "/chapter" {
                let id = request.queryItems["id"] ?? ch1Id
                let payload: [String: Any] = [
                    "id": id,
                    "name": "第\(id)话",
                    "series_id": albumId,
                    "sort": id == ch1Id ? 1 : (id == ch2Id ? 2 : 3),
                    "images": pages,
                    "series": [
                        ["id": ch1Id, "sort": 1, "name": "第1话"],
                        ["id": ch2Id, "sort": 2, "name": "第2话"],
                        ["id": ch3Id, "sort": 3, "name": "第3话"]
                    ]
                ]
                return Stage4MockResponse(statusCode: 200, data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts))
            }
            if request.path == "/chapter_view_template" {
                return Stage4MockResponse(statusCode: 200, data: Data("<script>var scramble_id = 999999;</script>".utf8))
            }
            if request.path.hasPrefix("/media/photos/") {
                return Stage4MockResponse(statusCode: 200, data: validJPEG)
            }
            return Stage4MockResponse(statusCode: 404, data: Data())
        }

        await env.manager.handleNetworkPathChanged(isCellularOrExpensive: false)
        await env.manager.waitForIdle()

        let pausedAfterWifi = await env.manager.isPausedForCellular()
        XCTAssertFalse(pausedAfterWifi)

        let finalSnapshots = await env.manager.snapshots()
        XCTAssertEqual(finalSnapshots.count, 3)
        XCTAssertTrue(finalSnapshots.allSatisfy { $0.status == .completed && $0.completedPages == 6 })
    }

    func testStandaloneOfflineCoverSavingFailoverAndLocatorResolution() async throws {
        let (docsURL, _) = try makeIsolatedDirectories()
        let albumId = "888001"
        let chapterId = "888002"
        let albumTitle = "Cover: Test/Album"
        let coverJPEG = try makeSolidJPEGData(width: 48, height: 64, color: .systemRed)
        let pageJPEG = try makeSolidJPEGData(width: 24, height: 32, color: .systemBlue)
        let ts = fixedTimestamp
        let firstCDN = JMConstants.builtinImageDomains[0]

        let env = try makeDownloadEnvironment(docsURL: docsURL) { request in
            if request.path == "/media/albums/\(albumId)_3x4.jpg" {
                // Force failover from the primary CDN domain to a backup CDN domain.
                if request.url.host == firstCDN {
                    return Stage4MockResponse(statusCode: 502, data: Data("<html>502</html>".utf8))
                }
                return Stage4MockResponse(statusCode: 200, data: coverJPEG)
            }
            if request.path == "/chapter" {
                let payload: [String: Any] = [
                    "id": chapterId,
                    "name": "第1話",
                    "series_id": albumId,
                    "sort": 1,
                    "images": ["00001.jpg", "00002.jpg"],
                    "series": [["id": chapterId, "sort": 1, "name": "第1話"]]
                ]
                return Stage4MockResponse(statusCode: 200, data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts))
            }
            if request.path == "/chapter_view_template" {
                return Stage4MockResponse(statusCode: 200, data: Data("<script>var scramble_id = 999999;</script>".utf8))
            }
            if request.path.hasPrefix("/media/photos/") {
                return Stage4MockResponse(statusCode: 200, data: pageJPEG)
            }
            return Stage4MockResponse(statusCode: 404, data: Data())
        }

        let album = JMAlbumDetail(
            id: albumId,
            name: albumTitle,
            chapters: [JMChapterSummary(id: chapterId, sort: 1, name: "第1話")]
        )

        _ = try await env.manager.enqueue(album: album, chapters: album.chapters)
        await env.manager.waitForIdle()

        let expectedCoverURL = try XCTUnwrap(
            JMOfflineLocator.coverFileURL(
                albumId: albumId,
                albumTitle: albumTitle,
                documentsURL: docsURL
            )
        )
        XCTAssertEqual(expectedCoverURL.lastPathComponent, "cover.jpg")
        XCTAssertTrue(FileManager.default.fileExists(atPath: expectedCoverURL.path))
        XCTAssertTrue(JMOfflineLocator.isValidLocalImageFile(at: expectedCoverURL))

        // Exact title match
        let resolvedExact = JMOfflineLocator.existingCoverFileURL(
            albumId: albumId,
            albumTitle: albumTitle,
            documentsURL: docsURL
        )
        XCTAssertEqual(resolvedExact?.standardizedFileURL, expectedCoverURL.standardizedFileURL)

        // Fallback across JM{aid}_* even if title changed or is omitted
        let resolvedFallback = JMOfflineLocator.existingCoverFileURL(
            albumId: albumId,
            albumTitle: "Renamed Title",
            documentsURL: docsURL
        )
        XCTAssertEqual(resolvedFallback?.standardizedFileURL, expectedCoverURL.standardizedFileURL)

        let resolvedWithoutTitle = JMOfflineLocator.existingCoverFileURL(
            albumId: albumId,
            albumTitle: nil,
            documentsURL: docsURL
        )
        XCTAssertEqual(resolvedWithoutTitle?.standardizedFileURL, expectedCoverURL.standardizedFileURL)

        // Corrupted cover.jpg must be rejected by existingCoverFileURL
        try Data("<html>corrupt</html>".utf8).write(to: expectedCoverURL)
        XCTAssertNil(
            JMOfflineLocator.existingCoverFileURL(
                albumId: albumId,
                albumTitle: albumTitle,
                documentsURL: docsURL
            )
        )
    }

    @MainActor
    func testBookshelfViewModelSearchSortAndBatchSelectionFreedBytes() async throws {
        let (docsURL, _) = try makeIsolatedDirectories()
        let env = try makeDownloadEnvironment(docsURL: docsURL) { _ in
            Stage4MockResponse(statusCode: 404, data: Data())
        }

        let context = env.container.mainContext
        let baseDate = Date(timeIntervalSince1970: 1_760_000_000)

        let albumA = DownloadedAlbum(
            albumId: "100111",
            title: "Beta Adventures",
            sanitizedTitle: "Beta Adventures",
            author: "Alice",
            tags: ["奇幻", "热血"],
            totalChaptersCount: 1,
            updatedAt: baseDate.addingTimeInterval(100)
        )
        let chA = DownloadedChapter(
            albumId: "100111",
            chapterId: "100112",
            chapterTitle: "第1话",
            chapterOrder: 1,
            status: .completed,
            totalPages: 10,
            completedPages: 10,
            byteSize: 3_000_000,
            album: albumA
        )
        albumA.chapters = [chA]

        let albumB = DownloadedAlbum(
            albumId: "200222",
            title: "Alpha Chronicle",
            sanitizedTitle: "Alpha Chronicle",
            author: "Bob",
            tags: ["校园", "纯爱"],
            totalChaptersCount: 1,
            updatedAt: baseDate.addingTimeInterval(300)
        )
        let chB = DownloadedChapter(
            albumId: "200222",
            chapterId: "200223",
            chapterTitle: "第1话",
            chapterOrder: 1,
            status: .completed,
            totalPages: 5,
            completedPages: 5,
            byteSize: 500_000,
            album: albumB
        )
        albumB.chapters = [chB]

        let albumC = DownloadedAlbum(
            albumId: "300333",
            title: "Gamma Story",
            sanitizedTitle: "Gamma Story",
            author: "Charlie",
            tags: ["科幻", "机甲"],
            totalChaptersCount: 2,
            updatedAt: baseDate.addingTimeInterval(200)
        )
        let chC1 = DownloadedChapter(
            albumId: "300333",
            chapterId: "300334",
            chapterTitle: "第1话",
            chapterOrder: 1,
            status: .completed,
            totalPages: 8,
            completedPages: 8,
            byteSize: 700_000,
            album: albumC
        )
        let chC2 = DownloadedChapter(
            albumId: "300333",
            chapterId: "300335",
            chapterTitle: "第2话",
            chapterOrder: 2,
            status: .completed,
            totalPages: 8,
            completedPages: 8,
            byteSize: 800_000,
            album: albumC
        )
        albumC.chapters = [chC1, chC2]

        for album in [albumA, albumB, albumC] {
            context.insert(album)
        }
        try context.save()

        let suiteName = "test.JMStage4Tests.bookshelf.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suiteName)
        }
        let appState = AppState(userDefaults: defaults)
        appState.attachModelContext(context)
        appState.attachDownloadManager(env.manager)

        let viewModel = BookshelfViewModel(appState: appState)
        let albums = [albumA, albumB, albumC]

        // 1. Sort ordering: updatedAt / byteSize / title
        viewModel.sortOption = .updatedAt
        XCTAssertEqual(viewModel.filteredAndSortedAlbums(from: albums).map(\.albumId), ["200222", "300333", "100111"])

        viewModel.sortOption = .byteSize
        XCTAssertEqual(viewModel.filteredAndSortedAlbums(from: albums).map(\.albumId), ["100111", "300333", "200222"])

        viewModel.sortOption = .title
        XCTAssertEqual(viewModel.filteredAndSortedAlbums(from: albums).map(\.albumId), ["200222", "100111", "300333"])

        // 2. Search filtering across title / author / id / JM{id} / tag (case-insensitive)
        viewModel.searchQuery = "gamma"
        XCTAssertEqual(viewModel.filteredAndSortedAlbums(from: albums).map(\.albumId), ["300333"])

        viewModel.searchQuery = "ALICE"
        XCTAssertEqual(viewModel.filteredAndSortedAlbums(from: albums).map(\.albumId), ["100111"])

        viewModel.searchQuery = "200222"
        XCTAssertEqual(viewModel.filteredAndSortedAlbums(from: albums).map(\.albumId), ["200222"])

        viewModel.searchQuery = "jm100111"
        XCTAssertEqual(viewModel.filteredAndSortedAlbums(from: albums).map(\.albumId), ["100111"])

        viewModel.searchQuery = "机甲"
        XCTAssertEqual(viewModel.filteredAndSortedAlbums(from: albums).map(\.albumId), ["300333"])

        viewModel.searchQuery = ""

        // 3. Multi-select freed-bytes calculation & batch deletion
        viewModel.isSelectionMode = true
        viewModel.toggleSelection("100111")
        viewModel.toggleSelection("300333")
        XCTAssertEqual(viewModel.selectedCount(in: albums), 2)
        XCTAssertEqual(viewModel.selectedByteSize(in: albums), 4_500_000)

        viewModel.selectAll(in: albums)
        XCTAssertTrue(viewModel.isAllSelected(in: albums))
        XCTAssertEqual(viewModel.selectedByteSize(in: albums), 5_000_000)

        viewModel.clearSelection()
        XCTAssertEqual(viewModel.selectedByteSize(in: albums), 0)

        viewModel.toggleSelection("100111")
        viewModel.toggleSelection("300333")
        await viewModel.deleteSelectedAlbums(from: albums)

        XCTAssertFalse(viewModel.isSelectionMode)
        XCTAssertTrue(viewModel.selectedAlbumIds.isEmpty)

        let remainingAlbums = try context.fetch(FetchDescriptor<DownloadedAlbum>())
        XCTAssertEqual(remainingAlbums.map(\.albumId), ["200222"])
    }

    func testCheckForNewChaptersDiffsRemoteAgainstLocalDownloadedChapters() async throws {
        let (docsURL, _) = try makeIsolatedDirectories()
        let ts = fixedTimestamp

        let env = try makeDownloadEnvironment(docsURL: docsURL) { request in
            if request.path == "/album" {
                let id = request.queryItems["id"] ?? ""
                if id == "900100" {
                    let payload: [String: Any] = [
                        "id": "900100",
                        "name": "Ongoing Series",
                        "author": ["Series Author"],
                        "description": "",
                        "series_id": "0",
                        "series": [
                            ["id": "900101", "sort": 1, "name": "第1话"],
                            ["id": "900102", "sort": 2, "name": "第2话"],
                            ["id": "900103", "sort": 3, "name": "第3话 新连载"],
                            ["id": "900104", "sort": 4, "name": "第4话 最新"]
                        ]
                    ]
                    return Stage4MockResponse(statusCode: 200, data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts))
                }
                if id == "900200" {
                    let payload: [String: Any] = [
                        "id": "900200",
                        "name": "Completed Series",
                        "author": ["Done Author"],
                        "description": "",
                        "series_id": "0",
                        "series": [
                            ["id": "900201", "sort": 1, "name": "第1话 完结"]
                        ]
                    ]
                    return Stage4MockResponse(statusCode: 200, data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts))
                }
            }
            return Stage4MockResponse(statusCode: 404, data: Data())
        }

        // Seed SwiftData with local chapters (including leading-zero chapterId to verify numeric comparison).
        try await MainActor.run {
            let context = env.container.mainContext
            let ongoing = DownloadedAlbum(
                albumId: "900100",
                title: "Ongoing Series",
                sanitizedTitle: "Ongoing Series",
                totalChaptersCount: 2
            )
            let localCh1 = DownloadedChapter(
                albumId: "900100",
                chapterId: "00900101",
                chapterTitle: "第1话",
                chapterOrder: 1,
                status: .completed,
                totalPages: 10,
                completedPages: 10,
                album: ongoing
            )
            let localCh2 = DownloadedChapter(
                albumId: "900100",
                chapterId: "900102",
                chapterTitle: "第2话",
                chapterOrder: 2,
                status: .completed,
                totalPages: 10,
                completedPages: 10,
                album: ongoing
            )
            ongoing.chapters = [localCh1, localCh2]

            let completed = DownloadedAlbum(
                albumId: "900200",
                title: "Completed Series",
                sanitizedTitle: "Completed Series",
                totalChaptersCount: 1
            )
            let doneCh1 = DownloadedChapter(
                albumId: "900200",
                chapterId: "900201",
                chapterTitle: "第1话 完结",
                chapterOrder: 1,
                status: .completed,
                totalPages: 12,
                completedPages: 12,
                album: completed
            )
            completed.chapters = [doneCh1]

            context.insert(ongoing)
            context.insert(completed)
            try context.save()
        }

        let results = await env.manager.checkForNewChapters(albumIds: ["900100", "900200"])
        XCTAssertEqual(results.count, 2)

        let ongoingResult = try XCTUnwrap(results.first(where: { $0.albumId == "900100" }))
        XCTAssertTrue(ongoingResult.hasUpdates)
        XCTAssertEqual(ongoingResult.albumTitle, "Ongoing Series")
        XCTAssertEqual(ongoingResult.newChapters.map(\.id), ["900103", "900104"])
        XCTAssertEqual(ongoingResult.remoteDetail.chapters.count, 4)

        let completedResult = try XCTUnwrap(results.first(where: { $0.albumId == "900200" }))
        XCTAssertFalse(completedResult.hasUpdates)
        XCTAssertTrue(completedResult.newChapters.isEmpty)
    }

    // MARK: - 8. Audit Regression Tests (#2, #3, #6, #8, #10, #11, #12, #15, #16, #17)

    func testUnsatisfiedNetworkPathDoesNotResumeCellularPausedDownloads() async throws {
        let (docsURL, _) = try makeIsolatedDirectories()
        let albumId = "920000"
        let ch1Id = "920001"
        let ch2Id = "920002"
        let pages = (1...4).map { String(format: "%05d.jpg", $0) }
        let validJPEG = try makeSolidJPEGData(width: 24, height: 32, color: .systemIndigo)
        let ts = fixedTimestamp

        let env = try makeDownloadEnvironment(docsURL: docsURL) { request in
            if request.path == "/chapter" {
                let id = request.queryItems["id"] ?? ch1Id
                let payload: [String: Any] = [
                    "id": id,
                    "name": "第\(id)话",
                    "series_id": albumId,
                    "sort": id == ch1Id ? 1 : 2,
                    "images": pages,
                    "series": [
                        ["id": ch1Id, "sort": 1, "name": "第1话"],
                        ["id": ch2Id, "sort": 2, "name": "第2话"]
                    ]
                ]
                return Stage4MockResponse(statusCode: 200, data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts))
            }
            if request.path == "/chapter_view_template" {
                return Stage4MockResponse(statusCode: 200, data: Data("<script>var scramble_id = 999999;</script>".utf8))
            }
            if request.path.hasPrefix("/media/photos/") {
                try await Task.sleep(for: .milliseconds(80))
                return Stage4MockResponse(statusCode: 200, data: validJPEG)
            }
            return Stage4MockResponse(statusCode: 404, data: Data())
        }

        await env.manager.handleNetworkPathChanged(state: .wifi)
        await env.manager.setWifiOnlyEnabled(true)

        let album = JMAlbumDetail(
            id: albumId,
            name: "Unsatisfied Path Guard",
            chapters: [
                JMChapterSummary(id: ch1Id, sort: 1, name: "第1话"),
                JMChapterSummary(id: ch2Id, sort: 2, name: "第2话")
            ]
        )

        _ = try await env.manager.enqueue(album: album, chapters: album.chapters)
        try await Task.sleep(for: .milliseconds(40))

        // Pause on cellular
        await env.manager.handleNetworkPathChanged(state: .cellularOrExpensive)
        await env.manager.waitForIdle()
        let pausedOnCellular = await env.manager.isPausedForCellular()
        XCTAssertTrue(pausedOnCellular)

        // Transient `.unsatisfied` (no signal / handoff) must NOT resume downloads or fail them offline.
        await env.transport.resetMetrics()
        await env.transport.setHandler { _ in
            throw URLError(.notConnectedToInternet)
        }
        await env.manager.handleNetworkPathChanged(state: .unsatisfied)
        try await Task.sleep(for: .milliseconds(60))
        await env.manager.waitForIdle()

        let offlineRequests = await env.transport.requests()
        XCTAssertTrue(offlineRequests.isEmpty, "Transitioning to .unsatisfied must not resume downloads")
        let stillPausedNotice = await env.manager.isPausedForCellular()
        XCTAssertTrue(stillPausedNotice)
        let snapshotsDuringUnsatisfied = await env.manager.snapshots()
        XCTAssertTrue(snapshotsDuringUnsatisfied.allSatisfy { $0.status == .paused })

        // Restoring actual `.wifi` auto-resumes and completes all chapters.
        await env.transport.setHandler { request in
            if request.path == "/chapter" {
                let id = request.queryItems["id"] ?? ch1Id
                let payload: [String: Any] = [
                    "id": id,
                    "name": "第\(id)话",
                    "series_id": albumId,
                    "sort": id == ch1Id ? 1 : 2,
                    "images": pages,
                    "series": [
                        ["id": ch1Id, "sort": 1, "name": "第1话"],
                        ["id": ch2Id, "sort": 2, "name": "第2话"]
                    ]
                ]
                return Stage4MockResponse(statusCode: 200, data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts))
            }
            if request.path == "/chapter_view_template" {
                return Stage4MockResponse(statusCode: 200, data: Data("<script>var scramble_id = 999999;</script>".utf8))
            }
            if request.path.hasPrefix("/media/photos/") {
                return Stage4MockResponse(statusCode: 200, data: validJPEG)
            }
            return Stage4MockResponse(statusCode: 404, data: Data())
        }

        await env.manager.handleNetworkPathChanged(state: .wifi)
        await env.manager.waitForIdle()

        let pausedAfterWifi = await env.manager.isPausedForCellular()
        XCTAssertFalse(pausedAfterWifi)
        let finalSnapshots = await env.manager.snapshots()
        XCTAssertEqual(finalSnapshots.count, 2)
        XCTAssertTrue(finalSnapshots.allSatisfy { $0.status == .completed && $0.completedPages == 4 })
    }

    func testRapidCellularToWifiReentrancyDoesNotStrandDownloadsPaused() async throws {
        let (docsURL, _) = try makeIsolatedDirectories()
        let albumId = "921000"
        let ch1Id = "921001"
        let ch2Id = "921002"
        let pages = (1...4).map { String(format: "%05d.jpg", $0) }
        let validJPEG = try makeSolidJPEGData(width: 24, height: 32, color: .systemMint)
        let ts = fixedTimestamp

        let env = try makeDownloadEnvironment(docsURL: docsURL) { request in
            if request.path == "/chapter" {
                let id = request.queryItems["id"] ?? ch1Id
                let payload: [String: Any] = [
                    "id": id,
                    "name": "第\(id)话",
                    "series_id": albumId,
                    "sort": id == ch1Id ? 1 : 2,
                    "images": pages,
                    "series": [
                        ["id": ch1Id, "sort": 1, "name": "第1话"],
                        ["id": ch2Id, "sort": 2, "name": "第2话"]
                    ]
                ]
                return Stage4MockResponse(statusCode: 200, data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts))
            }
            if request.path == "/chapter_view_template" {
                return Stage4MockResponse(statusCode: 200, data: Data("<script>var scramble_id = 999999;</script>".utf8))
            }
            if request.path.hasPrefix("/media/photos/") {
                try await Task.sleep(for: .milliseconds(30))
                return Stage4MockResponse(statusCode: 200, data: validJPEG)
            }
            return Stage4MockResponse(statusCode: 404, data: Data())
        }

        await env.manager.handleNetworkPathChanged(state: .wifi)
        await env.manager.setWifiOnlyEnabled(true)

        let album = JMAlbumDetail(
            id: albumId,
            name: "Rapid Flip Reentrancy",
            chapters: [
                JMChapterSummary(id: ch1Id, sort: 1, name: "第1话"),
                JMChapterSummary(id: ch2Id, sort: 2, name: "第2话")
            ]
        )

        _ = try await env.manager.enqueue(album: album, chapters: album.chapters)

        // Fire overlapping Cellular -> Wi-Fi flips while cellular pause suspends on MainActor
        // (without any subsequent retry call) to prove epoch reconciliation never strands tasks paused.
        let manager = env.manager
        let cellularTask = Task {
            await manager.handleNetworkPathChanged(state: .cellularOrExpensive)
        }
        try await Task.sleep(for: .milliseconds(2))
        let wifiTask = Task {
            await manager.handleNetworkPathChanged(state: .wifi)
        }
        await cellularTask.value
        await wifiTask.value
        await manager.waitForIdle()

        let pausedAfterFlip = await manager.isPausedForCellular()
        XCTAssertFalse(pausedAfterFlip)
        let finalSnapshots = await manager.snapshots()
        XCTAssertEqual(finalSnapshots.count, 2)
        XCTAssertTrue(finalSnapshots.allSatisfy { $0.status == .completed && $0.completedPages == 4 })
    }

    func testUserPausedChapterIsNotAutoResumedOnWifiReturn() async throws {
        let (docsURL, _) = try makeIsolatedDirectories()
        let albumId = "922000"
        let ch1Id = "922001"
        let ch2Id = "922002"
        let pages = (1...4).map { String(format: "%05d.jpg", $0) }
        let validJPEG = try makeSolidJPEGData(width: 24, height: 32, color: .systemOrange)
        let ts = fixedTimestamp

        let env = try makeDownloadEnvironment(docsURL: docsURL) { request in
            if request.path == "/chapter" {
                let id = request.queryItems["id"] ?? ch1Id
                let payload: [String: Any] = [
                    "id": id,
                    "name": "第\(id)话",
                    "series_id": albumId,
                    "sort": id == ch1Id ? 1 : 2,
                    "images": pages,
                    "series": [
                        ["id": ch1Id, "sort": 1, "name": "第1话"],
                        ["id": ch2Id, "sort": 2, "name": "第2话"]
                    ]
                ]
                return Stage4MockResponse(statusCode: 200, data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts))
            }
            if request.path == "/chapter_view_template" {
                return Stage4MockResponse(statusCode: 200, data: Data("<script>var scramble_id = 999999;</script>".utf8))
            }
            if request.path.hasPrefix("/media/photos/") {
                try await Task.sleep(for: .milliseconds(70))
                return Stage4MockResponse(statusCode: 200, data: validJPEG)
            }
            return Stage4MockResponse(statusCode: 404, data: Data())
        }

        await env.manager.handleNetworkPathChanged(state: .wifi)
        await env.manager.setWifiOnlyEnabled(true)

        let album = JMAlbumDetail(
            id: albumId,
            name: "Manual Pause Isolation",
            chapters: [
                JMChapterSummary(id: ch1Id, sort: 1, name: "第1话"),
                JMChapterSummary(id: ch2Id, sort: 2, name: "第2话")
            ]
        )

        _ = try await env.manager.enqueue(album: album, chapters: album.chapters)
        // User explicitly pauses chapter 2 while chapter 1 is running.
        await env.manager.pauseChapter(albumId: albumId, chapterId: ch2Id)

        // Switch to cellular (auto-pauses chapter 1) and then back to Wi-Fi.
        await env.manager.handleNetworkPathChanged(state: .cellularOrExpensive)
        await env.manager.waitForIdle()

        await env.transport.setHandler { request in
            if request.path == "/chapter" {
                let id = request.queryItems["id"] ?? ch1Id
                let payload: [String: Any] = [
                    "id": id,
                    "name": "第\(id)话",
                    "series_id": albumId,
                    "sort": id == ch1Id ? 1 : 2,
                    "images": pages,
                    "series": [
                        ["id": ch1Id, "sort": 1, "name": "第1话"],
                        ["id": ch2Id, "sort": 2, "name": "第2话"]
                    ]
                ]
                return Stage4MockResponse(statusCode: 200, data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts))
            }
            if request.path == "/chapter_view_template" {
                return Stage4MockResponse(statusCode: 200, data: Data("<script>var scramble_id = 999999;</script>".utf8))
            }
            if request.path.hasPrefix("/media/photos/") {
                return Stage4MockResponse(statusCode: 200, data: validJPEG)
            }
            return Stage4MockResponse(statusCode: 404, data: Data())
        }

        await env.manager.handleNetworkPathChanged(state: .wifi)
        await env.manager.waitForIdle()

        let finalSnapshots = await env.manager.snapshots()
        XCTAssertEqual(finalSnapshots.first(where: { $0.chapterId == ch1Id })?.status, .completed)
        XCTAssertEqual(finalSnapshots.first(where: { $0.chapterId == ch2Id })?.status, .paused)
    }

    func testDeletingLastChapterAndUnfavoritingZeroChapterAlbumCleansUpOrphanAlbum() async throws {
        let (docsURL, _) = try makeIsolatedDirectories()
        let albumId = "923000"
        let chapterId = "923001"
        let albumTitle = "Orphan Cleanup Album"
        let validJPEG = try makeSolidJPEGData(width: 24, height: 32, color: .systemPurple)
        let ts = fixedTimestamp

        let env = try makeDownloadEnvironment(docsURL: docsURL) { request in
            if request.path == "/chapter" {
                let payload: [String: Any] = [
                    "id": chapterId,
                    "name": "第1话",
                    "series_id": albumId,
                    "sort": 1,
                    "images": ["00001.jpg", "00002.jpg"],
                    "series": [["id": chapterId, "sort": 1, "name": "第1话"]]
                ]
                return Stage4MockResponse(statusCode: 200, data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts))
            }
            if request.path == "/chapter_view_template" {
                return Stage4MockResponse(statusCode: 200, data: Data("<script>var scramble_id = 999999;</script>".utf8))
            }
            if request.path.hasPrefix("/media/photos/") || request.path.hasPrefix("/media/albums/") {
                return Stage4MockResponse(statusCode: 200, data: validJPEG)
            }
            return Stage4MockResponse(statusCode: 404, data: Data())
        }

        let album = JMAlbumDetail(
            id: albumId,
            name: albumTitle,
            chapters: [JMChapterSummary(id: chapterId, sort: 1, name: "第1话")]
        )

        let coverRevBefore = await MainActor.run {
            JMOfflineCoverCacheTracker.shared.revision(for: albumId)
        }
        _ = try await env.manager.enqueue(album: album, chapters: album.chapters)
        await env.manager.waitForIdle()

        // Cover save should bump JMOfflineCoverCacheTracker revision (#8).
        let coverRevAfterSave = await MainActor.run {
            JMOfflineCoverCacheTracker.shared.revision(for: albumId)
        }
        XCTAssertGreaterThan(coverRevAfterSave, coverRevBefore)

        let albumDir = try XCTUnwrap(
            JMOfflineLocator.albumDirectoryURL(albumId: albumId, albumTitle: albumTitle, documentsURL: docsURL)
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: albumDir.path))

        // Delete the only chapter of a non-favorite album -> orphan DownloadedAlbum + disk folder must be removed.
        try await env.manager.deleteChapter(albumId: albumId, chapterId: chapterId)

        let albumCountAfterChapterDelete = try await MainActor.run {
            try env.container.mainContext.fetch(FetchDescriptor<DownloadedAlbum>()).count
        }
        XCTAssertEqual(albumCountAfterChapterDelete, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: albumDir.path))
        let coverRevAfterDelete = await MainActor.run {
            JMOfflineCoverCacheTracker.shared.revision(for: albumId)
        }
        XCTAssertGreaterThan(coverRevAfterDelete, coverRevAfterSave)

        // Favorite then unfavorite a 0-chapter album -> orphan DownloadedAlbum must also be removed.
        let favOn = try await env.manager.toggleFavorite(album: album)
        XCTAssertTrue(favOn)
        let albumCountAfterFavOn = try await MainActor.run {
            try env.container.mainContext.fetch(FetchDescriptor<DownloadedAlbum>()).count
        }
        XCTAssertEqual(albumCountAfterFavOn, 1)

        let favOff = try await env.manager.toggleFavorite(album: album)
        XCTAssertFalse(favOff)
        let albumCountAfterFavOff = try await MainActor.run {
            try env.container.mainContext.fetch(FetchDescriptor<DownloadedAlbum>()).count
        }
        XCTAssertEqual(albumCountAfterFavOff, 0)
    }

    @MainActor
    func testUpdateCheckSurfacesPartialFailuresInSummaryAndBookshelfBanner() async throws {
        let (docsURL, _) = try makeIsolatedDirectories()
        let ts = fixedTimestamp

        let env = try makeDownloadEnvironment(docsURL: docsURL) { request in
            if request.path == "/album" {
                let id = request.queryItems["id"] ?? ""
                if id == "930100" {
                    let payload: [String: Any] = [
                        "id": "930100",
                        "name": "Up To Date Album",
                        "author": ["Author A"],
                        "description": "",
                        "series_id": "0",
                        "series": [
                            ["id": "930101", "sort": 1, "name": "第1话"]
                        ]
                    ]
                    return Stage4MockResponse(statusCode: 200, data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts))
                }
                if id == "930200" {
                    return Stage4MockResponse(statusCode: 500, data: Data("Server Error".utf8))
                }
            }
            return Stage4MockResponse(statusCode: 404, data: Data())
        }

        let context = env.container.mainContext
        let album1 = DownloadedAlbum(albumId: "930100", title: "Up To Date Album", sanitizedTitle: "Up To Date Album")
        let ch1 = DownloadedChapter(albumId: "930100", chapterId: "930101", chapterTitle: "第1话", chapterOrder: 1, status: .completed, totalPages: 5, completedPages: 5, album: album1)
        album1.chapters = [ch1]

        let album2 = DownloadedAlbum(albumId: "930200", title: "Failing Album", sanitizedTitle: "Failing Album")
        let ch2 = DownloadedChapter(albumId: "930200", chapterId: "930201", chapterTitle: "第1话", chapterOrder: 1, status: .completed, totalPages: 5, completedPages: 5, album: album2)
        album2.chapters = [ch2]

        context.insert(album1)
        context.insert(album2)
        try context.save()

        let summary = await env.manager.checkForNewChaptersSummary(albumIds: ["930100", "930200"])
        XCTAssertEqual(summary.totalRequestedCount, 2)
        XCTAssertEqual(summary.results.count, 1)
        XCTAssertEqual(summary.failedAlbumIds, ["930200"])
        XCTAssertTrue(summary.hasFailures)

        let suiteName = "test.JMStage4Tests.updatePartial.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suiteName)
        }
        let appState = AppState(userDefaults: defaults)
        appState.attachModelContext(context)
        appState.attachDownloadManager(env.manager)

        let viewModel = BookshelfViewModel(appState: appState)
        await viewModel.checkUpdates(for: [album1, album2])

        XCTAssertTrue(viewModel.bannerIsError)
        XCTAssertEqual(viewModel.bannerMessage, "已完成 1/2 部检查（暂无更新），1 部检查失败")
    }

    func testClipboardParserExtractsAlbumIdFromJMDigitDomainsAndRejectsBareHostnames() {
        XCTAssertEqual(JMClipboardParser.extractAlbumId(from: "https://jm365.work/album/422866"), "422866")
        XCTAssertEqual(JMClipboardParser.extractAlbumId(from: "https://jm18c.cc/album/422866/"), "422866")
        XCTAssertEqual(JMClipboardParser.extractAlbumId(from: "https://jm365.work/photo/998877"), "998877")
        XCTAssertEqual(JMClipboardParser.extractAlbumId(from: "https://jm365.work/?id=556677"), "556677")
        XCTAssertEqual(JMClipboardParser.extractAlbumId(from: "推荐看 https://jm365.work/album/422866 超好看"), "422866")
        XCTAssertNil(JMClipboardParser.extractAlbumId(from: "https://jm365.work/"))
        XCTAssertNil(JMClipboardParser.extractAlbumId(from: "https://jm18c.cc/"))
        XCTAssertNil(JMClipboardParser.extractAlbumId(from: "JM3.0"))
        XCTAssertEqual(JMClipboardParser.extractAlbumId(from: "JM422866"), "422866")
    }

    func testNotificationEnabledSyncsWithDeniedSystemPermission() async throws {
        let (docsURL, _) = try makeIsolatedDirectories()
        let suiteName = "test.JMStage4Tests.notif.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.set(true, forKey: DownloadManager.completionNotificationDefaultsKey)
        addTeardownBlock {
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }

        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(
            for: DownloadedAlbum.self, DownloadedChapter.self,
            configurations: config
        )
        let transport = Stage4MockTransport { _ in Stage4MockResponse(statusCode: 404, data: Data()) }
        let domainManager = JMDomainManager(transport: transport, userDefaultsSuiteName: suiteName)
        let apiClient = JMApiClient(domainManager: domainManager, transport: transport)

        let deniedManager = DownloadManager(
            modelContainer: container,
            apiClient: apiClient,
            domainManager: domainManager,
            transport: transport,
            documentsURL: docsURL,
            userDefaultsSuiteName: suiteName,
            notificationAuthorizationStatusProvider: { .denied }
        )

        let enabledWhenDenied = await deniedManager.isCompletionNotificationEnabled()
        XCTAssertFalse(enabledWhenDenied)
        XCTAssertFalse(defaults.bool(forKey: DownloadManager.completionNotificationDefaultsKey))

        defaults.set(true, forKey: DownloadManager.completionNotificationDefaultsKey)
        let authorizedManager = DownloadManager(
            modelContainer: container,
            apiClient: apiClient,
            domainManager: domainManager,
            transport: transport,
            documentsURL: docsURL,
            userDefaultsSuiteName: suiteName,
            notificationAuthorizationStatusProvider: { .authorized }
        )
        let enabledWhenAuthorized = await authorizedManager.isCompletionNotificationEnabled()
        XCTAssertTrue(enabledWhenAuthorized)
    }

    @MainActor
    func testArchiveCleanupExcludesActiveFileAndFreshPartAndBookshelfClearsSelectionOnFilterChange() async throws {
        let (docsURL, exportURL) = try makeIsolatedDirectories()
        let fileManager = FileManager.default

        // 1. ArchiveExporter.cleanupTemporaryExports respects `excluding` & protects fresh `.part` files
        let activeExpired = exportURL.appendingPathComponent("JM700_Active.cbz")
        let freshPart = exportURL.appendingPathComponent(".JM701_InFlight.pdf.abcd.part")
        let expiredOther = exportURL.appendingPathComponent("JM702_Old.pdf")
        try Data("active".utf8).write(to: activeExpired)
        try Data("part".utf8).write(to: freshPart)
        try Data("old".utf8).write(to: expiredOther)

        let twoHoursAgo = Date().addingTimeInterval(-7200)
        try fileManager.setAttributes([.modificationDate: twoHoursAgo], ofItemAtPath: activeExpired.path)
        try fileManager.setAttributes([.modificationDate: twoHoursAgo], ofItemAtPath: expiredOther.path)

        ArchiveExporter.cleanupTemporaryExports(
            olderThan: 0,
            outputDirectoryURL: exportURL,
            excluding: [activeExpired]
        )

        XCTAssertTrue(fileManager.fileExists(atPath: activeExpired.path))
        XCTAssertTrue(fileManager.fileExists(atPath: freshPart.path))
        XCTAssertFalse(fileManager.fileExists(atPath: expiredOther.path))

        // 2. scanAlbumEntries prefers populated chapter folder over an empty shadowed folder in renamed directory
        let comicsRoot = docsURL.appendingPathComponent("Comics", isDirectory: true)
        let newEmptyChapterDir = comicsRoot
            .appendingPathComponent("JM705_NewTitle", isDirectory: true)
            .appendingPathComponent("001_705001", isDirectory: true)
        let oldPopulatedChapterDir = comicsRoot
            .appendingPathComponent("JM705_OldTitle", isDirectory: true)
            .appendingPathComponent("001_705001", isDirectory: true)
        try fileManager.createDirectory(at: newEmptyChapterDir, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: oldPopulatedChapterDir, withIntermediateDirectories: true)
        try makeSolidJPEGData(width: 24, height: 32, color: .systemCyan)
            .write(to: oldPopulatedChapterDir.appendingPathComponent("00001.jpg"))

        let exported = try await ArchiveExporter.exportAlbum(
            albumId: "705",
            albumTitle: "NewTitle",
            format: .cbz,
            documentsURL: docsURL,
            outputDirectoryURL: exportURL
        )
        XCTAssertEqual(exported.pageCount, 1)

        // 3. BookshelfViewModel clears hidden selections on filter / search change in selection mode
        let viewModel = BookshelfViewModel(appState: AppState())
        viewModel.isSelectionMode = true
        viewModel.toggleSelection("100111")
        XCTAssertEqual(viewModel.selectedAlbumIds, ["100111"])

        viewModel.selectedFilter = .favorite
        XCTAssertTrue(viewModel.selectedAlbumIds.isEmpty)

        viewModel.toggleSelection("200222")
        XCTAssertEqual(viewModel.selectedAlbumIds, ["200222"])

        viewModel.searchQuery = "alpha"
        XCTAssertTrue(viewModel.selectedAlbumIds.isEmpty)
    }

    func testDownloadManagerImageRequestsDisableCookiesUseIdentityClearBackoffAndSkipOfflineQuarantine() async throws {
        let ts = fixedTimestamp
        let fixedDate = Date(timeIntervalSince1970: TimeInterval(ts))
        let coverJPEG = try makeSolidJPEGData(width: 48, height: 64, color: .systemGreen)
        let pageJPEG = try makeSolidJPEGData(width: 32, height: 48, color: .systemBlue)

        // 1. Successful cover + page download disables cookies, uses identity Accept-Encoding,
        //    and clears backoff for the succeeding CDN while leaving other CDNs backed off.
        let (docsURL1, _) = try makeIsolatedDirectories()
        let suite1 = "test.JMStage4Tests.planb.success.\(UUID().uuidString)"
        addTeardownBlock {
            UserDefaults(suiteName: suite1)?.removePersistentDomain(forName: suite1)
            UserDefaults.standard.removePersistentDomain(forName: suite1)
        }
        let container1 = try ModelContainer(
            for: DownloadedAlbum.self, DownloadedChapter.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let albumId1 = "910001"
        let chapterId1 = "910002"
        let transport1 = Stage4MockTransport { request in
            if request.path == "/chapter" {
                let payload: [String: Any] = [
                    "id": chapterId1,
                    "name": "第1话",
                    "series_id": albumId1,
                    "sort": 1,
                    "images": ["00001.jpg", "00002.jpg"],
                    "series": [["id": chapterId1, "sort": 1, "name": "第1话"]]
                ]
                return Stage4MockResponse(statusCode: 200, data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts))
            }
            if request.path == "/chapter_view_template" {
                return Stage4MockResponse(statusCode: 200, data: Data("<script>var scramble_id = 999999;</script>".utf8))
            }
            if request.path == "/media/albums/\(albumId1)_3x4.jpg" {
                return Stage4MockResponse(statusCode: 200, data: coverJPEG)
            }
            if request.path.hasPrefix("/media/photos/") {
                return Stage4MockResponse(statusCode: 200, data: pageJPEG)
            }
            return Stage4MockResponse(statusCode: 404, data: Data())
        }
        let domainManager1 = JMDomainManager(
            transport: transport1,
            userDefaultsSuiteName: suite1,
            now: { fixedDate }
        )
        let apiClient1 = JMApiClient(
            domainManager: domainManager1,
            transport: transport1,
            appVersion: JMConstants.appVersion,
            timestampProvider: { ts }
        )
        let manager1 = DownloadManager(
            modelContainer: container1,
            apiClient: apiClient1,
            domainManager: domainManager1,
            transport: transport1,
            documentsURL: docsURL1,
            userDefaultsSuiteName: suite1
        )

        // Back off every image CDN so d0 wraps back to front while all CDNs are backed off.
        let allCDNs1 = await domainManager1.imageDomains()
        let d0 = try XCTUnwrap(allCDNs1.first)
        let d1 = allCDNs1[1]
        for domain in allCDNs1 {
            _ = await domainManager1.reportImageFailure(failedDomain: domain, statusCode: 520)
        }
        let backoffBeforeD0 = await domainManager1.imageDomainBackoffUntil(d0)
        let backoffBeforeD1 = await domainManager1.imageDomainBackoffUntil(d1)
        XCTAssertNotNil(backoffBeforeD0)
        XCTAssertNotNil(backoffBeforeD1)

        let album1 = JMAlbumDetail(
            id: albumId1,
            name: "Plan B Download Headers Test",
            chapters: [JMChapterSummary(id: chapterId1, sort: 1, name: "第1话")]
        )
        _ = try await manager1.enqueue(album: album1, chapters: album1.chapters)
        await manager1.waitForIdle()

        let requests1 = await transport1.requests()
        let mediaRequests = requests1.filter {
            $0.path.hasPrefix("/media/photos/") || $0.path.hasPrefix("/media/albums/")
        }
        XCTAssertGreaterThanOrEqual(mediaRequests.count, 3) // 1 cover + 2 pages
        for req in mediaRequests {
            XCTAssertFalse(req.httpShouldHandleCookies, "Download image request \(req.url.absoluteString) must disable cookies")
            XCTAssertEqual(
                req.header("Accept-Encoding"),
                JMConstants.imageAcceptEncoding,
                "Download image request \(req.url.absoluteString) must send identity Accept-Encoding"
            )
        }

        let backoffAfterD0 = await domainManager1.imageDomainBackoffUntil(d0)
        let backoffAfterD1 = await domainManager1.imageDomainBackoffUntil(d1)
        XCTAssertNil(backoffAfterD0, "Successful CDN download must clear backoff on active CDN")
        XCTAssertNotNil(backoffAfterD1, "Unused backed-off CDN must remain backed off")

        // 2. Offline URLError.notConnectedToInternet during page download must NOT quarantine image domains.
        let (docsURL2, _) = try makeIsolatedDirectories()
        let suite2 = "test.JMStage4Tests.planb.offline.\(UUID().uuidString)"
        addTeardownBlock {
            UserDefaults(suiteName: suite2)?.removePersistentDomain(forName: suite2)
            UserDefaults.standard.removePersistentDomain(forName: suite2)
        }
        let container2 = try ModelContainer(
            for: DownloadedAlbum.self, DownloadedChapter.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let albumId2 = "920001"
        let chapterId2 = "920002"
        let transport2 = Stage4MockTransport { request in
            if request.path == "/chapter" {
                let payload: [String: Any] = [
                    "id": chapterId2,
                    "name": "第1话",
                    "series_id": albumId2,
                    "sort": 1,
                    "images": ["00001.jpg"],
                    "series": [["id": chapterId2, "sort": 1, "name": "第1话"]]
                ]
                return Stage4MockResponse(statusCode: 200, data: try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: ts))
            }
            if request.path == "/chapter_view_template" {
                return Stage4MockResponse(statusCode: 200, data: Data("<script>var scramble_id = 999999;</script>".utf8))
            }
            if request.path.hasPrefix("/media/albums/") || request.path.hasPrefix("/media/photos/") {
                throw URLError(.notConnectedToInternet)
            }
            return Stage4MockResponse(statusCode: 404, data: Data())
        }
        let domainManager2 = JMDomainManager(
            transport: transport2,
            userDefaultsSuiteName: suite2,
            now: { fixedDate }
        )
        let apiClient2 = JMApiClient(
            domainManager: domainManager2,
            transport: transport2,
            appVersion: JMConstants.appVersion,
            timestampProvider: { ts }
        )
        let manager2 = DownloadManager(
            modelContainer: container2,
            apiClient: apiClient2,
            domainManager: domainManager2,
            transport: transport2,
            documentsURL: docsURL2,
            userDefaultsSuiteName: suite2
        )

        let album2 = JMAlbumDetail(
            id: albumId2,
            name: "Plan B Offline No Quarantine",
            chapters: [JMChapterSummary(id: chapterId2, sort: 1, name: "第1话")]
        )
        _ = try await manager2.enqueue(album: album2, chapters: album2.chapters)
        await manager2.waitForIdle()

        let offlineImageRequests = await transport2.imageRequests()
        XCTAssertFalse(offlineImageRequests.isEmpty, "Expected offline page download attempts to hit transport")
        let allCDNs2 = await domainManager2.imageDomains()
        for domain in allCDNs2 {
            let backoff = await domainManager2.imageDomainBackoffUntil(domain)
            XCTAssertNil(backoff, "Offline URLError.notConnectedToInternet must not quarantine image CDN \(domain)")
        }
    }

    // MARK: - ZIP & XML Helpers

    private func parseUncompressedZIPEntries(
        from zipData: Data,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> [(path: String, data: Data)] {
        var entries: [(path: String, data: Data)] = []
        var cursor = 0

        while cursor + 4 <= zipData.count, readUInt32LE(zipData, at: cursor) == 0x0403_4B50 {
            let flags = readUInt16LE(zipData, at: cursor + 6)
            let method = readUInt16LE(zipData, at: cursor + 8)
            let crc = readUInt32LE(zipData, at: cursor + 14)
            let compSize = readUInt32LE(zipData, at: cursor + 18)
            let uncompSize = readUInt32LE(zipData, at: cursor + 22)
            let nameLen = Int(readUInt16LE(zipData, at: cursor + 26))
            let extraLen = Int(readUInt16LE(zipData, at: cursor + 28))

            XCTAssertEqual(flags & 0x0800, 0x0800, "UTF-8 flag must be set", file: file, line: line)
            XCTAssertEqual(method, 0, "Compression method must be STORE (0)", file: file, line: line)
            XCTAssertEqual(compSize, uncompSize, file: file, line: line)

            let nameStart = cursor + 30
            let nameEnd = nameStart + nameLen
            let nameData = zipData[nameStart..<nameEnd]
            let entryPath = String(data: nameData, encoding: .utf8) ?? ""

            let payloadStart = nameEnd + extraLen
            let payloadEnd = payloadStart + Int(uncompSize)
            let payload = Data(zipData[payloadStart..<payloadEnd])

            XCTAssertEqual(crc, ArchiveExporter.crc32(payload), file: file, line: line)
            entries.append((path: entryPath, data: payload))
            cursor = payloadEnd
        }

        // Verify Central Directory Header signature right after local entries
        XCTAssertEqual(readUInt32LE(zipData, at: cursor), 0x0201_4B50, file: file, line: line)

        // Verify End of Central Directory Record in the last 22 bytes
        let eocdOffset = zipData.count - 22
        XCTAssertGreaterThanOrEqual(eocdOffset, cursor, file: file, line: line)
        XCTAssertEqual(readUInt32LE(zipData, at: eocdOffset), 0x0605_4B50, file: file, line: line)
        XCTAssertEqual(readUInt16LE(zipData, at: eocdOffset + 8), UInt16(entries.count), file: file, line: line)
        XCTAssertEqual(readUInt16LE(zipData, at: eocdOffset + 10), UInt16(entries.count), file: file, line: line)

        return entries
    }

    private func parseComicInfoXML(_ data: Data) throws -> [String: String] {
        let collector = ComicInfoXMLCollector()
        let parser = XMLParser(data: data)
        parser.delegate = collector
        let success = parser.parse()
        if let parseError = collector.parseError {
            throw parseError
        }
        XCTAssertTrue(success, "ComicInfo.xml must parse without XML errors")
        XCTAssertEqual(collector.rootElementName, "ComicInfo")
        return collector.elements
    }

    // MARK: - Binary Readers

    private func readUInt16LE(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }
}

private final class ComicInfoXMLCollector: NSObject, XMLParserDelegate {
    var rootElementName: String?
    var elements: [String: String] = [:]
    var parseError: Error?

    private var currentElement: String?
    private var currentText: String = ""

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        if rootElementName == nil {
            rootElementName = elementName
        } else {
            currentElement = elementName
            currentText = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if currentElement != nil {
            currentText.append(string)
        }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        if currentElement == elementName {
            elements[elementName] = currentText
            currentElement = nil
            currentText = ""
        }
    }

    func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
        self.parseError = parseError
    }
}
