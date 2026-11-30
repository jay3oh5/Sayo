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

import CoreGraphics
import XCTest
@testable import JotCore

final class GlobalShortcutTests: XCTestCase {
    func testDisplayNameFormatting() {
        let optSpace = GlobalShortcut(keyCode: 49, flags: .maskAlternate)
        XCTAssertEqual(optSpace.displayName, "⌥Space")

        let ctrlOptV = GlobalShortcut(keyCode: 9, flags: [.maskControl, .maskAlternate])
        XCTAssertEqual(ctrlOptV.displayName, "⌃⌥V")

        let cmdShiftM = GlobalShortcut(keyCode: 46, flags: [.maskCommand, .maskShift])
        XCTAssertEqual(cmdShiftM.displayName, "⇧⌘M")
    }

    func testModifierNormalizationIgnoresNonStandardFlags() {
        let shortcut = GlobalShortcut(keyCode: 49, flags: .maskAlternate)
        let noisyFlags: CGEventFlags = [.maskAlternate, .maskAlphaShift, .maskNumericPad]
        XCTAssertTrue(shortcut.matches(keyCode: 49, flags: noisyFlags))
        XCTAssertFalse(shortcut.matches(keyCode: 49, flags: [.maskAlternate, .maskCommand]))
    }

    func testSystemShortcutAdvisorWarnsOnReservedAndBlocksDuplicates() {
        let cmdSpace = GlobalShortcut(keyCode: 49, flags: .maskCommand)
        let cmdSpaceWarning = SystemShortcutAdvisor.evaluate(cmdSpace)
        XCTAssertEqual(cmdSpaceWarning?.severity, .warning)
        XCTAssertTrue(cmdSpaceWarning?.message.contains("Spotlight") == true)

        let optSpace = GlobalShortcut(keyCode: 49, flags: .maskAlternate)
        let optSpaceWarning = SystemShortcutAdvisor.evaluate(optSpace)
        XCTAssertEqual(optSpaceWarning?.severity, .warning)
        XCTAssertTrue(optSpaceWarning?.message.contains("non-breaking space") == true)

        let bareKey = GlobalShortcut(keyCode: 49, modifiers: 0)
        XCTAssertEqual(SystemShortcutAdvisor.evaluate(bareKey)?.severity, .error)

        let ctrlOptV = GlobalShortcut(keyCode: 9, flags: [.maskControl, .maskAlternate])
        XCTAssertNil(SystemShortcutAdvisor.evaluate(ctrlOptV))

        let duplicate = SystemShortcutAdvisor.evaluate(
            ctrlOptV,
            existingShortcuts: [(label: "Paste Last Transcript", shortcut: ctrlOptV)]
        )
        XCTAssertEqual(duplicate?.severity, .error)
        XCTAssertTrue(duplicate?.message.contains("Paste Last Transcript") == true)
    }

    func testChordSuppressionConsumesKeyDownAutorepeatAndKeyUp() {
        let optSpace = GlobalShortcut(keyCode: 49, flags: .maskAlternate)
        var tracker = ChordSuppressionTracker(dictationChord: optSpace)

        // Initial keyDown triggers dictation and must be consumed
        XCTAssertEqual(
            tracker.handleKeyDown(keyCode: 49, flags: .maskAlternate, isAutorepeat: false),
            .dictationChordDown
        )
        XCTAssertTrue(tracker.isDictationChordHeld)

        // Autorepeat while holding ⌥Space must be consumed without re-triggering
        XCTAssertEqual(
            tracker.handleKeyDown(keyCode: 49, flags: .maskAlternate, isAutorepeat: true),
            .consumeOnly
        )

        // Releasing Space consumes keyUp and ends dictation
        XCTAssertEqual(tracker.handleKeyUp(keyCode: 49), .dictationChordUp)
        XCTAssertFalse(tracker.isDictationChordHeld)

        // Subsequent unrelated keyUp passes through
        XCTAssertEqual(tracker.handleKeyUp(keyCode: 49), .passThrough)
    }

    func testChordSuppressionStillConsumesTrailingKeyUpWhenModifierReleasesFirst() {
        let optSpace = GlobalShortcut(keyCode: 49, flags: .maskAlternate)
        var tracker = ChordSuppressionTracker(dictationChord: optSpace)

        XCTAssertEqual(
            tracker.handleKeyDown(keyCode: 49, flags: .maskAlternate, isAutorepeat: false),
            .dictationChordDown
        )

        // User lifts Option before Space: dictation finalizes on flagsChanged
        XCTAssertEqual(tracker.handleFlagsChanged(flags: []), .dictationChordUp)
        XCTAssertFalse(tracker.isDictationChordHeld)

        // Trailing Space keyUp must STILL be consumed so nothing leaks to the app
        XCTAssertEqual(tracker.handleKeyUp(keyCode: 49), .consumeOnly)
        XCTAssertEqual(tracker.handleKeyUp(keyCode: 49), .passThrough)
    }

    func testGlobalActionShortcutConsumesKeyDownAutorepeatAndKeyUp() {
        let pasteShortcut = GlobalShortcut(keyCode: 9, flags: [.maskControl, .maskAlternate])
        let cycleShortcut = GlobalShortcut(keyCode: 46, flags: [.maskControl, .maskAlternate])
        var tracker = ChordSuppressionTracker(
            pasteLastShortcut: pasteShortcut,
            cycleModeShortcut: cycleShortcut
        )

        XCTAssertEqual(
            tracker.handleKeyDown(keyCode: 9, flags: [.maskControl, .maskAlternate], isAutorepeat: false),
            .triggerAction(.pasteLast)
        )
        XCTAssertEqual(
            tracker.handleKeyDown(keyCode: 9, flags: [.maskControl, .maskAlternate], isAutorepeat: true),
            .consumeOnly
        )
        XCTAssertEqual(tracker.handleKeyUp(keyCode: 9), .consumeOnly)

        XCTAssertEqual(
            tracker.handleKeyDown(keyCode: 46, flags: [.maskControl, .maskAlternate], isAutorepeat: false),
            .triggerAction(.cycleMode)
        )
        XCTAssertEqual(tracker.handleKeyUp(keyCode: 46), .consumeOnly)
    }
}
