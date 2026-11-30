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

import Foundation
import XCTest
@testable import JotCore

/// Regression tests covering endpoint hardening, URL automation opt-in,
/// SQLite WAL/SHM quarantine, cached regex replacements, and LiveProtocol
/// turnComplete decoding.
final class AuditFixesTests: XCTestCase {

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: "endpointOverride")
        UserDefaults.standard.removeObject(forKey: "allowURLAutomation")
    }

    // MARK: - Endpoint URL Validation (S2)

    func testUsableEndpointURLRequiresHTTPSForRemoteHosts() {
        XCTAssertNotNil(SettingsStore.usableEndpointURL("https://generativelanguage.googleapis.com"))
        XCTAssertNotNil(SettingsStore.usableEndpointURL("https://proxy.example.com/v1"))
        XCTAssertNil(SettingsStore.usableEndpointURL("http://proxy.example.com/v1"),
                     "cleartext HTTP to remote hosts must be rejected to protect API keys and audio")
        XCTAssertNil(SettingsStore.usableEndpointURL("file:///etc/passwd"))
        XCTAssertNil(SettingsStore.usableEndpointURL("https://"))
        XCTAssertNil(SettingsStore.usableEndpointURL("https://user:pass@proxy.example.com"),
                     "URLs with embedded credentials must be rejected")
        XCTAssertNil(SettingsStore.usableEndpointURL("https://user@proxy.example.com"))
    }

    func testUsableEndpointURLAllowsLoopbackHTTPForLocalTesting() {
        XCTAssertNotNil(SettingsStore.usableEndpointURL("http://localhost:8080"))
        XCTAssertNotNil(SettingsStore.usableEndpointURL("http://127.0.0.1:8080"))
        XCTAssertNotNil(SettingsStore.usableEndpointURL("http://[::1]:8080"))
    }

    func testHasCustomEndpointOverrideDetectsNonDefaultHost() {
        let store = SettingsStore()
        store.setEndpointOverride(nil)
        XCTAssertFalse(store.hasCustomEndpointOverride)

        store.setEndpointOverride("https://generativelanguage.googleapis.com")
        XCTAssertFalse(store.hasCustomEndpointOverride)

        store.setEndpointOverride("https://custom.proxy.internal")
        XCTAssertTrue(store.hasCustomEndpointOverride)

        // Invalid override falls back to default, so custom override is false.
        store.setEndpointOverride("http://insecure.example.com")
        XCTAssertFalse(store.hasCustomEndpointOverride)
    }

    // MARK: - URL Automation Opt-In (S3)

    func testURLAutomationDefaultsOffAndPersists() {
        let store = SettingsStore()
        XCTAssertFalse(store.allowURLAutomation, "URL automation must default off")
        store.setAllowURLAutomation(true)
        XCTAssertTrue(store.allowURLAutomation)
        store.setAllowURLAutomation(false)
        XCTAssertFalse(store.allowURLAutomation)
    }

    // MARK: - SQLite WAL/SHM Sidecar Quarantine (S7)

    func testHistoryStoreQuarantinesCorruptDBWithWALAndSHMSidecars() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sayo-wal-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbURL = dir.appendingPathComponent("history.sqlite")
        let walURL = URL(fileURLWithPath: dbURL.path + "-wal")
        let shmURL = URL(fileURLWithPath: dbURL.path + "-shm")

        // Write garbage to db + stale WAL/SHM sidecars.
        try Data("not-a-valid-sqlite-header".utf8).write(to: dbURL)
        try Data("stale-wal-bytes".utf8).write(to: walURL)
        try Data("stale-shm-bytes".utf8).write(to: shmURL)

        let store = try HistoryStore.openOrRecreate(at: dbURL)
        XCTAssertEqual(store.records(limit: 10).count, 0)

        let contents = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertTrue(contents.contains(where: { $0.contains(".corrupt-") }),
                      "corrupt database should be quarantined rather than silently lost")
    }

    // MARK: - ReplacementEngine Cached Regexes (P10)

    func testReplacementEngineCachedRegexesRemainDeterministic() {
        let rules: [(wrong: String, right: String)] = [
            ("cooper netties", "Kubernetes"),
            ("c++", "C++"),
            ("say oh", "Sayo"),
        ]
        for _ in 0..<20 {
            let output = ReplacementEngine.apply("We deploy cooper netties with say oh.", rules: rules)
            XCTAssertEqual(output, "We deploy Kubernetes with Sayo.")
        }
    }

    // MARK: - LiveProtocol turnComplete Decoding (P2)

    func testLiveProtocolDecodesTurnCompleteCamelAndSnakeCase() throws {
        let camel = try JSONSerialization.data(withJSONObject: ["serverContent": ["turnComplete": true]])
        let snake = try JSONSerialization.data(withJSONObject: ["serverContent": ["turn_complete": true]])
        let notComplete = try JSONSerialization.data(withJSONObject: ["serverContent": ["turnComplete": false]])

        XCTAssertEqual(LiveProtocol.decode(camel), .turnComplete)
        XCTAssertEqual(LiveProtocol.decode(snake), .turnComplete)
        XCTAssertNil(LiveProtocol.decode(notComplete))
    }
}
