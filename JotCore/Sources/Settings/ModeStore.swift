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

/// A named formatting profile that steers how Sayo cleans up or formats dictated text.
public struct WritingMode: Codable, Equatable, Identifiable, Sendable {
    public static let autoID = "__auto__"
    public static let emailID = "email"
    public static let workChatID = "workChat"
    public static let personalChatID = "personalChat"
    public static let codeID = "code"
    public static let bulletPointsID = "bulletPoints"
    public static let verbatimID = "verbatim"
    public static let neutralID = "neutral"

    public let id: String
    public var name: String
    public var icon: String
    public var instruction: String
    public var isBuiltIn: Bool
    public var allowsTransformativeRewrite: Bool
    public var pinned: Bool
    public var disablesCleanup: Bool

    public init(
        id: String = UUID().uuidString,
        name: String,
        icon: String = "sparkles",
        instruction: String,
        isBuiltIn: Bool = false,
        allowsTransformativeRewrite: Bool = false,
        pinned: Bool = true,
        disablesCleanup: Bool = false
    ) {
        self.id = id
        self.name = name
        self.icon = icon
        self.instruction = instruction
        self.isBuiltIn = isBuiltIn
        self.allowsTransformativeRewrite = allowsTransformativeRewrite
        self.pinned = pinned
        self.disablesCleanup = disablesCleanup
    }

    /// Canonical built-in modes shipped with Sayo.
    public static let builtInModes: [WritingMode] = [
        WritingMode(
            id: emailID,
            name: "Email",
            icon: "envelope.fill",
            instruction: "Tone: professional email. Complete sentences; keep greetings and sign-offs as spoken.",
            isBuiltIn: true,
            allowsTransformativeRewrite: false,
            pinned: true
        ),
        WritingMode(
            id: workChatID,
            name: "Work Chat",
            icon: "bubble.left.and.bubble.right.fill",
            instruction: "Tone: casual-professional chat message. No trailing period on a single-sentence message.",
            isBuiltIn: true,
            allowsTransformativeRewrite: false,
            pinned: true
        ),
        WritingMode(
            id: personalChatID,
            name: "Personal Chat",
            icon: "message.fill",
            instruction: "Tone: informal message. Keep contractions and slang as spoken. No trailing period.",
            isBuiltIn: true,
            allowsTransformativeRewrite: false,
            pinned: false
        ),
        WritingMode(
            id: codeID,
            name: "Code & Technical",
            icon: "chevron.left.forwardslash.chevron.right",
            instruction: "Technical dictation. Preserve identifiers, file names, and casing conventions like camelCase or snake_case exactly as spoken.",
            isBuiltIn: true,
            allowsTransformativeRewrite: false,
            pinned: true
        ),
        WritingMode(
            id: bulletPointsID,
            name: "Bullet Points",
            icon: "list.bullet",
            instruction: "Format the dictated points as concise Markdown bullet points starting with '- '. Keep the speaker's facts and first-person meaning intact.",
            isBuiltIn: true,
            allowsTransformativeRewrite: true,
            pinned: true
        ),
        WritingMode(
            id: verbatimID,
            name: "Verbatim",
            icon: "quote.opening",
            instruction: "",
            isBuiltIn: true,
            allowsTransformativeRewrite: false,
            pinned: true,
            disablesCleanup: true
        ),
        WritingMode(
            id: neutralID,
            name: "Neutral",
            icon: "text.alignleft",
            instruction: "",
            isBuiltIn: true,
            allowsTransformativeRewrite: false,
            pinned: false
        ),
    ]
}

/// Maps a macOS application bundle identifier to a preferred `WritingMode`.
public struct AppModeRule: Codable, Equatable, Identifiable, Sendable {
    public var bundleID: String
    public var appName: String
    public var modeID: String

    public var id: String { bundleID }

    public init(bundleID: String, appName: String, modeID: String) {
        self.bundleID = bundleID
        self.appName = appName
        self.modeID = modeID
    }

    /// Seeded from Sayo's original authored bundle-ID tone map.
    public static let defaultRules: [AppModeRule] = [
        // Email
        AppModeRule(bundleID: "com.apple.mail", appName: "Mail", modeID: WritingMode.emailID),
        AppModeRule(bundleID: "com.google.Gmail", appName: "Gmail", modeID: WritingMode.emailID),
        AppModeRule(bundleID: "com.readdle.smartemail-Mac", appName: "Spark", modeID: WritingMode.emailID),
        AppModeRule(bundleID: "com.superhuman.electron", appName: "Superhuman", modeID: WritingMode.emailID),
        AppModeRule(bundleID: "com.microsoft.Outlook", appName: "Outlook", modeID: WritingMode.emailID),
        // Work chat
        AppModeRule(bundleID: "com.tinyspeck.slackmacgap", appName: "Slack", modeID: WritingMode.workChatID),
        AppModeRule(bundleID: "com.microsoft.teams2", appName: "Microsoft Teams", modeID: WritingMode.workChatID),
        AppModeRule(bundleID: "com.hnc.Discord", appName: "Discord", modeID: WritingMode.workChatID),
        AppModeRule(bundleID: "ru.keepcoder.Telegram", appName: "Telegram", modeID: WritingMode.workChatID),
        AppModeRule(bundleID: "net.whatsapp.WhatsApp", appName: "WhatsApp", modeID: WritingMode.workChatID),
        AppModeRule(bundleID: "com.facebook.archon", appName: "Messenger", modeID: WritingMode.workChatID),
        // Personal chat
        AppModeRule(bundleID: "com.apple.MobileSMS", appName: "Messages", modeID: WritingMode.personalChatID),
        // Code & Technical
        AppModeRule(bundleID: "com.apple.dt.Xcode", appName: "Xcode", modeID: WritingMode.codeID),
        AppModeRule(bundleID: "com.microsoft.VSCode", appName: "Visual Studio Code", modeID: WritingMode.codeID),
        AppModeRule(bundleID: "com.todesktop.230313mzl4w4u92", appName: "Cursor", modeID: WritingMode.codeID),
        AppModeRule(bundleID: "com.googlecode.iterm2", appName: "iTerm2", modeID: WritingMode.codeID),
        AppModeRule(bundleID: "com.apple.Terminal", appName: "Terminal", modeID: WritingMode.codeID),
        AppModeRule(bundleID: "dev.warp.Warp-Stable", appName: "Warp", modeID: WritingMode.codeID),
        AppModeRule(bundleID: "com.exafunction.windsurf", appName: "Windsurf", modeID: WritingMode.codeID),
        AppModeRule(bundleID: "com.google.android.studio", appName: "Android Studio", modeID: WritingMode.codeID),
        AppModeRule(bundleID: "com.jetbrains.intellij", appName: "IntelliJ IDEA", modeID: WritingMode.codeID),
        AppModeRule(bundleID: "com.anthropic.claudefordesktop", appName: "Claude", modeID: WritingMode.codeID),
    ]
}

/// Persistence and resolution for custom writing modes and editable per-app tone rules.
public struct ModeStore: Sendable {
    public static let modesKey = "writingModes"
    public static let appRulesKey = "appModeRules"

    private let suiteName: String?

    public init(suiteName: String? = nil) {
        self.suiteName = suiteName
    }

    private var defaults: UserDefaults {
        suiteName.flatMap(UserDefaults.init(suiteName:)) ?? .standard
    }

    private func notify(_ key: String) {
        guard suiteName == nil else { return }
        NotificationCenter.default.post(name: .gtSettingDidChange, object: key)
    }

    // MARK: - Modes

    /// Returns all available writing modes, merging any newly added built-in presets
    /// while preserving user edits and custom modes.
    public func modes() -> [WritingMode] {
        guard let data = defaults.data(forKey: Self.modesKey),
              let stored = try? JSONDecoder().decode([WritingMode].self, from: data),
              !stored.isEmpty else {
            return WritingMode.builtInModes
        }
        var result = stored
        let existingIDs = Set(stored.map(\.id))
        for builtIn in WritingMode.builtInModes where !existingIDs.contains(builtIn.id) {
            result.append(builtIn)
        }
        return result
    }

    public func saveModes(_ modes: [WritingMode]) {
        if let data = try? JSONEncoder().encode(modes) {
            defaults.set(data, forKey: Self.modesKey)
            notify(Self.modesKey)
        }
    }

    public func mode(forID id: String) -> WritingMode? {
        modes().first { $0.id == id }
    }

    @discardableResult
    public func addCustomMode(
        name: String,
        icon: String = "sparkles",
        instruction: String,
        allowsTransformativeRewrite: Bool = true,
        pinned: Bool = true
    ) -> WritingMode? {
        let trimmedName = name
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedInstruction = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedIcon = icon.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty, !trimmedInstruction.isEmpty else { return nil }
        let mode = WritingMode(
            id: UUID().uuidString,
            name: String(trimmedName.prefix(40)),
            icon: trimmedIcon.isEmpty ? "sparkles" : trimmedIcon,
            instruction: String(trimmedInstruction.prefix(600)),
            isBuiltIn: false,
            allowsTransformativeRewrite: allowsTransformativeRewrite,
            pinned: pinned,
            disablesCleanup: false
        )
        var current = modes()
        current.append(mode)
        saveModes(current)
        return mode
    }

    @discardableResult
    public func updateMode(_ updated: WritingMode) -> Bool {
        let trimmedName = updated.name
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return false }
        var current = modes()
        guard let idx = current.firstIndex(where: { $0.id == updated.id }) else { return false }
        var clean = updated
        clean.name = String(trimmedName.prefix(40))
        let trimmedIcon = updated.icon.trimmingCharacters(in: .whitespacesAndNewlines)
        clean.icon = trimmedIcon.isEmpty ? "sparkles" : trimmedIcon
        clean.instruction = String(updated.instruction.trimmingCharacters(in: .whitespacesAndNewlines).prefix(600))
        // Built-in status and verbatim cleanup-bypass flag stay canonical.
        clean.isBuiltIn = current[idx].isBuiltIn
        if current[idx].id == WritingMode.verbatimID {
            clean.disablesCleanup = true
        }
        current[idx] = clean
        saveModes(current)
        return true
    }

    @discardableResult
    public func deleteMode(id: String) -> Bool {
        var current = modes()
        guard let idx = current.firstIndex(where: { $0.id == id }), !current[idx].isBuiltIn else {
            return false
        }
        current.remove(at: idx)
        saveModes(current)

        // Clean up any per-app rules referencing the deleted mode.
        let rules = appRules()
        let filteredRules = rules.filter { $0.modeID != id }
        if filteredRules.count != rules.count {
            saveAppRules(filteredRules)
        }
        // Reset active mode override if it pointed to the deleted mode.
        if suiteName == nil, SettingsStore().activeModeID == id {
            SettingsStore().setActiveModeID(nil)
        }
        return true
    }

    public func togglePinned(id: String) {
        var current = modes()
        guard let idx = current.firstIndex(where: { $0.id == id }) else { return }
        current[idx].pinned.toggle()
        saveModes(current)
    }

    // MARK: - Per-app rules

    public func appRules() -> [AppModeRule] {
        guard let data = defaults.data(forKey: Self.appRulesKey),
              let stored = try? JSONDecoder().decode([AppModeRule].self, from: data) else {
            return AppModeRule.defaultRules
        }
        return stored
    }

    public func saveAppRules(_ rules: [AppModeRule]) {
        if let data = try? JSONEncoder().encode(rules) {
            defaults.set(data, forKey: Self.appRulesKey)
            notify(Self.appRulesKey)
        }
    }

    public func setAppRule(bundleID: String, appName: String, modeID: String) {
        let trimmedBundle = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedApp = appName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBundle.isEmpty, modes().contains(where: { $0.id == modeID }) else { return }
        var rules = appRules()
        let resolvedName = trimmedApp.isEmpty ? trimmedBundle : trimmedApp
        if let idx = rules.firstIndex(where: { $0.bundleID.caseInsensitiveCompare(trimmedBundle) == .orderedSame }) {
            rules[idx].appName = resolvedName
            rules[idx].modeID = modeID
        } else {
            rules.insert(AppModeRule(bundleID: trimmedBundle, appName: resolvedName, modeID: modeID), at: 0)
        }
        saveAppRules(rules)
    }

    public func removeAppRule(bundleID: String) {
        let rules = appRules().filter { $0.bundleID.caseInsensitiveCompare(bundleID) != .orderedSame }
        saveAppRules(rules)
    }

    public func resetAppRulesToDefaults() {
        saveAppRules(AppModeRule.defaultRules)
    }

    // MARK: - Resolution & Cycling

    /// Resolves the active `WritingMode` for a dictation.
    /// An explicit `activeModeID` (other than `nil` / `autoID`) always wins;
    /// otherwise per-app rules match `bundleID`. Returns `nil` when no rule matches.
    public func resolveMode(activeModeID: String?, bundleID: String?) -> WritingMode? {
        let allModes = modes()
        if let activeModeID, !activeModeID.isEmpty, activeModeID != WritingMode.autoID {
            return allModes.first { $0.id == activeModeID }
        }
        guard let bundleID, !bundleID.isEmpty else { return nil }
        guard let rule = appRules().first(where: {
            $0.bundleID.caseInsensitiveCompare(bundleID) == .orderedSame
        }) else {
            return nil
        }
        return allModes.first { $0.id == rule.modeID }
    }

    /// Computes the next mode ID in the pinned-mode rotation: `[Auto (nil)] + pinned modes`.
    public func nextCycleModeID(after currentActiveModeID: String?) -> String? {
        let pinnedIDs = modes().filter(\.pinned).map(\.id)
        let cycle: [String?] = [nil] + pinnedIDs.map { Optional($0) }
        guard cycle.count > 1 else { return nil }
        let normalizedCurrent: String? = (currentActiveModeID == WritingMode.autoID) ? nil : currentActiveModeID
        if let idx = cycle.firstIndex(where: { $0 == normalizedCurrent }) {
            return cycle[(idx + 1) % cycle.count]
        }
        return cycle[1]
    }
}
