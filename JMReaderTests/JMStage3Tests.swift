import Foundation
import UIKit
import XCTest
@testable import JMReader

final class JMStage3Tests: XCTestCase {

    // MARK: - 1. JMClipboardParser

    func testClipboardParserExtractsPureDigitsAndWhitespace() {
        XCTAssertEqual(JMClipboardParser.extractAlbumId(from: "123456"), "123456")
        XCTAssertEqual(JMClipboardParser.extractAlbumId(from: " 421926 \n"), "421926")
        XCTAssertEqual(JMClipboardParser.extractAlbumId(from: "1"), "1")
        XCTAssertEqual(JMClipboardParser.extractAlbumId(from: "123456789"), "123456789")
    }

    func testClipboardParserExtractsJMPrefixedTokens() {
        XCTAssertEqual(JMClipboardParser.extractAlbumId(from: "JM123456"), "123456")
        XCTAssertEqual(JMClipboardParser.extractAlbumId(from: "jm350000"), "350000")
        XCTAssertEqual(JMClipboardParser.extractAlbumId(from: "Jm421926"), "421926")
        XCTAssertEqual(JMClipboardParser.extractAlbumId(from: "车牌号：JM987654"), "987654")
        XCTAssertEqual(JMClipboardParser.extractAlbumId(from: "推荐看 jm654321 很不错"), "654321")
    }

    func testClipboardParserExtractsSupportedURLPatterns() {
        XCTAssertEqual(
            JMClipboardParser.extractAlbumId(from: "https://18comic.vip/album/123456/"),
            "123456"
        )
        XCTAssertEqual(
            JMClipboardParser.extractAlbumId(from: "https://18comic.org/photo/234567"),
            "234567"
        )
        XCTAssertEqual(
            JMClipboardParser.extractAlbumId(from: "?id=555666"),
            "555666"
        )
    }

    func testClipboardParserRejectsInvalidOrAmbiguousInputs() {
        XCTAssertNil(JMClipboardParser.extractAlbumId(from: nil))
        XCTAssertNil(JMClipboardParser.extractAlbumId(from: ""))
        XCTAssertNil(JMClipboardParser.extractAlbumId(from: "   \n\t  "))
        XCTAssertNil(JMClipboardParser.extractAlbumId(from: "0"))
        XCTAssertNil(JMClipboardParser.extractAlbumId(from: "000"))
        XCTAssertNil(JMClipboardParser.extractAlbumId(from: "JM0"))
        XCTAssertNil(JMClipboardParser.extractAlbumId(from: "1234567890123"))
        XCTAssertNil(JMClipboardParser.extractAlbumId(from: "2026年11月"))
        XCTAssertNil(JMClipboardParser.extractAlbumId(from: "abc123456"))
    }

    // MARK: - 2. AppState Navigation, Clipboard & Download Queue

    @MainActor
    func testAppStateNavigationPushAndPopToRoot() {
        let appState = AppState()
        XCTAssertTrue(appState.navigationPath.isEmpty)

        let summary = JMAlbumSummary(id: "421926", name: "Sample Album", author: "Author A")
        let context = JMReaderContext(
            albumId: "421926",
            albumTitle: "Sample Album",
            chapterId: "500100",
            chapterTitle: "第1話",
            chapterSort: 1,
            chapters: [JMChapterSummary(id: "500100", sort: 1, name: "第1話")]
        )

        appState.navigate(to: .favorites)
        appState.navigate(to: .album(id: "421926", summary: summary))
        appState.navigate(to: .reader(context))

        XCTAssertEqual(appState.navigationPath.count, 3)
        XCTAssertEqual(appState.navigationPath[0], .favorites)
        XCTAssertEqual(appState.navigationPath[1], .album(id: "421926", summary: summary))
        XCTAssertEqual(appState.navigationPath[2], .reader(context))

        appState.popToRoot()
        XCTAssertTrue(appState.navigationPath.isEmpty)
    }

    @MainActor
    func testAppStateClipboardEvaluationDismissAndOpen() throws {
        let suiteName = "JMStage3Tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock {
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }

        let appState = AppState(userDefaults: defaults)
        XCTAssertTrue(appState.isClipboardDetectionEnabled)
        XCTAssertTrue(appState.isClipboardAutoSearchEnabled)
        appState.isClipboardAutoSearchEnabled = false
        XCTAssertNil(appState.detectedClipboardAlbumId)

        appState.evaluateClipboardText("2026年11月")
        XCTAssertNil(appState.detectedClipboardAlbumId)
        XCTAssertNil(appState.pendingHomeSearchRequest)

        appState.evaluateClipboardText("车牌号：JM421926")
        XCTAssertEqual(appState.detectedClipboardAlbumId, "421926")
        XCTAssertNil(appState.pendingHomeSearchRequest)

        appState.dismissClipboardBanner()
        XCTAssertNil(appState.detectedClipboardAlbumId)

        appState.evaluateClipboardText(" 987654 \n")
        XCTAssertEqual(appState.detectedClipboardAlbumId, "987654")

        appState.openDetectedClipboardAlbum()
        XCTAssertNil(appState.detectedClipboardAlbumId)
        XCTAssertEqual(appState.navigationPath, [.album(id: "987654", summary: nil)])

        appState.evaluateClipboardText("JM1248799")
        XCTAssertEqual(appState.detectedClipboardAlbumId, "1248799")

        appState.searchDetectedClipboardAlbum()
        XCTAssertNil(appState.detectedClipboardAlbumId)
        XCTAssertEqual(appState.selectedRootTab, .home)
        XCTAssertTrue(appState.navigationPath.isEmpty)
        let searchRequest = try XCTUnwrap(appState.consumePendingHomeSearchRequest())
        XCTAssertEqual(searchRequest.query, "1248799")
        XCTAssertEqual(searchRequest.sort, .latest)
        XCTAssertFalse(searchRequest.allowDirectRedirect)
    }

    @MainActor
    func testAppStateEnqueueDownloadsDeduplicatesAndTracksQueuedChapters() {
        let appState = AppState()
        let ch1 = JMChapterSummary(id: "700001", sort: 1, name: "第1話")
        let ch2 = JMChapterSummary(id: "700002", sort: 2, name: "第2話")
        let ch3 = JMChapterSummary(id: "700003", sort: 3, name: "第3話")
        let album = JMAlbumDetail(
            id: "421926",
            name: "Multi Chapter Series",
            authors: ["Tester"],
            chapters: [ch1, ch2, ch3]
        )

        let addedFirst = appState.enqueueDownloads(album: album, chapters: [ch1, ch2])
        XCTAssertEqual(addedFirst, 2)
        XCTAssertEqual(appState.queuedDownloads.count, 2)
        XCTAssertTrue(appState.isChapterQueued(albumId: album.id, chapterId: ch1.id))
        XCTAssertTrue(appState.isChapterQueued(albumId: album.id, chapterId: ch2.id))
        XCTAssertFalse(appState.isChapterQueued(albumId: album.id, chapterId: ch3.id))

        let addedSecond = appState.enqueueDownloads(album: album, chapters: [ch2, ch3, ch3])
        XCTAssertEqual(addedSecond, 1)
        XCTAssertEqual(appState.queuedDownloads.count, 3)
        XCTAssertTrue(appState.isChapterQueued(albumId: album.id, chapterId: ch3.id))

        let addedDuplicate = appState.enqueueDownloads(album: album, chapters: [ch1, ch2, ch3])
        XCTAssertEqual(addedDuplicate, 0)
        XCTAssertEqual(appState.queuedDownloads.count, 3)
    }

    // MARK: - 3. JMOfflineLocator

    func testOfflineLocatorSanitizeTitleRemovesForbiddenCharactersAndFallsBack() {
        let dirty = "  Title/With\\Invalid:Chars?*\"<>|   Here  "
        let sanitized = JMOfflineLocator.sanitizeTitle(dirty)
        let forbidden = CharacterSet(charactersIn: "/\\:?*\"<>|")

        XCTAssertFalse(sanitized.isEmpty)
        XCTAssertNil(sanitized.rangeOfCharacter(from: forbidden))
        XCTAssertFalse(sanitized.contains("  "))
        XCTAssertEqual(sanitized, sanitized.trimmingCharacters(in: .whitespacesAndNewlines))

        XCTAssertEqual(JMOfflineLocator.sanitizeTitle(""), "Untitled")
        XCTAssertEqual(JMOfflineLocator.sanitizeTitle("   \n\t  "), "Untitled")
    }

    func testOfflineLocatorDeterministicPathsAndSortedValidPages() throws {
        let tempDocs = FileManager.default.temporaryDirectory
            .appendingPathComponent("JMOfflineLocatorTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDocs, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: tempDocs)
        }

        let albumId = "350000"
        let albumTitle = "Test: Comic/Vol 1"
        let sanitizedTitle = JMOfflineLocator.sanitizeTitle(albumTitle)
        let chapterSort = 2
        let photoId = "350002"

        let expectedDir = tempDocs
            .appendingPathComponent("Comics", isDirectory: true)
            .appendingPathComponent("JM\(albumId)_\(sanitizedTitle)", isDirectory: true)
            .appendingPathComponent("002_\(photoId)", isDirectory: true)

        let resolvedDir = JMOfflineLocator.chapterDirectoryURL(
            albumId: albumId,
            albumTitle: albumTitle,
            chapterSort: chapterSort,
            photoId: photoId,
            documentsURL: tempDocs
        )
        XCTAssertEqual(resolvedDir?.standardizedFileURL, expectedDir.standardizedFileURL)

        XCTAssertFalse(
            JMOfflineLocator.isChapterDownloaded(
                albumId: albumId,
                albumTitle: albumTitle,
                chapterSort: chapterSort,
                photoId: photoId,
                documentsURL: tempDocs
            )
        )
        XCTAssertTrue(
            JMOfflineLocator.localPageFileURLs(
                albumId: albumId,
                albumTitle: albumTitle,
                chapterSort: chapterSort,
                photoId: photoId,
                documentsURL: tempDocs
            ).isEmpty
        )

        try FileManager.default.createDirectory(at: expectedDir, withIntermediateDirectories: true)
        let nonEmptyJPEG = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10])
        try nonEmptyJPEG.write(to: expectedDir.appendingPathComponent("00003.jpg"))
        try nonEmptyJPEG.write(to: expectedDir.appendingPathComponent("00001.jpg"))
        try nonEmptyJPEG.write(to: expectedDir.appendingPathComponent("00002.jpeg"))
        try Data().write(to: expectedDir.appendingPathComponent("00004.jpg"))
        try Data("{}".utf8).write(to: expectedDir.appendingPathComponent("metadata.json"))

        XCTAssertTrue(
            JMOfflineLocator.isChapterDownloaded(
                albumId: albumId,
                albumTitle: albumTitle,
                chapterSort: chapterSort,
                photoId: photoId,
                documentsURL: tempDocs
            )
        )

        let localPages = JMOfflineLocator.localPageFileURLs(
            albumId: albumId,
            albumTitle: albumTitle,
            chapterSort: chapterSort,
            photoId: photoId,
            documentsURL: tempDocs
        )
        XCTAssertEqual(localPages.map(\.lastPathComponent), ["00001.jpg", "00002.jpeg", "00003.jpg"])

        // Fallback lookup when albumTitle is omitted
        let fallbackPages = JMOfflineLocator.localPageFileURLs(
            albumId: albumId,
            albumTitle: nil,
            chapterSort: chapterSort,
            photoId: photoId,
            documentsURL: tempDocs
        )
        XCTAssertEqual(fallbackPages.map(\.lastPathComponent), ["00001.jpg", "00002.jpeg", "00003.jpg"])
    }

    // MARK: - 4. JMSortOrder Search Options & Display Titles

    func testSortOrderSearchOptionsAndDisplayTitles() {
        let options = JMSortOrder.searchOptions
        XCTAssertEqual(options, [.latest, .views, .likes, .pictures])

        XCTAssertEqual(JMSortOrder.latest.rawValue, "mr")
        XCTAssertEqual(JMSortOrder.latest.displayTitle, "最新")

        XCTAssertEqual(JMSortOrder.views.rawValue, "mv")
        XCTAssertEqual(JMSortOrder.views.displayTitle, "最多浏览")

        XCTAssertEqual(JMSortOrder.likes.rawValue, "tf")
        XCTAssertEqual(JMSortOrder.likes.displayTitle, "最多爱心")

        XCTAssertEqual(JMSortOrder.pictures.rawValue, "mp")
        XCTAssertEqual(JMSortOrder.pictures.displayTitle, "最多页数")

        XCTAssertEqual(JMSortOrder.weeklyRanking.displayTitle, "周榜")
        XCTAssertEqual(JMSortOrder.monthlyRanking.displayTitle, "月榜")
        XCTAssertEqual(JMSortOrder.dailyRanking.displayTitle, "日榜")
    }

    // MARK: - 5. ComicReaderViewModel

    @MainActor
    func testComicReaderViewModelScrambleAidUsesChapterPhotoId() {
        let parentAlbumId = "100000"
        let chapterPhotoId = "450123"
        XCTAssertNotEqual(parentAlbumId, chapterPhotoId)

        XCTAssertEqual(ComicReaderViewModel.chapterScrambleAid(photoId: chapterPhotoId), 450123)
        XCTAssertEqual(ComicReaderViewModel.chapterScrambleAid(photoId: "JM350999"), 350999)
        XCTAssertEqual(
            ComicReaderViewModel.chapterScrambleAid(photoId: "https://18comic.vip/photo/268900"),
            268900
        )
        XCTAssertEqual(ComicReaderViewModel.chapterScrambleAid(photoId: "invalid"), 0)

        let context = JMReaderContext(
            albumId: parentAlbumId,
            albumTitle: "Series",
            chapterId: chapterPhotoId,
            chapterTitle: "第2話",
            chapterSort: 2,
            chapters: [
                JMChapterSummary(id: "450100", sort: 1, name: "第1話"),
                JMChapterSummary(id: chapterPhotoId, sort: 2, name: "第2話")
            ]
        )
        let viewModel = ComicReaderViewModel(appState: AppState(), context: context)
        XCTAssertEqual(viewModel.scrambleSeedAid, 450123)
        XCTAssertNotEqual(viewModel.scrambleSeedAid, Int(parentAlbumId))
    }

    @MainActor
    func testComicReaderViewModelDefaultAndCachedAspectRatio() async throws {
        XCTAssertEqual(ComicReaderViewModel.defaultAspectRatio, 0.707, accuracy: 0.0001)

        let docsURL = try XCTUnwrap(
            FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        )
        let uniqueAlbumId = "99\(Int.random(in: 1000...9999))"
        let photoId = "88\(Int.random(in: 1000...9999))"
        let albumTitle = "AspectRatioTest-\(UUID().uuidString)"
        let sanitized = JMOfflineLocator.sanitizeTitle(albumTitle)
        let albumRoot = docsURL
            .appendingPathComponent("Comics", isDirectory: true)
            .appendingPathComponent("JM\(uniqueAlbumId)_\(sanitized)", isDirectory: true)
        let chapterDir = albumRoot.appendingPathComponent("001_\(photoId)", isDirectory: true)
        try FileManager.default.createDirectory(at: chapterDir, withIntermediateDirectories: true)

        addTeardownBlock {
            try? FileManager.default.removeItem(at: albumRoot)
        }

        let jpegData = try makeSolidJPEGData(width: 200, height: 400)
        try jpegData.write(to: chapterDir.appendingPathComponent("00001.jpg"))

        let context = JMReaderContext(
            albumId: uniqueAlbumId,
            albumTitle: albumTitle,
            chapterId: photoId,
            chapterTitle: "第1話",
            chapterSort: 1,
            chapters: [JMChapterSummary(id: photoId, sort: 1, name: "第1話")]
        )
        let viewModel = ComicReaderViewModel(appState: AppState(), context: context)

        // Before load, aspectRatio(for:) returns defaultAspectRatio (0.707)
        XCTAssertEqual(
            viewModel.aspectRatio(for: 0),
            ComicReaderViewModel.defaultAspectRatio,
            accuracy: 0.0001
        )
        XCTAssertNil(viewModel.pageAspectRatios[0])

        await viewModel.loadChapter()
        await viewModel.loadPageIfNeeded(index: 0)

        // After decoding the 200x400 image, cached ratio should be 0.5
        XCTAssertEqual(viewModel.aspectRatio(for: 0), 0.5, accuracy: 0.01)
        XCTAssertNotNil(viewModel.pageAspectRatios[0])
        XCTAssertEqual(viewModel.pageAspectRatios[0] ?? 0, 0.5, accuracy: 0.01)

        // Unloaded index continues returning defaultAspectRatio
        XCTAssertEqual(
            viewModel.aspectRatio(for: 5),
            ComicReaderViewModel.defaultAspectRatio,
            accuracy: 0.0001
        )
    }

    // MARK: - 6. P1-A1 Reader Preferences, RTL Index Mapping & Tap Zones

    @MainActor
    func testReaderPreferencesDefaultsClampingAndPersistenceAcrossInstances() throws {
        let suiteName = "test.JMStage3Tests.prefs.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock {
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }

        // Verify defaults on a fresh store
        let first = JMReaderPreferences(userDefaults: defaults)
        XCTAssertEqual(first.readingMode, .vertical)
        XCTAssertEqual(JMReaderReadingMode.horizontalLTR, .horizontal)
        XCTAssertEqual(ComicReaderViewModel.ReadingMode.horizontal, .horizontal)
        XCTAssertEqual(JMReaderReadingMode.vertical.toggled, .horizontal)
        XCTAssertEqual(JMReaderReadingMode.horizontal.toggled, .horizontalRTL)
        XCTAssertEqual(JMReaderReadingMode.horizontalRTL.toggled, .vertical)

        XCTAssertTrue(first.isTapZoneEnabled)
        XCTAssertTrue(first.isKeepScreenAwakeEnabled)
        XCTAssertTrue(first.isCornerStatusBarEnabled)
        XCTAssertEqual(first.brightnessDimLevel, 0.0, accuracy: 0.0001)
        XCTAssertEqual(first.verticalPageSpacing, 0, accuracy: 0.0001)
        XCTAssertEqual(first.autoScrollSpeed, 0.0, accuracy: 0.0001)
        XCTAssertFalse(first.isAutoScrollEnabled)

        // Verify clamping and auto-scroll toggle default (60 pt/s)
        first.brightnessDimLevel = 1.4
        XCTAssertEqual(first.brightnessDimLevel, 0.75, accuracy: 0.0001)
        first.brightnessDimLevel = -0.3
        XCTAssertEqual(first.brightnessDimLevel, 0.0, accuracy: 0.0001)

        first.isAutoScrollEnabled = true
        XCTAssertEqual(first.autoScrollSpeed, 60.0, accuracy: 0.0001)
        XCTAssertTrue(first.isAutoScrollEnabled)

        first.autoScrollSpeed = 10.0
        XCTAssertEqual(first.autoScrollSpeed, 30.0, accuracy: 0.0001)
        first.autoScrollSpeed = 300.0
        XCTAssertEqual(first.autoScrollSpeed, 180.0, accuracy: 0.0001)

        first.autoScrollSpeed = 115.0
        first.isAutoScrollEnabled = false
        XCTAssertEqual(first.autoScrollSpeed, 0.0, accuracy: 0.0001)
        first.isAutoScrollEnabled = true
        XCTAssertEqual(first.autoScrollSpeed, 115.0, accuracy: 0.0001)

        // Set custom persisted state and verify reload in a brand-new instance
        first.readingMode = .horizontalRTL
        first.isTapZoneEnabled = false
        first.isKeepScreenAwakeEnabled = false
        first.isCornerStatusBarEnabled = false
        first.brightnessDimLevel = 0.45
        first.verticalPageSpacing = 10
        first.autoScrollSpeed = 95

        let reloaded = JMReaderPreferences(userDefaults: defaults)
        XCTAssertEqual(reloaded.readingMode, .horizontalRTL)
        XCTAssertFalse(reloaded.isTapZoneEnabled)
        XCTAssertFalse(reloaded.isKeepScreenAwakeEnabled)
        XCTAssertFalse(reloaded.isCornerStatusBarEnabled)
        XCTAssertEqual(reloaded.brightnessDimLevel, 0.45, accuracy: 0.0001)
        XCTAssertEqual(reloaded.verticalPageSpacing, 10, accuracy: 0.0001)
        XCTAssertEqual(reloaded.autoScrollSpeed, 95, accuracy: 0.0001)
        XCTAssertTrue(reloaded.isAutoScrollEnabled)
    }

    func testRTLDisplayAndLogicalIndexBidirectionalMapping() {
        // Empty chapter safety
        XCTAssertEqual(JMReaderPreferences.displayIndex(forPageIndex: 0, totalPages: 0, isRTL: false), 0)
        XCTAssertEqual(JMReaderPreferences.displayIndex(forPageIndex: 0, totalPages: 0, isRTL: true), 0)
        XCTAssertEqual(JMReaderPreferences.pageIndex(forDisplayIndex: 0, totalPages: 0, isRTL: true), 0)

        // Single-page chapter
        XCTAssertEqual(JMReaderPreferences.displayIndex(forPageIndex: 0, totalPages: 1, isRTL: true), 0)
        XCTAssertEqual(JMReaderPreferences.pageIndex(forDisplayIndex: 0, totalPages: 1, isRTL: true), 0)

        // 5-page LTR identity
        for page in 0..<5 {
            XCTAssertEqual(JMReaderPreferences.displayIndex(forPageIndex: page, totalPages: 5, isRTL: false), page)
            XCTAssertEqual(JMReaderPreferences.pageIndex(forDisplayIndex: page, totalPages: 5, isRTL: false), page)
        }

        // 5-page RTL mirror: logical 0 -> display 4, logical 4 -> display 0
        XCTAssertEqual(JMReaderPreferences.displayIndex(forPageIndex: 0, totalPages: 5, isRTL: true), 4)
        XCTAssertEqual(JMReaderPreferences.displayIndex(forPageIndex: 1, totalPages: 5, isRTL: true), 3)
        XCTAssertEqual(JMReaderPreferences.displayIndex(forPageIndex: 2, totalPages: 5, isRTL: true), 2)
        XCTAssertEqual(JMReaderPreferences.displayIndex(forPageIndex: 3, totalPages: 5, isRTL: true), 1)
        XCTAssertEqual(JMReaderPreferences.displayIndex(forPageIndex: 4, totalPages: 5, isRTL: true), 0)

        // Out-of-bounds clamping
        XCTAssertEqual(JMReaderPreferences.displayIndex(forPageIndex: -4, totalPages: 5, isRTL: true), 4)
        XCTAssertEqual(JMReaderPreferences.displayIndex(forPageIndex: 99, totalPages: 5, isRTL: true), 0)
        XCTAssertEqual(JMReaderPreferences.pageIndex(forDisplayIndex: -2, totalPages: 5, isRTL: true), 4)
        XCTAssertEqual(JMReaderPreferences.pageIndex(forDisplayIndex: 42, totalPages: 5, isRTL: true), 0)

        // Round-trip involution across varying chapter sizes
        for total in 1...12 {
            for page in 0..<total {
                for isRTL in [false, true] {
                    let display = JMReaderPreferences.displayIndex(forPageIndex: page, totalPages: total, isRTL: isRTL)
                    let restored = JMReaderPreferences.pageIndex(forDisplayIndex: display, totalPages: total, isRTL: isRTL)
                    XCTAssertEqual(restored, page)
                }
            }
        }
    }

    func testTapZoneResolutionForLTRRTLAndDisabledModes() {
        // LTR enabled: left 25% previous, middle 50% toggleHUD, right 25% next
        XCTAssertEqual(JMReaderPreferences.resolveTapZone(normalizedX: 0.0, isRTL: false, isTapZoneEnabled: true), .previousPage)
        XCTAssertEqual(JMReaderPreferences.resolveTapZone(normalizedX: 0.24, isRTL: false, isTapZoneEnabled: true), .previousPage)
        XCTAssertEqual(JMReaderPreferences.resolveTapZone(normalizedX: 0.25, isRTL: false, isTapZoneEnabled: true), .toggleHUD)
        XCTAssertEqual(JMReaderPreferences.resolveTapZone(normalizedX: 0.50, isRTL: false, isTapZoneEnabled: true), .toggleHUD)
        XCTAssertEqual(JMReaderPreferences.resolveTapZone(normalizedX: 0.75, isRTL: false, isTapZoneEnabled: true), .toggleHUD)
        XCTAssertEqual(JMReaderPreferences.resolveTapZone(normalizedX: 0.76, isRTL: false, isTapZoneEnabled: true), .nextPage)
        XCTAssertEqual(JMReaderPreferences.resolveTapZone(normalizedX: 1.0, isRTL: false, isTapZoneEnabled: true), .nextPage)

        // RTL enabled: left 25% nextPage, middle 50% toggleHUD, right 25% previousPage
        XCTAssertEqual(JMReaderPreferences.resolveTapZone(normalizedX: 0.0, isRTL: true, isTapZoneEnabled: true), .nextPage)
        XCTAssertEqual(JMReaderPreferences.resolveTapZone(normalizedX: 0.24, isRTL: true, isTapZoneEnabled: true), .nextPage)
        XCTAssertEqual(JMReaderPreferences.resolveTapZone(normalizedX: 0.25, isRTL: true, isTapZoneEnabled: true), .toggleHUD)
        XCTAssertEqual(JMReaderPreferences.resolveTapZone(normalizedX: 0.50, isRTL: true, isTapZoneEnabled: true), .toggleHUD)
        XCTAssertEqual(JMReaderPreferences.resolveTapZone(normalizedX: 0.75, isRTL: true, isTapZoneEnabled: true), .toggleHUD)
        XCTAssertEqual(JMReaderPreferences.resolveTapZone(normalizedX: 0.76, isRTL: true, isTapZoneEnabled: true), .previousPage)
        XCTAssertEqual(JMReaderPreferences.resolveTapZone(normalizedX: 1.0, isRTL: true, isTapZoneEnabled: true), .previousPage)

        // Disabled always toggles HUD regardless of X or direction
        for x: CGFloat in [0.0, 0.1, 0.5, 0.9, 1.0] {
            XCTAssertEqual(JMReaderPreferences.resolveTapZone(normalizedX: x, isRTL: false, isTapZoneEnabled: false), .toggleHUD)
            XCTAssertEqual(JMReaderPreferences.resolveTapZone(normalizedX: x, isRTL: true, isTapZoneEnabled: false), .toggleHUD)
        }

        // Non-finite values degrade safely to toggleHUD
        XCTAssertEqual(JMReaderPreferences.resolveTapZone(normalizedX: .nan, isRTL: false, isTapZoneEnabled: true), .toggleHUD)
        XCTAssertEqual(JMReaderPreferences.resolveTapZone(normalizedX: .infinity, isRTL: true, isTapZoneEnabled: true), .toggleHUD)
    }

    // MARK: - 7. P1-A3 Cross-Chapter Prefetch & Cached Reuse

    func testCrossChapterPrefetchTriggerThreshold() {
        // 10-page chapter: threshold is index >= 7 (pages 7, 8, 9)
        XCTAssertFalse(ComicReaderViewModel.shouldPrefetchNextChapter(at: 0, totalPages: 10, hasNextChapter: true))
        XCTAssertFalse(ComicReaderViewModel.shouldPrefetchNextChapter(at: 5, totalPages: 10, hasNextChapter: true))
        XCTAssertFalse(ComicReaderViewModel.shouldPrefetchNextChapter(at: 6, totalPages: 10, hasNextChapter: true))
        XCTAssertTrue(ComicReaderViewModel.shouldPrefetchNextChapter(at: 7, totalPages: 10, hasNextChapter: true))
        XCTAssertTrue(ComicReaderViewModel.shouldPrefetchNextChapter(at: 8, totalPages: 10, hasNextChapter: true))
        XCTAssertTrue(ComicReaderViewModel.shouldPrefetchNextChapter(at: 9, totalPages: 10, hasNextChapter: true))

        // Short chapters (< 3 pages) trigger immediately on valid indices
        XCTAssertTrue(ComicReaderViewModel.shouldPrefetchNextChapter(at: 0, totalPages: 2, hasNextChapter: true))
        XCTAssertTrue(ComicReaderViewModel.shouldPrefetchNextChapter(at: 1, totalPages: 2, hasNextChapter: true))
        XCTAssertTrue(ComicReaderViewModel.shouldPrefetchNextChapter(at: 0, totalPages: 1, hasNextChapter: true))

        // No next chapter or invalid bounds never trigger
        XCTAssertFalse(ComicReaderViewModel.shouldPrefetchNextChapter(at: 8, totalPages: 10, hasNextChapter: false))
        XCTAssertFalse(ComicReaderViewModel.shouldPrefetchNextChapter(at: 0, totalPages: 0, hasNextChapter: true))
        XCTAssertFalse(ComicReaderViewModel.shouldPrefetchNextChapter(at: -1, totalPages: 10, hasNextChapter: true))
        XCTAssertFalse(ComicReaderViewModel.shouldPrefetchNextChapter(at: 10, totalPages: 10, hasNextChapter: true))
    }

    @MainActor
    func testCrossChapterPrefetchCachesPayloadAndReusesItOnSwitchToNextChapter() async throws {
        let fixedTimestamp = 1_763_812_800
        let suiteName = "test.JMStage3Tests.prefetch.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("JMStage3PrefetchTests-\(UUID().uuidString)", isDirectory: true)
        let imageCacheDir = tempDir.appendingPathComponent("ImageCache", isDirectory: true)
        let docsDir = tempDir.appendingPathComponent("Docs", isDirectory: true)
        try FileManager.default.createDirectory(at: imageCacheDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: docsDir, withIntermediateDirectories: true)

        addTeardownBlock {
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let jpegData = try makeSolidJPEGData(width: 120, height: 180)
        let ch1 = JMChapterSummary(id: "200001", sort: 1, name: "第1话")
        let ch2 = JMChapterSummary(id: "200002", sort: 2, name: "第2话")

        let transport = Stage3MockHTTPTransport { request in
            let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)
            let path = components?.path ?? ""
            let idParam = components?.queryItems?.first(where: { $0.name == "id" })?.value ?? ""

            if path == "/chapter" {
                let images: [String]
                let name: String
                let sort: Int
                if idParam == ch1.id {
                    images = ["00001.jpg", "00002.jpg", "00003.jpg", "00004.jpg", "00005.jpg"]
                    name = ch1.name
                    sort = 1
                } else {
                    images = ["00001.jpg", "00002.jpg", "00003.jpg", "00004.jpg"]
                    name = ch2.name
                    sort = 2
                }
                let payload: [String: Any] = [
                    "id": idParam,
                    "name": name,
                    "series_id": "200000",
                    "sort": sort,
                    "images": images,
                    "series": [
                        ["id": ch1.id, "sort": 1, "name": ch1.name],
                        ["id": ch2.id, "sort": 2, "name": ch2.name],
                    ],
                ]
                let data = try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: fixedTimestamp)
                return (200, data)
            }

            if path == "/chapter_view_template" {
                let template = "<html><script>var scramble_id = 220980;</script></html>"
                return (200, Data(template.utf8))
            }

            if path.contains("/media/photos/") {
                return (200, jpegData)
            }

            return (404, Data())
        }

        let domainManager = JMDomainManager(transport: transport, userDefaultsSuiteName: suiteName)
        let apiClient = JMApiClient(
            domainManager: domainManager,
            transport: transport,
            timestampProvider: { fixedTimestamp }
        )
        let imageLoader = JMImageLoader(
            domainManager: domainManager,
            transport: transport,
            cacheDirectoryURL: imageCacheDir,
            userDefaultsSuiteName: suiteName
        )
        let preferences = JMReaderPreferences(userDefaults: defaults)
        let appState = AppState(userDefaults: defaults)

        let context = JMReaderContext(
            albumId: "200000",
            albumTitle: "Prefetch Test Series",
            chapterId: ch1.id,
            chapterTitle: ch1.name,
            chapterSort: 1,
            chapters: [ch1, ch2]
        )
        let viewModel = ComicReaderViewModel(
            appState: appState,
            context: context,
            apiClient: apiClient,
            imageLoader: imageLoader,
            domainManager: domainManager,
            documentsURL: docsDir,
            preferences: preferences
        )

        await viewModel.loadChapter()
        XCTAssertEqual(viewModel.totalPages, 5)
        XCTAssertTrue(viewModel.hasNextChapter)

        // Page 1 is before the last-3 threshold (5 - 3 = 2): must NOT trigger next-chapter prefetch
        viewModel.onPageVisible(1)
        XCTAssertNil(viewModel.prefetchedNextChapter[ch2.id])
        let ch2FetchBefore = await transport.count(path: "/chapter", queryId: ch2.id)
        XCTAssertEqual(ch2FetchBefore, 0)

        // Page 2 hits threshold (2 >= 5 - 3): must prefetch chapter 2 detail + scramble + first 3 pages
        viewModel.onPageVisible(2)
        await viewModel.waitForPrefetch(chapterId: ch2.id)

        let prefetched = try XCTUnwrap(viewModel.prefetchedNextChapter[ch2.id])
        XCTAssertEqual(prefetched.chapterId, ch2.id)
        XCTAssertEqual(prefetched.detail.images, ["00001.jpg", "00002.jpg", "00003.jpg", "00004.jpg"])
        XCTAssertEqual(prefetched.scrambleId, 220980)

        let ch2FetchAfterPrefetch = await transport.count(path: "/chapter", queryId: ch2.id)
        XCTAssertEqual(ch2FetchAfterPrefetch, 1)

        // Verify first 3 pages of ch2 were preloaded, and 4th page was not yet fetched
        let ch2Page1Fetches = await transport.count(pathContaining: "/media/photos/\(ch2.id)/00001.jpg")
        let ch2Page2Fetches = await transport.count(pathContaining: "/media/photos/\(ch2.id)/00002.jpg")
        let ch2Page3Fetches = await transport.count(pathContaining: "/media/photos/\(ch2.id)/00003.jpg")
        let ch2Page4Fetches = await transport.count(pathContaining: "/media/photos/\(ch2.id)/00004.jpg")
        XCTAssertEqual(ch2Page1Fetches, 1)
        XCTAssertEqual(ch2Page2Fetches, 1)
        XCTAssertEqual(ch2Page3Fetches, 1)
        XCTAssertEqual(ch2Page4Fetches, 0)

        // Switching to next chapter must reuse prefetched metadata with ZERO additional /chapter requests
        viewModel.switchToNextChapter()
        await viewModel.waitForChapterLoad()

        XCTAssertEqual(viewModel.currentChapterId, ch2.id)
        XCTAssertEqual(viewModel.totalPages, 4)
        XCTAssertEqual(viewModel.currentPageIndex, 0)
        XCTAssertEqual(viewModel.scrambleId, 220980)
        XCTAssertNil(viewModel.chapterErrorMessage)
        XCTAssertNil(viewModel.prefetchedNextChapter[ch2.id])

        let ch2FetchAfterSwitch = await transport.count(path: "/chapter", queryId: ch2.id)
        XCTAssertEqual(ch2FetchAfterSwitch, 1, "switchToNextChapter must reuse prefetched chapter detail")

        // Loading page 0 of ch2 must hit JMImageLoader cache with ZERO extra CDN fetch
        await viewModel.loadPageIfNeeded(index: 0)
        XCTAssertNotNil(viewModel.pageState(for: 0).image)
        let ch2Page1FetchesAfterLoad = await transport.count(pathContaining: "/media/photos/\(ch2.id)/00001.jpg")
        XCTAssertEqual(ch2Page1FetchesAfterLoad, 1, "First page of next chapter should be served from preloaded cache")
    }

    // MARK: - 8. Reader Audit Regression Tests

    @MainActor
    func testRapidChapterSwitchRaceResetsSynchronouslyAndDoesNotStallFinalChapter() async throws {
        let fixedTimestamp = 1_763_812_800
        let suiteName = "test.JMStage3Tests.rapidswitch.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("JMStage3RapidSwitch-\(UUID().uuidString)", isDirectory: true)
        let imageCacheDir = tempDir.appendingPathComponent("ImageCache", isDirectory: true)
        let docsDir = tempDir.appendingPathComponent("Docs", isDirectory: true)
        try FileManager.default.createDirectory(at: imageCacheDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: docsDir, withIntermediateDirectories: true)

        let chBGate = Stage3AsyncGate()
        let chBStartedGate = Stage3AsyncGate()
        addTeardownBlock {
            Task {
                await chBGate.open()
                await chBStartedGate.open()
            }
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let jpegData = try makeSolidJPEGData(width: 100, height: 150)
        let chA = JMChapterSummary(id: "310001", sort: 1, name: "第1话")
        let chB = JMChapterSummary(id: "310002", sort: 2, name: "第2话")
        let chC = JMChapterSummary(id: "310003", sort: 3, name: "第3话")
        let allChapters = [chA, chB, chC]

        let transport = Stage3MockHTTPTransport { request in
            let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)
            let path = components?.path ?? ""
            let idParam = components?.queryItems?.first(where: { $0.name == "id" })?.value ?? ""

            if path == "/chapter" {
                if idParam == chB.id {
                    await chBStartedGate.open()
                    await chBGate.wait()
                }
                let images: [String]
                let sort: Int
                switch idParam {
                case chA.id:
                    images = ["00001.jpg", "00002.jpg", "00003.jpg"]
                    sort = 1
                case chB.id:
                    images = ["00001.jpg", "00002.jpg"]
                    sort = 2
                default:
                    images = ["00001.jpg", "00002.jpg", "00003.jpg", "00004.jpg"]
                    sort = 3
                }
                let payload: [String: Any] = [
                    "id": idParam,
                    "name": "第\(sort)话",
                    "series_id": "310000",
                    "sort": sort,
                    "images": images,
                    "series": allChapters.map { ["id": $0.id, "sort": $0.sort, "name": $0.name] },
                ]
                return (200, try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: fixedTimestamp))
            }

            if path == "/chapter_view_template" {
                return (200, Data("<html><script>var scramble_id = 220980;</script></html>".utf8))
            }

            if path.contains("/media/photos/") {
                return (200, jpegData)
            }

            return (404, Data())
        }

        let domainManager = JMDomainManager(transport: transport, userDefaultsSuiteName: suiteName)
        let apiClient = JMApiClient(
            domainManager: domainManager,
            transport: transport,
            timestampProvider: { fixedTimestamp }
        )
        let imageLoader = JMImageLoader(
            domainManager: domainManager,
            transport: transport,
            cacheDirectoryURL: imageCacheDir,
            userDefaultsSuiteName: suiteName
        )
        let appState = AppState(userDefaults: defaults)
        let viewModel = ComicReaderViewModel(
            appState: appState,
            context: JMReaderContext(
                albumId: "310000",
                albumTitle: "Rapid Switch Series",
                chapterId: chA.id,
                chapterTitle: chA.name,
                chapterSort: 1,
                chapters: allChapters
            ),
            apiClient: apiClient,
            imageLoader: imageLoader,
            domainManager: domainManager,
            documentsURL: docsDir,
            preferences: JMReaderPreferences(userDefaults: defaults)
        )

        await viewModel.loadChapter()
        XCTAssertEqual(viewModel.currentChapterId, chA.id)
        XCTAssertEqual(viewModel.totalPages, 3)
        XCTAssertFalse(viewModel.isLoadingChapter)
        await viewModel.loadPageIfNeeded(index: 0)
        viewModel.currentPageIndex = 2

        // Rapid A -> B: state must reset synchronously BEFORE any async suspension
        viewModel.switchToChapter(chB)
        XCTAssertEqual(viewModel.currentChapterId, chB.id)
        XCTAssertTrue(viewModel.isLoadingChapter, "switchToChapter must synchronously set isLoadingChapter = true")
        XCTAssertTrue(viewModel.pageFilenames.isEmpty, "switchToChapter must synchronously clear stale pageFilenames")
        XCTAssertTrue(viewModel.localPageURLs.isEmpty)
        XCTAssertTrue(viewModel.pageStates.isEmpty)
        XCTAssertTrue(viewModel.pageAspectRatios.isEmpty)
        XCTAssertEqual(viewModel.currentPageIndex, 0)

        // Allow Task B to enter in-flight /chapter request, then immediately switch B -> C
        await chBStartedGate.wait()
        viewModel.switchToChapter(chC)
        XCTAssertEqual(viewModel.currentChapterId, chC.id)
        XCTAssertTrue(viewModel.isLoadingChapter)

        // Wait for C to load first, then release stale Task B so it unwinds after C has loaded
        await viewModel.waitForChapterLoad()
        await chBGate.open()
        try await Task.sleep(for: .milliseconds(40))

        XCTAssertEqual(viewModel.currentChapterId, chC.id)
        XCTAssertFalse(viewModel.isLoadingChapter, "Cancelled Task B must never leave Chapter C stuck on loading")
        XCTAssertEqual(viewModel.totalPages, 4)
        XCTAssertEqual(viewModel.pageFilenames, ["00001.jpg", "00002.jpg", "00003.jpg", "00004.jpg"])
        XCTAssertNil(viewModel.chapterErrorMessage)
    }

    @MainActor
    func testDecoupledMetadataPrefetchDoesNotBlockChapterEntryOnPreviewImages() async throws {
        let fixedTimestamp = 1_763_812_800
        let suiteName = "test.JMStage3Tests.decoupledprefetch.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("JMStage3DecoupledPrefetch-\(UUID().uuidString)", isDirectory: true)
        let imageCacheDir = tempDir.appendingPathComponent("ImageCache", isDirectory: true)
        let docsDir = tempDir.appendingPathComponent("Docs", isDirectory: true)
        try FileManager.default.createDirectory(at: imageCacheDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: docsDir, withIntermediateDirectories: true)

        let ch2MetadataStartedGate = Stage3AsyncGate()
        let ch2MetadataGate = Stage3AsyncGate()
        let ch2ImagesGate = Stage3AsyncGate()
        let ch2ImageRequestedGate = Stage3AsyncGate()
        addTeardownBlock {
            Task {
                await ch2MetadataStartedGate.open()
                await ch2MetadataGate.open()
                await ch2ImagesGate.open()
                await ch2ImageRequestedGate.open()
            }
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let jpegData = try makeSolidJPEGData(width: 100, height: 150)
        let ch1 = JMChapterSummary(id: "320001", sort: 1, name: "第1话")
        let ch2 = JMChapterSummary(id: "320002", sort: 2, name: "第2话")

        let transport = Stage3MockHTTPTransport { request in
            let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)
            let path = components?.path ?? ""
            let idParam = components?.queryItems?.first(where: { $0.name == "id" })?.value ?? ""

            if path == "/chapter" {
                if idParam == ch2.id {
                    await ch2MetadataStartedGate.open()
                    await ch2MetadataGate.wait()
                }
                let images = idParam == ch1.id
                    ? ["00001.jpg", "00002.jpg", "00003.jpg", "00004.jpg", "00005.jpg"]
                    : ["00001.jpg", "00002.jpg", "00003.jpg", "00004.jpg"]
                let payload: [String: Any] = [
                    "id": idParam,
                    "name": idParam == ch1.id ? ch1.name : ch2.name,
                    "series_id": "320000",
                    "sort": idParam == ch1.id ? 1 : 2,
                    "images": images,
                    "series": [
                        ["id": ch1.id, "sort": 1, "name": ch1.name],
                        ["id": ch2.id, "sort": 2, "name": ch2.name],
                    ],
                ]
                return (200, try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: fixedTimestamp))
            }

            if path == "/chapter_view_template" {
                return (200, Data("<html><script>var scramble_id = 220980;</script></html>".utf8))
            }

            if path.contains("/media/photos/\(ch2.id)/") {
                await ch2ImageRequestedGate.open()
                await ch2ImagesGate.wait()
                return (200, jpegData)
            }

            if path.contains("/media/photos/") {
                return (200, jpegData)
            }

            return (404, Data())
        }

        let domainManager = JMDomainManager(transport: transport, userDefaultsSuiteName: suiteName)
        let apiClient = JMApiClient(
            domainManager: domainManager,
            transport: transport,
            timestampProvider: { fixedTimestamp }
        )
        let imageLoader = JMImageLoader(
            domainManager: domainManager,
            transport: transport,
            cacheDirectoryURL: imageCacheDir,
            userDefaultsSuiteName: suiteName
        )
        let viewModel = ComicReaderViewModel(
            appState: AppState(userDefaults: defaults),
            context: JMReaderContext(
                albumId: "320000",
                albumTitle: "Decoupled Prefetch Series",
                chapterId: ch1.id,
                chapterTitle: ch1.name,
                chapterSort: 1,
                chapters: [ch1, ch2]
            ),
            apiClient: apiClient,
            imageLoader: imageLoader,
            domainManager: domainManager,
            documentsURL: docsDir,
            preferences: JMReaderPreferences(userDefaults: defaults)
        )

        await viewModel.loadChapter()
        XCTAssertEqual(viewModel.totalPages, 5)

        // Start cross-chapter prefetch and wait until ch2 metadata fetch is in flight
        viewModel.onPageVisible(2)
        await ch2MetadataStartedGate.wait()
        XCTAssertNil(viewModel.prefetchedNextChapter[ch2.id])

        // Switch to ch2 WHILE metadata prefetch is still in flight; wait briefly so loadChapter() parks on metadataTask
        viewModel.switchToNextChapter()
        try await Task.sleep(for: .milliseconds(20))
        await ch2MetadataGate.open()

        // waitForChapterLoad() must complete immediately once metadata arrives without blocking on blocked preview images
        await viewModel.waitForChapterLoad()
        await ch2ImageRequestedGate.wait()

        XCTAssertEqual(viewModel.currentChapterId, ch2.id)
        XCTAssertFalse(viewModel.isLoadingChapter)
        XCTAssertEqual(viewModel.totalPages, 4)
        XCTAssertNil(viewModel.chapterErrorMessage)

        let ch2MetadataFetches = await transport.count(path: "/chapter", queryId: ch2.id)
        XCTAssertEqual(ch2MetadataFetches, 1, "Chapter switch must reuse in-flight prefetched metadata without re-fetching")

        // Release blocked preview images and confirm background warm-up finishes cleanly
        await ch2ImagesGate.open()
        await viewModel.waitForPrefetch(chapterId: ch2.id, includePreviewImages: true)
    }

    @MainActor
    func testPartialDownloadFallsBackToOnlineInsteadOfTruncatedOfflineChapter() async throws {
        let fixedTimestamp = 1_763_812_800
        let suiteName = "test.JMStage3Tests.partialoffline.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("JMStage3PartialOffline-\(UUID().uuidString)", isDirectory: true)
        let imageCacheDir = tempDir.appendingPathComponent("ImageCache", isDirectory: true)
        let docsDir = tempDir.appendingPathComponent("Docs", isDirectory: true)
        try FileManager.default.createDirectory(at: imageCacheDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: docsDir, withIntermediateDirectories: true)

        addTeardownBlock {
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let albumId = "330000"
        let albumTitle = "Partial Download Comic"
        let ch1 = JMChapterSummary(id: "330001", sort: 1, name: "第1话")

        // Write only 2 partial local pages on disk for a 6-page online chapter
        let chapterDir = try XCTUnwrap(
            JMOfflineLocator.chapterDirectoryURL(
                albumId: albumId,
                albumTitle: albumTitle,
                chapterSort: 1,
                photoId: ch1.id,
                documentsURL: docsDir
            )
        )
        try FileManager.default.createDirectory(at: chapterDir, withIntermediateDirectories: true)
        let jpegData = try makeSolidJPEGData(width: 80, height: 120)
        try jpegData.write(to: chapterDir.appendingPathComponent("00001.jpg"))
        try jpegData.write(to: chapterDir.appendingPathComponent("00002.jpg"))

        let transport = Stage3MockHTTPTransport { request in
            let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)
            let path = components?.path ?? ""
            if path == "/chapter" {
                let payload: [String: Any] = [
                    "id": ch1.id,
                    "name": ch1.name,
                    "series_id": albumId,
                    "sort": 1,
                    "images": ["00001.jpg", "00002.jpg", "00003.jpg", "00004.jpg", "00005.jpg", "00006.jpg"],
                    "series": [["id": ch1.id, "sort": 1, "name": ch1.name]],
                ]
                return (200, try Self.makeEncryptedEnvelope(jsonObject: payload, timestamp: fixedTimestamp))
            }
            if path == "/chapter_view_template" {
                return (200, Data("<html><script>var scramble_id = 220980;</script></html>".utf8))
            }
            if path.contains("/media/photos/") {
                return (200, jpegData)
            }
            return (404, Data())
        }

        let domainManager = JMDomainManager(transport: transport, userDefaultsSuiteName: suiteName)
        let apiClient = JMApiClient(
            domainManager: domainManager,
            transport: transport,
            timestampProvider: { fixedTimestamp }
        )
        let imageLoader = JMImageLoader(
            domainManager: domainManager,
            transport: transport,
            cacheDirectoryURL: imageCacheDir,
            userDefaultsSuiteName: suiteName
        )
        let appState = AppState(userDefaults: defaults)
        let chapterKey = DownloadedChapter.makeChapterKey(albumId: albumId, chapterId: ch1.id)
        let viewModel = ComicReaderViewModel(
            appState: appState,
            context: JMReaderContext(
                albumId: albumId,
                albumTitle: albumTitle,
                chapterId: ch1.id,
                chapterTitle: ch1.name,
                chapterSort: 1,
                chapters: [ch1]
            ),
            apiClient: apiClient,
            imageLoader: imageLoader,
            domainManager: domainManager,
            documentsURL: docsDir,
            preferences: JMReaderPreferences(userDefaults: defaults)
        )

        // All non-completed download states must NOT be treated as offline
        for incompleteStatus in [JMDownloadStatus.queued, .downloading, .paused, .partialFailure] {
            appState.chapterStatuses[chapterKey] = incompleteStatus
            XCTAssertFalse(
                viewModel.isChapterOffline(ch1),
                "Status \(incompleteStatus.rawValue) must not be mislabeled as offline"
            )
        }

        // Loading while downloading must open online with all 6 pages (not truncated to 2)
        appState.chapterStatuses[chapterKey] = .downloading
        await viewModel.loadChapter()
        XCTAssertFalse(viewModel.isOfflineChapter)
        XCTAssertEqual(viewModel.totalPages, 6)

        // Loading while partialFailure must also open online with all 6 pages
        appState.chapterStatuses[chapterKey] = .partialFailure
        await viewModel.loadChapter()
        XCTAssertFalse(viewModel.isOfflineChapter)
        XCTAssertEqual(viewModel.totalPages, 6)

        let onlineFetches = await transport.count(path: "/chapter", queryId: ch1.id)
        XCTAssertEqual(onlineFetches, 2)

        // Once status becomes .completed, chapter opens offline with 0 extra network calls
        appState.chapterStatuses[chapterKey] = .completed
        XCTAssertTrue(viewModel.isChapterOffline(ch1))
        await viewModel.loadChapter()
        XCTAssertTrue(viewModel.isOfflineChapter)
        XCTAssertEqual(viewModel.totalPages, 2)
        let fetchesAfterCompleted = await transport.count(path: "/chapter", queryId: ch1.id)
        XCTAssertEqual(fetchesAfterCompleted, 2)

        // When status is nil (unmanaged/imported local folder), valid local files still open offline
        appState.chapterStatuses.removeValue(forKey: chapterKey)
        XCTAssertTrue(viewModel.isChapterOffline(ch1))
        await viewModel.loadChapter()
        XCTAssertTrue(viewModel.isOfflineChapter)
        XCTAssertEqual(viewModel.totalPages, 2)
    }

    @MainActor
    func testMountedRangeProtectedFromDistantPageTrimAndLayoutRevisionSeparated() async throws {
        let suiteName = "test.JMStage3Tests.trimprotect.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("JMStage3TrimProtect-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        addTeardownBlock {
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let albumId = "340000"
        let albumTitle = "Trim Protection Comic"
        let chId = "340001"
        let chapterDir = try XCTUnwrap(
            JMOfflineLocator.chapterDirectoryURL(
                albumId: albumId,
                albumTitle: albumTitle,
                chapterSort: 1,
                photoId: chId,
                documentsURL: tempDir
            )
        )
        try FileManager.default.createDirectory(at: chapterDir, withIntermediateDirectories: true)
        let jpegData = try makeSolidJPEGData(width: 120, height: 60)
        for pageNumber in 1...20 {
            try jpegData.write(to: chapterDir.appendingPathComponent(String(format: "%05d.jpg", pageNumber)))
        }

        let viewModel = ComicReaderViewModel(
            appState: AppState(userDefaults: defaults),
            context: JMReaderContext(
                albumId: albumId,
                albumTitle: albumTitle,
                chapterId: chId,
                chapterTitle: "第1话",
                chapterSort: 1,
                chapters: [JMChapterSummary(id: chId, sort: 1, name: "第1话")]
            ),
            documentsURL: tempDir,
            preferences: JMReaderPreferences(userDefaults: defaults)
        )

        await viewModel.loadChapter()
        XCTAssertEqual(viewModel.totalPages, 20)
        for idx in 0..<20 {
            await viewModel.loadPageIfNeeded(index: idx)
        }

        // Mounted vertical strip covers 3...17 (wider than 10 ± 5 = 5...15)
        let layoutRevBeforeTrim = viewModel.layoutRevision
        let renderRevBeforeTrim = viewModel.pageRenderRevision
        viewModel.updateMountedPageRange(3...17)
        viewModel.onPageVisible(10)

        // Pages inside mountedRange (including 3, 4, 16, 17) must stay loaded; pages outside must trim
        for idx in 0..<20 {
            let isLoaded = viewModel.pageState(for: idx).image != nil
            if (3...17).contains(idx) {
                XCTAssertTrue(isLoaded, "Mounted page \(idx) must be protected from eviction")
            } else {
                XCTAssertFalse(isLoaded, "Unmounted distant page \(idx) should be evicted to .idle")
            }
        }
        XCTAssertEqual(
            viewModel.layoutRevision,
            layoutRevBeforeTrim,
            "Trimming page images must not bump layoutRevision"
        )
        XCTAssertGreaterThan(viewModel.pageRenderRevision, renderRevBeforeTrim)

        // Clearing mounted range allows pages outside 10 ± 5 to be evicted normally
        viewModel.updateMountedPageRange(nil)
        viewModel.onPageVisible(10)
        for idx in 0..<20 {
            let isLoaded = viewModel.pageState(for: idx).image != nil
            if (5...15).contains(idx) {
                XCTAssertTrue(isLoaded, "Page \(idx) within ±5 window must remain loaded")
            } else {
                XCTAssertFalse(isLoaded, "Page \(idx) outside ±5 window should trim once unmounted")
            }
        }
    }

    @MainActor
    func testRetryPageUUIDTokenPreventsCancelledAttemptFromClobberingNewerRetry() async throws {
        let suiteName = "test.JMStage3Tests.retrytoken.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("JMStage3RetryToken-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        addTeardownBlock {
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let albumId = "350000"
        let albumTitle = "Retry Token Comic"
        let chId = "350001"
        let chapterDir = try XCTUnwrap(
            JMOfflineLocator.chapterDirectoryURL(
                albumId: albumId,
                albumTitle: albumTitle,
                chapterSort: 1,
                photoId: chId,
                documentsURL: tempDir
            )
        )
        try FileManager.default.createDirectory(at: chapterDir, withIntermediateDirectories: true)
        let jpegData = try makeSolidJPEGData(width: 600, height: 900)
        for pageNumber in 1...8 {
            try jpegData.write(to: chapterDir.appendingPathComponent(String(format: "%05d.jpg", pageNumber)))
        }

        let viewModel = ComicReaderViewModel(
            appState: AppState(userDefaults: defaults),
            context: JMReaderContext(
                albumId: albumId,
                albumTitle: albumTitle,
                chapterId: chId,
                chapterTitle: "第1话",
                chapterSort: 1,
                chapters: [JMChapterSummary(id: chId, sort: 1, name: "第1话")]
            ),
            documentsURL: tempDir,
            preferences: JMReaderPreferences(userDefaults: defaults)
        )

        await viewModel.loadChapter()
        XCTAssertEqual(viewModel.totalPages, 8)

        // Rapidly start an initial load from .idle and supersede it with overlapping retryPage calls on each page
        for pageIdx in 0..<8 {
            let initialTask = Task { @MainActor in
                await viewModel.loadPageIfNeeded(index: pageIdx)
            }
            await Task.yield()
            let retry1 = Task { @MainActor in
                await viewModel.retryPage(index: pageIdx)
            }
            await Task.yield()
            let retry2 = Task { @MainActor in
                await viewModel.retryPage(index: pageIdx)
            }

            await initialTask.value
            await retry1.value
            await retry2.value

            XCTAssertNotNil(
                viewModel.pageState(for: pageIdx).image,
                "Cancelled earlier load/retry must never overwrite newer loaded image (page \(pageIdx))"
            )
        }
    }

    @MainActor
    func testReaderSystemStateCoordinatorRefCountsOverlappingReaders() {
        var idleDisabled = false
        var batteryMonitoring = false

        let coordinator = JMReaderSystemStateCoordinator(
            readIdleTimerDisabled: { idleDisabled },
            writeIdleTimerDisabled: { idleDisabled = $0 },
            readBatteryMonitoringEnabled: { batteryMonitoring },
            writeBatteryMonitoringEnabled: { batteryMonitoring = $0 }
        )

        let readerA = UUID()
        let readerB = UUID()

        // Reader A enters with keep-awake + corner status bar enabled (0 -> 1)
        coordinator.setIdleTimerDisabled(true, for: readerA)
        coordinator.setBatteryMonitoringEnabled(true, for: readerA)
        XCTAssertTrue(idleDisabled)
        XCTAssertTrue(batteryMonitoring)
        XCTAssertEqual(coordinator.idleTimerActiveCount, 1)
        XCTAssertEqual(coordinator.batteryMonitoringActiveCount, 1)

        // Overlapping Reader B enters (1 -> 2): must NOT corrupt baseline snapshot
        coordinator.setIdleTimerDisabled(true, for: readerB)
        coordinator.setBatteryMonitoringEnabled(true, for: readerB)
        XCTAssertTrue(idleDisabled)
        XCTAssertTrue(batteryMonitoring)
        XCTAssertEqual(coordinator.idleTimerActiveCount, 2)
        XCTAssertEqual(coordinator.batteryMonitoringActiveCount, 2)

        // Reader A disappears first (2 -> 1): Reader B must keep screen awake & battery monitoring active
        coordinator.releaseAll(for: readerA)
        XCTAssertTrue(idleDisabled)
        XCTAssertTrue(batteryMonitoring)
        XCTAssertEqual(coordinator.idleTimerActiveCount, 1)
        XCTAssertEqual(coordinator.batteryMonitoringActiveCount, 1)

        // Reader B disappears (1 -> 0): restores original false values with zero leak
        coordinator.releaseAll(for: readerB)
        XCTAssertFalse(idleDisabled)
        XCTAssertFalse(batteryMonitoring)
        XCTAssertEqual(coordinator.idleTimerActiveCount, 0)
        XCTAssertEqual(coordinator.batteryMonitoringActiveCount, 0)
    }

    // MARK: - Helpers

    private static func makeEncryptedEnvelope(
        jsonObject: Any,
        timestamp: Int,
        secret: String = JMConstants.appDataSecret
    ) throws -> Data {
        let plainData = try JSONSerialization.data(withJSONObject: jsonObject)
        let keyData = Data(JMCrypto.md5Hex("\(timestamp)\(secret)").utf8)
        let encrypted = try JMCrypto.encryptAES256ECB(data: plainData, key: keyData)
        let envelope: [String: Any] = [
            "code": 200,
            "data": encrypted.base64EncodedString(),
        ]
        return try JSONSerialization.data(withJSONObject: envelope)
    }

    private func makeSolidJPEGData(width: Int, height: Int) throws -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let image = UIGraphicsImageRenderer(
            size: CGSize(width: width, height: height),
            format: format
        ).image { ctx in
            UIColor.black.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        return try XCTUnwrap(image.jpegData(compressionQuality: 0.9))
    }
}

private actor Stage3MockHTTPTransport: JMHTTPTransport {
    typealias Handler = @Sendable (URLRequest) async throws -> (Int, Data)

    private let handler: Handler
    private var recordedURLs: [URL] = []

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url else {
            throw JMApiError.invalidURL("<nil>")
        }
        recordedURLs.append(url)
        let (status, payload) = try await handler(request)
        guard let response = HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        ) else {
            throw JMApiError.nonHTTPResponse
        }
        return (payload, response)
    }

    func count(path: String, queryId: String) -> Int {
        recordedURLs.filter { url in
            guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
                return false
            }
            let idValue = components.queryItems?.first(where: { $0.name == "id" })?.value
            return components.path == path && idValue == queryId
        }.count
    }

    func count(pathContaining substring: String) -> Int {
        recordedURLs.filter { $0.path.contains(substring) }.count
    }
}

private actor Stage3AsyncGate {
    private var isOpen = false
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var cancelledIds: Set<UUID> = []

    func wait() async {
        if isOpen || Task.isCancelled { return }
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if isOpen || cancelledIds.remove(id) != nil {
                    continuation.resume()
                } else {
                    waiters[id] = continuation
                }
            }
        } onCancel: {
            Task {
                await self.cancelWaiter(id: id)
            }
        }
    }

    private func cancelWaiter(id: UUID) {
        if let continuation = waiters.removeValue(forKey: id) {
            continuation.resume()
        } else if !isOpen {
            cancelledIds.insert(id)
        }
    }

    func open() {
        isOpen = true
        cancelledIds.removeAll()
        let pending = waiters.values
        waiters.removeAll()
        for continuation in pending {
            continuation.resume()
        }
    }
}
