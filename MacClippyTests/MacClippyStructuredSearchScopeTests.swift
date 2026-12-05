import Foundation
import XCTest

@testable import MacClippy
import MacClippyCore

final class MacClippyStructuredSearchScopeTests: XCTestCase {
    private var root: URL!
    private var runtime: MacClippyRuntime!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacClippyStructuredSearchScope-\(UUID().uuidString)", isDirectory: true)
        runtime = try MacClippyRuntime(paths: MacClippyPaths(rootURL: root))
    }

    override func tearDownWithError() throws {
        runtime?.closeForTesting()
        runtime = nil
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    func testCompositePagesPreserveFilteredResultsAcrossContinuations() throws {
        var expected = Set<RecordID>()
        for index in 0..<60 {
            let eligible = index % 3 == 0
            let record = try runtime.appendTestRecord(
                .text("common record \(index)"),
                sourceAppBundleID: eligible ? "com.example.scoped" : "com.example.other",
                now: Date(timeIntervalSince1970: Double(index + 1))
            )
            try runtime.searchStore.upsert(id: record.id, text: record.preview)
            if eligible { expected.insert(record.id) }
        }
        let first = try runtime.historyPage(limit: 16, query: "common app:scoped type:text")
        let cursor = try XCTUnwrap(first.nextPageToken)
        let second = try runtime.historyPage(limit: 16, query: "common app:scoped type:text", pageToken: cursor)
        let ids = first.items.map(\.id) + second.items.map(\.id)

        XCTAssertEqual(first.items.count, 16)
        XCTAssertEqual(second.items.count, 4)
        XCTAssertNil(second.nextPageToken)
        XCTAssertEqual(Set(ids), expected)
        XCTAssertEqual(ids.count, expected.count)
    }

    func testCompositeCJKAndURLFiltersUseTheSameScopeAsMetadataHistory() throws {
        let link = try runtime.appendTestRecord(.text("https://example.com/世界"))
        let text = try runtime.appendTestRecord(.text("你好世界"))
        try runtime.searchStore.upsert(id: link.id, text: link.preview)
        try runtime.searchStore.upsert(id: text.id, text: text.preview)

        XCTAssertEqual(try runtime.historyPage(limit: 16, query: "世界 type:url").items.map(\.id), [link.id])
        XCTAssertTrue(try runtime.historyPage(limit: 16, query: "世界 type:image").items.isEmpty)
        XCTAssertTrue(try runtime.historyPage(limit: 16, query: "世界 app:missing").items.isEmpty)
    }

    func testCJKMissAllowsIndexedCaptureWhileScanIsInProgressAndCancelsCleanly() throws {
        let runtime = try XCTUnwrap(runtime)
        for index in 0..<320 {
            let text = "中文数据库夹具 \(index)"
            let item = try runtime.appendTestRecord(.text(text))
            try runtime.searchStore.upsert(id: item.id, text: text)
        }
        let scanStarted = DispatchSemaphore(value: 0)
        let captureFinished = DispatchSemaphore(value: 0)
        let capture = expectation(description: "captured and indexed")
        DispatchQueue.global().async {
            defer { captureFinished.signal(); capture.fulfill() }
            guard scanStarted.wait(timeout: .now() + 3) == .success else {
                return XCTFail("The substring scan never started")
            }
            do {
                let item = try runtime.appendTestRecord(.text("并发采集"))
                try runtime.searchStore.upsert(id: item.id, text: "并发采集")
            } catch { XCTFail("Concurrent capture failed: \(error)") }
        }
        var checks = 0
        let matches = try runtime.searchStore.historyMatches(
            .init(terms: ["从未出现"], limit: 16), in: runtime.clipboardStore
        ) {
            checks += 1
            // The entry check precedes SQL. Subsequent checks run inside SQLite's progress handler.
            if checks == 2 {
                scanStarted.signal()
                XCTAssertEqual(captureFinished.wait(timeout: .now() + 3), .success)
            }
            return checks >= 2
        }
        wait(for: [capture], timeout: 4)
        XCTAssertTrue(matches.isEmpty)
        XCTAssertGreaterThanOrEqual(checks, 2)
        XCTAssertEqual(try runtime.historyPage(limit: 16, query: "并发采集").items.count, 1)
    }

    @MainActor
    func testTypingBeforeFirstPageAndConcurrentCapturePublishLatestResults() throws {
        let runtime = try XCTUnwrap(runtime)
        let first = try runtime.appendTestRecord(.text("earlyquery"))
        try runtime.searchStore.upsert(id: first.id, text: "earlyquery")
        let board = try runtime.createPinboard(name: "Sidebar", color: nil)
        let model = MacClippyDockModel(runtime: runtime)
        MacClippyMainHop.setCaptureForTesting(true)
        model.beginSession()
        defer { model.endSession() }

        // Pause the first read to type two different queries before anything can render.
        model.reloadQueue.suspend()
        model.reload()
        model.query = "replaced"
        model.query = "earlyquery"
        runtime.afterHistorySearchReadForTesting = {
            runtime.afterHistorySearchReadForTesting = nil
            do {
                let second = try runtime.appendTestRecord(.text("earlyquery concurrent"))
                try runtime.searchStore.upsert(id: second.id, text: "earlyquery concurrent")
            } catch { XCTFail("Could not commit the concurrent fixture: \(error)") }
        }
        model.reloadQueue.resume()
        MacClippyTestWait.until({
            model.historyQuery == "earlyquery" && model.visibleItems.count == 2 && model.pinboards.first?.id == board.id
        }, failOnTimeout: true)
        XCTAssertNil(model.historyLoadError)
        XCTAssertNil(model.pageError)
        XCTAssertEqual(model.visibleItems.last?.id, first.id)
        XCTAssertEqual(model.focusedItem?.id, model.visibleItems.first?.id)
    }

    func testCancelledScopeBuildReturnsNoPartialSearchResults() throws {
        let record = try runtime.appendTestRecord(.text("common text"))
        try runtime.searchStore.upsert(id: record.id, text: record.preview)
        var checks = 0
        let page = try runtime.historyPage(limit: 16, query: "common type:text") {
            checks += 1
            return checks >= 3
        }
        XCTAssertTrue(page.items.isEmpty)
        XCTAssertNil(page.nextPageToken)
    }

    func testCompositeScopePreservesUnicodeAndLegacyAppNameMatching() throws {
        let bundleID = "com.example.revieweditor"
        MacClippySourceAppResolver.testDisplayNames[bundleID] = "ÉDITEUR"
        defer { MacClippySourceAppResolver.testDisplayNames.removeValue(forKey: bundleID) }
        let record = try runtime.clipboardStore.append(
            .text("common legacy text"), sourceAppBundleID: bundleID, sourceAppDisplayName: nil
        )
        _ = try runtime.setCustomLabel(id: record.id, label: "ÉQUIPE")

        XCTAssertEqual(try runtime.historyPage(limit: 16, query: "common app:éditeur").items.map(\.id), [record.id])
        XCTAssertEqual(try runtime.historyPage(limit: 16, query: "common label:équipe").items.map(\.id), [record.id])
    }

    func testCompositeURLWhitespaceMatchesStructuredHistoryAndSelection() throws {
        var expected = Set<RecordID>()
        for whitespace in ["", " ", "\t", "\n", "\u{00A0}", "\u{3000}"] {
            let text = whitespace + "https://example.com/世界" + whitespace
            let record = try runtime.appendTestRecord(.text(text))
            try runtime.searchStore.upsert(id: record.id, text: text)
            expected.insert(record.id)
        }
        XCTAssertEqual(Set(try runtime.historyPage(limit: 16, query: "世界 type:url").items.map(\.id)), expected)
        XCTAssertEqual(Set(try runtime.historyPage(limit: 16, query: "type:url").items.map(\.id)), expected)
        XCTAssertEqual(Set(try runtime.historyRecordIDs(query: "世界 type:url")), expected)
    }

    func testCompositeContinuationReusesImmutableScopeAndRejectsMetadataChanges() throws {
        try seedCommonRecords(40)
        let first = try runtime.historyPage(limit: 16, query: "common type:text")
        let firstToken = try XCTUnwrap(first.nextPageToken)
        let firstScope = try XCTUnwrap(firstToken.searchCursor?.structuredScope)
        let second = try runtime.historyPage(limit: 16, query: "common type:text", pageToken: firstToken)
        let secondToken = try XCTUnwrap(second.nextPageToken)
        XCTAssertTrue(try XCTUnwrap(secondToken.searchCursor?.structuredScope) === firstScope)
        let indexRevision = try runtime.searchStore.indexRevision()
        _ = try runtime.clipboardStore.setCustomLabel(id: first.items[0].id, label: "metadata-only mutation")
        XCTAssertEqual(try runtime.searchStore.indexRevision(), indexRevision)
        XCTAssertThrowsError(try runtime.historyPage(limit: 16, query: "common type:text", pageToken: secondToken)) {
            XCTAssertEqual($0 as? MacClippyHistoryPageError, .searchIndexChanged)
        }
    }

    func testCompositeContinuationRejectsDifferentQuery() throws {
        try seedCommonRecords(20)
        let first = try runtime.historyPage(limit: 16, query: "common type:text")
        let token = try XCTUnwrap(first.nextPageToken)
        XCTAssertThrowsError(try runtime.historyPage(limit: 16, query: "other type:text", pageToken: token)) {
            XCTAssertEqual($0 as? MacClippyHistoryPageError, .searchIndexChanged)
        }
    }

    func testAppContinuationInvalidatesWhenLegacyResolvedMembershipChanges() throws {
        let firstBundle = "com.example.scopefirst"
        let secondBundle = "com.example.scopesecond"
        MacClippySourceAppResolver.testDisplayNames[firstBundle] = "Review app"
        MacClippySourceAppResolver.testDisplayNames[secondBundle] = "Hidden app"
        defer {
            MacClippySourceAppResolver.testDisplayNames.removeValue(forKey: firstBundle)
            MacClippySourceAppResolver.testDisplayNames.removeValue(forKey: secondBundle)
        }
        for _ in 0..<40 {
            let meta = try runtime.clipboardStore.append(.text("common body"), sourceAppBundleID: firstBundle)
            try runtime.searchStore.upsert(id: meta.id, text: "common body")
        }
        let newlyEligible = try runtime.clipboardStore.append(.text("common body"), sourceAppBundleID: secondBundle)
        try runtime.searchStore.upsert(id: newlyEligible.id, text: "common body")
        let first = try runtime.historyPage(limit: 16, query: "common app:review")
        let firstToken = try XCTUnwrap(first.nextPageToken)
        MacClippySourceAppResolver.testDisplayNames[secondBundle] = "Review app"
        XCTAssertThrowsError(try runtime.historyPage(limit: 16, query: "common app:review", pageToken: firstToken)) {
            XCTAssertEqual($0 as? MacClippyHistoryPageError, .searchIndexChanged)
        }
        let restarted = try runtime.historyRecordIDs(query: "common app:review")
        XCTAssertEqual(restarted.count, 41)
        XCTAssertTrue(restarted.contains(newlyEligible.id))
    }

    private func seedCommonRecords(_ count: Int) throws {
        for _ in 0..<count {
            let meta = try runtime.appendTestRecord(.text("common body"))
            try runtime.searchStore.upsert(id: meta.id, text: "common body")
        }
    }
}
