// Copyright 2026 Google LLC
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import XCTest
@testable import JotCore

final class HistoryExporterTests: XCTestCase {
    private var tempDir: URL!
    private var store: HistoryStore!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "sayo-history-export-tests-\(UUID().uuidString)", isDirectory: true
        )
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        store = try HistoryStore(databaseURL: tempDir.appendingPathComponent("history.sqlite"))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        try super.tearDownWithError()
    }

    private func makeSession(
        app: String,
        status: SessionMeta.Status,
        cleaned: String?
    ) throws -> (SessionMeta, URL) {
        let id = UUID()
        let folder = tempDir.appendingPathComponent(id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var meta = SessionMeta(id: id, startedAt: Date(timeIntervalSince1970: 1_764_500_000), status: status)
        meta.targetAppName = app
        meta.targetAppBundleID = "com.example.\(app.lowercased())"
        meta.cleanedTranscript = cleaned
        meta.rawTranscript = cleaned
        meta.audioDurationSeconds = 4.2
        meta.write(to: folder)
        store.upsert(meta: meta, folder: folder)
        return (meta, folder)
    }

    func testUpdateTranscriptWritesDiskMetaFirstAndSurvivesReindex() throws {
        let (meta, folder) = try makeSession(app: "Slack", status: .inserted, cleaned: "Original wording.")
        XCTAssertTrue(store.updateTranscript(id: meta.id.uuidString, cleanedTranscript: "Edited wording."))

        let diskMeta = SessionMeta.read(from: folder)
        XCTAssertEqual(diskMeta?.cleanedTranscript, "Edited wording.")

        let records = store.records()
        XCTAssertEqual(records.first?.cleanedTranscript, "Edited wording.")
    }

    func testFiltersByAppNameAndStatus() throws {
        _ = try makeSession(app: "Slack", status: .inserted, cleaned: "Ship it")
        _ = try makeSession(app: "Xcode", status: .inserted, cleaned: "Fix build")
        _ = try makeSession(app: "Slack", status: .failed, cleaned: nil)

        XCTAssertEqual(store.distinctAppNames(), ["Slack", "Xcode"])
        XCTAssertEqual(store.records(appName: "Xcode").count, 1)
        XCTAssertEqual(store.records(statusFilter: .completed).count, 2)
        XCTAssertEqual(store.records(statusFilter: .needsAttention).count, 1)
        XCTAssertEqual(store.records(appName: "Slack", statusFilter: .completed).count, 1)
    }

    func testExportsMarkdownPlainTextAndJSON() throws {
        _ = try makeSession(app: "Mail", status: .inserted, cleaned: "Hello team.")
        let records = store.records()
        let locale = Locale(identifier: "en_US_POSIX")
        let tz = TimeZone(secondsFromGMT: 0)!

        let md = HistoryExporter.export(records, format: .markdown, locale: locale, timeZone: tz)
        XCTAssertTrue(md.contains("### ["))
        XCTAssertTrue(md.contains("— Mail"))
        XCTAssertTrue(md.contains("Hello team."))

        let txt = HistoryExporter.export(records, format: .plainText, locale: locale, timeZone: tz)
        XCTAssertTrue(txt.contains("(Mail)"))
        XCTAssertTrue(txt.contains("Hello team."))

        let json = HistoryExporter.export(records, format: .json, locale: locale, timeZone: tz)
        let data = try XCTUnwrap(json.data(using: .utf8))
        let parsed = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        XCTAssertEqual(parsed.count, 1)
        XCTAssertEqual(parsed.first?["targetAppName"] as? String, "Mail")
        XCTAssertEqual(parsed.first?["transcript"] as? String, "Hello team.")
    }
}
