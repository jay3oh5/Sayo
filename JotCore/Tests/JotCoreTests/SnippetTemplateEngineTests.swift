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

final class SnippetTemplateEngineTests: XCTestCase {
    private var store: DictionaryStore!
    private var backup: [DictionaryEntry] = []

    override func setUp() {
        super.setUp()
        store = DictionaryStore()
        backup = store.entries()
        store.save([])
    }

    override func tearDown() {
        store.save(backup)
        super.tearDown()
    }

    func testExpandsAllSupportedVariablesDeterministically() {
        var components = DateComponents()
        components.year = 2026
        components.month = 11
        components.day = 30
        components.hour = 14
        components.minute = 5
        components.timeZone = TimeZone(secondsFromGMT: 0)
        let fixedDate = Calendar(identifier: .gregorian).date(from: components)!

        let context = SnippetTemplateEngine.Context(
            now: fixedDate,
            clipboard: "https://example.com/pr/42",
            appName: "Slack",
            locale: Locale(identifier: "en_US_POSIX"),
            timeZone: TimeZone(secondsFromGMT: 0)!
        )

        let template = "Standup ({{date}} at {{time}} / {{DATETIME}}) in {{app}}:\nLink: {{clipboard}}"
        let expanded = SnippetTemplateEngine.expand(template, context: context)

        XCTAssertTrue(expanded.contains("Nov 30, 2026"))
        XCTAssertTrue(expanded.contains("2:05 PM"))
        XCTAssertTrue(expanded.contains("in Slack:"))
        XCTAssertTrue(expanded.contains("Link: https://example.com/pr/42"))
    }

    func testReplacementEngineExpandsSnippetVariablesWithoutAffectingRegularWords() {
        let context = SnippetTemplateEngine.Context(
            now: Date(timeIntervalSince1970: 0),
            clipboard: "PR-99",
            appName: "Xcode",
            locale: Locale(identifier: "en_US_POSIX"),
            timeZone: TimeZone(secondsFromGMT: 0)!
        )
        let rules = [
            ReplacementEngine.Rule(wrong: "my ticket", right: "Reviewing {{clipboard}} in {{app}}", isSnippet: true),
            ReplacementEngine.Rule(wrong: "cooper netties", right: "Kubernetes", isSnippet: false),
        ]

        let result = ReplacementEngine.apply(
            rules,
            to: "Status: my ticket for cooper netties and literal {{clipboard}}",
            snippetContext: context
        )
        XCTAssertEqual(result, "Status: Reviewing PR-99 in Xcode for Kubernetes and literal {{clipboard}}")
    }

    func testDictionaryStoreUpdatePreservesStarAndPreventsDuplicates() {
        XCTAssertTrue(store.add(term: "Kubernetes", misspelling: "cooper netties", isSnippet: false))
        XCTAssertTrue(store.add(term: "gRPC", misspelling: "gee rpc", isSnippet: false))
        guard let k8s = store.entries().first(where: { $0.term == "Kubernetes" }) else {
            return XCTFail("Expected Kubernetes entry")
        }
        store.toggleStar(id: k8s.id)

        // Duplicate against another entry is rejected
        XCTAssertFalse(store.update(id: k8s.id, term: "gRPC", misspelling: "k8s", isSnippet: false))

        // Valid update succeeds and preserves starred state
        XCTAssertTrue(store.update(id: k8s.id, term: "Kubernetes", misspelling: "kube netties", isSnippet: false))
        let updated = store.entries().first(where: { $0.id == k8s.id })
        XCTAssertEqual(updated?.misspelling, "kube netties")
        XCTAssertEqual(updated?.starred, true)
    }

    func testDictionaryStoreMultiLineSnippetUpdate() {
        XCTAssertTrue(store.add(term: "Line 1", misspelling: "sig", isSnippet: true))
        guard let snippet = store.entries().first(where: { $0.isSnippet == true }) else {
            return XCTFail("Expected snippet entry")
        }
        let multiLine = "Best regards,\nJay\nSent from {{app}} on {{date}}"
        XCTAssertTrue(store.update(id: snippet.id, term: multiLine, misspelling: "my signature", isSnippet: true))
        let updated = store.entries().first(where: { $0.id == snippet.id })
        XCTAssertEqual(updated?.term, multiLine)
        XCTAssertEqual(updated?.misspelling, "my signature")
    }
}
