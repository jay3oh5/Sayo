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
import Foundation

/// A modifier + key combination captured by `EventTapEngine` (e.g., `⌥Space`, `⌃⌥V`).
public struct GlobalShortcut: Codable, Equatable, Hashable, Sendable {
    public static let relevantModifierMask: UInt64 =
        CGEventFlags.maskCommand.rawValue
        | CGEventFlags.maskAlternate.rawValue
        | CGEventFlags.maskControl.rawValue
        | CGEventFlags.maskShift.rawValue

    public var keyCode: Int64
    public var modifiers: UInt64

    public init(keyCode: Int64, modifiers: UInt64) {
        self.keyCode = keyCode
        self.modifiers = modifiers & Self.relevantModifierMask
    }

    public init(keyCode: Int64, flags: CGEventFlags) {
        self.init(keyCode: keyCode, modifiers: flags.rawValue)
    }

    public static func normalizedModifiers(from flags: CGEventFlags) -> UInt64 {
        flags.rawValue & relevantModifierMask
    }

    /// Primary modifiers that do not collide with normal uppercase typing.
    public static let primaryModifierMask: UInt64 =
        CGEventFlags.maskCommand.rawValue
        | CGEventFlags.maskAlternate.rawValue
        | CGEventFlags.maskControl.rawValue

    /// Virtual key codes for F1–F20 where Shift-only combinations are safe.
    public static let functionKeyCodes: Set<Int64> = [
        122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111,
        105, 107, 113, 106, 64, 79, 80, 90
    ]

    /// Requires at least one primary modifier (⌘, ⌥, or ⌃) — or any modifier
    /// with a function key (F1–F20) — so bare typing keys and Shift-uppercase
    /// letters (e.g., `⇧A`, `⇧Space`) cannot be hijacked globally.
    public var isValidChord: Bool {
        if (modifiers & Self.primaryModifierMask) != 0 {
            return true
        }
        return modifiers != 0 && Self.functionKeyCodes.contains(keyCode)
    }

    public func matches(keyCode: Int64, flags: CGEventFlags) -> Bool {
        guard isValidChord, self.keyCode == keyCode else { return false }
        return Self.normalizedModifiers(from: flags) == modifiers
    }

    /// True when all modifiers required by this chord remain physically pressed.
    public func requiredModifiersHeld(in flags: CGEventFlags) -> Bool {
        guard isValidChord else { return false }
        return (Self.normalizedModifiers(from: flags) & modifiers) == modifiers
    }

    public var displayName: String {
        var prefix = ""
        if modifiers & CGEventFlags.maskControl.rawValue != 0 { prefix += "⌃" }
        if modifiers & CGEventFlags.maskAlternate.rawValue != 0 { prefix += "⌥" }
        if modifiers & CGEventFlags.maskShift.rawValue != 0 { prefix += "⇧" }
        if modifiers & CGEventFlags.maskCommand.rawValue != 0 { prefix += "⌘" }
        return prefix + Self.keyName(for: keyCode)
    }

    public static func keyName(for keyCode: Int64) -> String {
        switch keyCode {
        case 0: return "A"
        case 1: return "S"
        case 2: return "D"
        case 3: return "F"
        case 4: return "H"
        case 5: return "G"
        case 6: return "Z"
        case 7: return "X"
        case 8: return "C"
        case 9: return "V"
        case 11: return "B"
        case 12: return "Q"
        case 13: return "W"
        case 14: return "E"
        case 15: return "R"
        case 16: return "Y"
        case 17: return "T"
        case 18: return "1"
        case 19: return "2"
        case 20: return "3"
        case 21: return "4"
        case 22: return "6"
        case 23: return "5"
        case 24: return "="
        case 25: return "9"
        case 26: return "7"
        case 27: return "-"
        case 28: return "8"
        case 29: return "0"
        case 30: return "]"
        case 31: return "O"
        case 32: return "U"
        case 33: return "["
        case 34: return "I"
        case 35: return "P"
        case 36: return "↩"
        case 37: return "L"
        case 38: return "J"
        case 39: return "'"
        case 40: return "K"
        case 41: return ";"
        case 42: return "\\"
        case 43: return ","
        case 44: return "/"
        case 45: return "N"
        case 46: return "M"
        case 47: return "."
        case 48: return "⇥"
        case 49: return "Space"
        case 50: return "`"
        case 51: return "⌫"
        case 53: return "⎋"
        case 64: return "F17"
        case 79: return "F18"
        case 80: return "F19"
        case 90: return "F20"
        case 96: return "F5"
        case 97: return "F6"
        case 98: return "F7"
        case 99: return "F3"
        case 100: return "F8"
        case 101: return "F9"
        case 103: return "F11"
        case 105: return "F13"
        case 106: return "F16"
        case 107: return "F14"
        case 109: return "F10"
        case 111: return "F12"
        case 113: return "F15"
        case 118: return "F4"
        case 120: return "F2"
        case 122: return "F1"
        case 123: return "←"
        case 124: return "→"
        case 125: return "↓"
        case 126: return "↑"
        default: return "Key(\(keyCode))"
        }
    }
}

/// Either a bare modifier (`fn`, Right ⌘/⌥/⌃) or a modifier+key chord (`⌥Space`).
public enum DictationTrigger: Codable, Equatable, Sendable {
    case bareModifier(HotkeyKey)
    case chord(GlobalShortcut)

    public var displayName: String {
        switch self {
        case .bareModifier(let key): return key.displayName
        case .chord(let shortcut): return shortcut.displayName
        }
    }
}

/// Non-dictation global shortcut actions dispatched by `EventTapEngine`.
public enum GlobalShortcutAction: Equatable, Sendable {
    case pasteLast
    case cycleMode
}

/// Warning or error surfaced by the shortcut recorder when a shortcut collides.
public struct ShortcutConflictWarning: Equatable, Sendable {
    public enum Severity: Equatable, Sendable {
        case error
        case warning
    }

    public let severity: Severity
    public let message: String

    public init(severity: Severity, message: String) {
        self.severity = severity
        self.message = message
    }
}

/// Pure validator for duplicate Sayo shortcuts and common macOS reserved/conflicting chords.
public enum SystemShortcutAdvisor {
    public static func evaluate(
        _ candidate: GlobalShortcut,
        existingShortcuts: [(label: String, shortcut: GlobalShortcut)] = []
    ) -> ShortcutConflictWarning? {
        if !candidate.isValidChord {
            return ShortcutConflictWarning(
                severity: .error,
                message: "Include ⌘, ⌥, or ⌃ (Shift alone would interfere with typing)."
            )
        }
        for existing in existingShortcuts where existing.shortcut == candidate {
            return ShortcutConflictWarning(
                severity: .error,
                message: "Already assigned to \(existing.label). Choose a different shortcut."
            )
        }

        let cmd = CGEventFlags.maskCommand.rawValue
        let opt = CGEventFlags.maskAlternate.rawValue
        let ctrl = CGEventFlags.maskControl.rawValue

        if candidate.keyCode == 49 && candidate.modifiers == cmd {
            return ShortcutConflictWarning(
                severity: .warning,
                message: "⌘Space conflicts with Spotlight or input switching on macOS."
            )
        }
        if candidate.keyCode == 49 && candidate.modifiers == opt {
            return ShortcutConflictWarning(
                severity: .warning,
                message: "⌥Space normally types a non-breaking space or triggers launchers. Sayo suppresses it while active."
            )
        }
        if candidate.keyCode == 49 && candidate.modifiers == ctrl {
            return ShortcutConflictWarning(
                severity: .warning,
                message: "⌃Space is commonly reserved by macOS for switching input sources."
            )
        }
        if candidate.keyCode == 48 && candidate.modifiers == cmd {
            return ShortcutConflictWarning(
                severity: .warning,
                message: "⌘⇥ is reserved by macOS for switching applications."
            )
        }
        let standardCommandKeys: Set<Int64> = [4, 6, 7, 8, 9, 12, 13] // H, Z, X, C, V, Q, W
        if candidate.modifiers == cmd && standardCommandKeys.contains(candidate.keyCode) {
            return ShortcutConflictWarning(
                severity: .warning,
                message: "\(candidate.displayName) is a standard macOS shortcut and will override it globally."
            )
        }
        return nil
    }
}

/// Pure, clock-free matcher and keystroke-suppression state machine for custom chords
/// and global action shortcuts inside `EventTapEngine`.
///
/// Guarantees that both `keyDown` (including autorepeats) AND matching `keyUp` events
/// are consumed (`consume = true`) so no stray characters (like a non-breaking space on
/// `⌥Space`) ever leak into the focused application.
public struct ChordSuppressionTracker: Sendable {
    public enum Decision: Equatable, Sendable {
        case passThrough
        case consumeOnly
        case triggerAction(GlobalShortcutAction)
        case dictationChordDown
        case dictationChordUp
    }

    public var dictationChord: GlobalShortcut?
    public var pasteLastShortcut: GlobalShortcut?
    public var cycleModeShortcut: GlobalShortcut?

    /// True while a custom dictation chord is currently held down.
    public private(set) var isDictationChordHeld = false
    /// KeyCodes whose `keyDown` was consumed and whose matching `keyUp` (and autorepeats)
    /// must also be consumed so nothing leaks to the target app.
    public private(set) var suppressedKeyUps: Set<Int64> = []

    public init(
        dictationChord: GlobalShortcut? = nil,
        pasteLastShortcut: GlobalShortcut? = nil,
        cycleModeShortcut: GlobalShortcut? = nil
    ) {
        self.dictationChord = dictationChord
        self.pasteLastShortcut = pasteLastShortcut
        self.cycleModeShortcut = cycleModeShortcut
    }

    public mutating func reset() {
        isDictationChordHeld = false
        suppressedKeyUps.removeAll()
    }

    public mutating func handleKeyDown(
        keyCode: Int64,
        flags: CGEventFlags,
        isAutorepeat: Bool
    ) -> Decision {
        // Swallow autorepeats for any key we already claimed on initial keyDown.
        if isAutorepeat {
            return suppressedKeyUps.contains(keyCode) ? .consumeOnly : .passThrough
        }

        if let chord = dictationChord, chord.matches(keyCode: keyCode, flags: flags) {
            suppressedKeyUps.insert(keyCode)
            if !isDictationChordHeld {
                isDictationChordHeld = true
                return .dictationChordDown
            }
            return .consumeOnly
        }

        if let pasteLast = pasteLastShortcut, pasteLast.matches(keyCode: keyCode, flags: flags) {
            suppressedKeyUps.insert(keyCode)
            return .triggerAction(.pasteLast)
        }

        if let cycleMode = cycleModeShortcut, cycleMode.matches(keyCode: keyCode, flags: flags) {
            suppressedKeyUps.insert(keyCode)
            return .triggerAction(.cycleMode)
        }

        return .passThrough
    }

    public mutating func handleKeyUp(keyCode: Int64) -> Decision {
        let wasSuppressed = suppressedKeyUps.remove(keyCode) != nil
        if isDictationChordHeld, let chord = dictationChord, chord.keyCode == keyCode {
            isDictationChordHeld = false
            return .dictationChordUp
        }
        return wasSuppressed ? .consumeOnly : .passThrough
    }

    /// Handles modifier releases while a dictation chord is physically held.
    /// Keeps the chord's non-modifier keyCode in `suppressedKeyUps` so its subsequent
    /// `keyUp` is still cleanly suppressed after the modifier lifts.
    public mutating func handleFlagsChanged(flags: CGEventFlags) -> Decision {
        guard isDictationChordHeld, let chord = dictationChord else {
            return .passThrough
        }
        if !chord.requiredModifiersHeld(in: flags) {
            isDictationChordHeld = false
            return .dictationChordUp
        }
        return .passThrough
    }
}
