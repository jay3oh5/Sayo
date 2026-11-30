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

final class ModeStoreTests: XCTestCase {
    private var suiteName: String!
    private var store: ModeStore!

    override func setUp() {
        super.setUp()
        suiteName = "com.jay3oh5.sayo.tests.modes.\(UUID().uuidString)"
        store = ModeStore(suiteName: suiteName)
    }

    override func tearDown() {
        UserDefaults.standard.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    func testBuiltInModesAndDefaultAppRulesSeeded() {
        let modes = store.modes()
        XCTAssertTrue(modes.contains(where: { $0.id == WritingMode.emailID }))
        XCTAssertTrue(modes.contains(where: { $0.id == WritingMode.bulletPointsID && $0.allowsTransformativeRewrite }))
        XCTAssertTrue(modes.contains(where: { $0.id == WritingMode.verbatimID && $0.disablesCleanup }))

        let slackMode = store.resolveMode(activeModeID: nil, bundleID: "com.tinyspeck.slackmacgap")
        XCTAssertEqual(slackMode?.id, WritingMode.workChatID)

        let xcodeMode = store.resolveMode(activeModeID: nil, bundleID: "com.apple.dt.Xcode")
        XCTAssertEqual(xcodeMode?.id, WritingMode.codeID)
    }

    func testCustomModeCRUDAndAppRuleCleanup() {
        let created = store.addCustomMode(
            name: "Exec Summary",
            icon: "doc.text.fill",
            instruction: "Summarize into two crisp executive bullets.",
            allowsTransformativeRewrite: true,
            pinned: true
        )
        XCTAssertNotNil(created)
        guard let mode = created else { return }

        store.setAppRule(bundleID: "com.example.Notes", appName: "Notes", modeID: mode.id)
        XCTAssertEqual(store.resolveMode(activeModeID: nil, bundleID: "com.example.Notes")?.id, mode.id)

        // Active override beats per-app rule
        XCTAssertEqual(store.resolveMode(activeModeID: WritingMode.emailID, bundleID: "com.example.Notes")?.id, WritingMode.emailID)

        // Built-in modes cannot be deleted
        XCTAssertFalse(store.deleteMode(id: WritingMode.emailID))

        // Deleting custom mode also removes referencing per-app rules
        XCTAssertTrue(store.deleteMode(id: mode.id))
        XCTAssertNil(store.mode(forID: mode.id))
        XCTAssertNil(store.resolveMode(activeModeID: nil, bundleID: "com.example.Notes"))
    }

    func testCycleModeWrapsAcrossAutoAndPinnedModes() {
        let pinnedIDs = store.modes().filter(\.pinned).map(\.id)
        XCTAssertFalse(pinnedIDs.isEmpty)

        var current: String? = nil
        for expected in pinnedIDs {
            current = store.nextCycleModeID(after: current)
            XCTAssertEqual(current, expected)
        }
        // Wraps back to nil (Auto)
        current = store.nextCycleModeID(after: current)
        XCTAssertNil(current)
    }

    func testPromptAndValidationGateRespectTransformativeModes() {
        let bulletMode = store.mode(forID: WritingMode.bulletPointsID)!
        let prompt = PromptV1.cleanupPrompt(
            raw: "first we fix the crash second we ship the release",
            mode: bulletMode,
            vocabulary: ["CoreAudio"]
        )
        XCTAssertTrue(prompt.contains("Mode instruction (Bullet Points):"))
        XCTAssertTrue(prompt.contains("CoreAudio"))

        // Transformative rewrite allows length/word shifts (e.g., translation/summary)
        let verdict = ValidationGate.validate(
            raw: "hello how are you doing today my friend",
            cleaned: "Hola, ¿cómo estás hoy?",
            allowsTransformativeRewrite: true
        )
        XCTAssertTrue(verdict.accepted)

        // Safety checks still catch AI refusals and empty output even in transformative modes
        XCTAssertFalse(ValidationGate.validate(
            raw: "summarize this note",
            cleaned: "As an AI language model, I cannot do that.",
            allowsTransformativeRewrite: true
        ).accepted)
        XCTAssertFalse(ValidationGate.validate(
            raw: "summarize this note",
            cleaned: "   ",
            allowsTransformativeRewrite: true
        ).accepted)
    }
}
