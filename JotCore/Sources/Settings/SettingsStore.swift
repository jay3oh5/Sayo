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

import CoreAudio
import Foundation

public extension Notification.Name {
    /// Posted after any SettingsStore write and after Keychain API-key writes,
    /// with `object` = the key ("showIdleIndicator", "apiKey", …). Runtime
    /// surfaces that render a setting (pill, status line, hotkey engine) observe
    /// this so toggles take effect the moment they're flipped — never "on the
    /// next unrelated transition". (gateTrips bookkeeping is exempt: nothing
    /// renders it.)
    static let gtSettingDidChange = Notification.Name("com.ammaar.jot.setting-changed")

    /// Posted when the gate auto-disables the opt-in tone pass (3 trips in 24h)
    /// so the app can tell the user instead of silently dropping it. Native smart
    /// transcription is unaffected — the user loses an extra, not their words.
    static let gtSmartFormattingAutoDegraded = Notification.Name("com.ammaar.jot.auto-degraded")
}

/// An entry in Sayo's ordered microphone priority list.
/// Persists last-known name and transport suffix so unplugged devices remain
/// identifiable in place until reconnected or explicitly removed.
public struct MicPriorityEntry: Codable, Equatable, Identifiable, Sendable {
    /// Sentinel UID representing macOS's current system default input device.
    public static let systemDefaultUID = "__system_default__"

    public let uid: String
    public var name: String
    public var transportLabel: String?

    public var id: String { uid }
    public var isSystemDefault: Bool { uid == Self.systemDefaultUID }

    public init(uid: String, name: String, transportLabel: String? = nil) {
        self.uid = uid
        self.name = name
        self.transportLabel = transportLabel
    }

    public init(device: AudioInputDevices.Device) {
        self.uid = device.uid
        self.name = device.name
        self.transportLabel = device.transportLabel
    }

    public static var systemDefault: MicPriorityEntry {
        MicPriorityEntry(uid: systemDefaultUID, name: "System default", transportLabel: nil)
    }

    /// Display label matching the Settings UI: `"System default"` for the
    /// sentinel entry, or `"Name (Transport)"` / `"Name"` for hardware entries.
    public var displayTitle: String {
        if isSystemDefault { return "System default" }
        return AudioInputDevices.Device.formatDisplayName(name: name, transportLabel: transportLabel)
    }
}

/// Outcome of resolving `micPriorityList` against currently available input devices.
public enum ResolvedMicrophone: Equatable, Sendable {
    /// A specific connected device outranked `"System default"` and won.
    case device(MicPriorityEntry)
    /// `"System default"` was reached first (or no higher-priority mic is connected).
    case systemDefault

    /// Persistent CoreAudio UID to switch to, or `nil` when using system default.
    public var targetDeviceUID: String? {
        switch self {
        case .device(let entry): return entry.uid
        case .systemDefault: return nil
        }
    }

    /// The priority entry ID (`uid`) that should display the green `In use` badge.
    public var activeEntryID: String {
        switch self {
        case .device(let entry): return entry.uid
        case .systemDefault: return MicPriorityEntry.systemDefaultUID
        }
    }
}

/// UserDefaults-backed settings (M3 minimal; the Settings UI lands at M7).
/// Endpoint + model IDs are overridable because preview models get renamed.
public struct SettingsStore: Sendable {
    private static let defaults = UserDefaults.standard
    public static let micPriorityListKey = "micPriorityList"

    public init() {}

    private static func set(_ value: Any?, forKey key: String) {
        defaults.set(value, forKey: key)
        NotificationCenter.default.post(name: .gtSettingDidChange, object: key)
    }

    /// Single source of truth for endpoint-override validity — the Settings UI
    /// warning and the effective config MUST use the same predicate, or one of
    /// them lies about which endpoint is in use.
    ///
    /// Security: enforces HTTPS for remote hosts (never sending API keys or
    /// voice recordings in cleartext), allows plain HTTP only for local
    /// loopback proxies, and rejects hostless URLs or embedded credentials.
    public static func usableEndpointURL(_ raw: String?) -> URL? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty,
              let components = URLComponents(string: raw),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(), !host.isEmpty,
              components.user == nil, components.password == nil,
              let url = components.url else {
            return nil
        }
        if scheme == "https" {
            return url
        }
        if scheme == "http" && (host == "localhost" || host == "127.0.0.1" || host == "::1") {
            return url
        }
        return nil
    }

    /// True when an active endpoint override points to a host other than Google's
    /// default Gemini API host — surfaced clearly in Settings so the user knows
    /// where their API key and voice recordings are being sent.
    public var hasCustomEndpointOverride: Bool {
        guard let custom = Self.usableEndpointURL(endpointOverride),
              let customHost = custom.host?.lowercased() else {
            return false
        }
        let defaultHost = GeminiConfig().endpoint.host?.lowercased()
        return customHost != defaultHost
    }

    /// True once the user finished onboarding — a deliberate "I'll add it later"
    /// must not re-trap them in the wizard every launch.
    public var hasCompletedOnboarding: Bool {
        Self.defaults.bool(forKey: "hasCompletedOnboarding")
    }

    public func setHasCompletedOnboarding(_ done: Bool) {
        Self.set(done, forKey: "hasCompletedOnboarding")
    }

    public var geminiConfig: GeminiConfig {
        var config = GeminiConfig(
            transcribeModel: batchTranscriptionModel.rawValue,
            liveTranscribeModel: liveTranscriptionModel.rawValue
        )
        if let url = Self.usableEndpointURL(Self.defaults.string(forKey: "endpointOverride")) {
            config.endpoint = url
        }
        if let model = GeminiClient.sanitizedModelName(Self.defaults.string(forKey: "transcribeModelOverride")) {
            config.transcribeModel = model
        }
        if let model = GeminiClient.sanitizedModelName(Self.defaults.string(forKey: "liveTranscribeModelOverride")) {
            config.liveTranscribeModel = model
        }
        if let model = GeminiClient.sanitizedModelName(Self.defaults.string(forKey: "cleanupModelOverride")) {
            config.cleanupModel = model
        }
        return config
    }

    /// Double-tap the dictation key to lock hands-free. OFF by default: firm taps
    /// routinely exceed the hold threshold, misreading tap-tap as hold→finalize
    /// (dogfood). The timing-free gesture is Space-while-holding.
    public var doubleTapLockEnabled: Bool {
        Self.defaults.object(forKey: "doubleTapLock") as? Bool ?? false
    }

    public func setDoubleTapLock(_ enabled: Bool) {
        Self.set(enabled, forKey: "doubleTapLock")
    }

    /// Show the resting dot at the bottom of the screen when idle. Off = the pill
    /// only appears while dictating.
    public var showIdleIndicator: Bool {
        Self.defaults.object(forKey: "showIdleIndicator") as? Bool ?? true
    }

    public func setShowIdleIndicator(_ show: Bool) {
        Self.set(show, forKey: "showIdleIndicator")
    }

    public var soundsEnabled: Bool {
        Self.defaults.object(forKey: "soundsEnabled") as? Bool ?? true
    }

    public func setSoundsEnabled(_ enabled: Bool) {
        Self.set(enabled, forKey: "soundsEnabled")
    }

    public var hotkeyKey: HotkeyKey {
        (Self.defaults.string(forKey: "hotkeyKey")).flatMap(HotkeyKey.init(rawValue:)) ?? .fn
    }

    // MARK: - Microphone priority list

    /// Legacy single-device preference kept for first-read migration into
    /// `micPriorityList`. Prefer `micPriorityList` and `resolveMicrophone(...)`.
    public var preferredInputDeviceUID: String? {
        Self.defaults.string(forKey: "preferredInputDeviceUID")
    }

    public func setPreferredInputDeviceUID(_ uid: String?) {
        Self.set(uid, forKey: "preferredInputDeviceUID")
    }

    /// Ordered priority list of microphones (always includes `"System default"`).
    /// On first read when empty/absent, automatically migrates any legacy
    /// `preferredInputDeviceUID` to position 1 followed by `"System default"` and
    /// currently connected audio input devices.
    public var micPriorityList: [MicPriorityEntry] {
        if let stored = Self.loadStoredMicPriorityList(), !stored.isEmpty {
            return Self.normalizedPriorityList(stored)
        }
        return micPriorityList(connectedDevices: AudioInputDevices.list())
    }

    /// Reads the persisted priority list, migrating from legacy
    /// `preferredInputDeviceUID` using `connectedDevices` on first read if empty.
    public func micPriorityList(connectedDevices: [AudioInputDevices.Device]) -> [MicPriorityEntry] {
        if let stored = Self.loadStoredMicPriorityList(), !stored.isEmpty {
            return Self.normalizedPriorityList(stored)
        }
        let migrated = Self.buildMigratedPriorityList(
            legacyPreferredUID: Self.defaults.string(forKey: "preferredInputDeviceUID"),
            connectedDevices: connectedDevices
        )
        Self.persistMicPriorityListSilently(migrated)
        return migrated
    }

    /// Replaces and persists the priority list (deduplicating UIDs and guaranteeing
    /// `"System default"` is always present), posting `.gtSettingDidChange`.
    public func setMicPriorityList(_ entries: [MicPriorityEntry]) {
        let normalized = Self.normalizedPriorityList(entries)
        if let data = try? JSONEncoder().encode(normalized) {
            Self.set(data, forKey: Self.micPriorityListKey)
        }
    }

    /// Merges currently connected devices into the priority list without losing
    /// the order of remembered devices: updates name/transport metadata for known
    /// UIDs and appends newly discovered devices to the bottom.
    @discardableResult
    public func mergeConnectedDevices(
        _ connectedDevices: [AudioInputDevices.Device],
        persist: Bool = true
    ) -> [MicPriorityEntry] {
        let current = micPriorityList(connectedDevices: connectedDevices)
        let merged = Self.merging(priorityList: current, with: connectedDevices)
        if persist, merged != current {
            setMicPriorityList(merged)
        }
        return merged
    }

    /// Promotes the given device UID (or `"System default"` when `uid == nil`)
    /// to priority #1, preserving the relative order of all other entries.
    @discardableResult
    public func promoteMicrophoneToTop(
        uid: String?,
        connectedDevices: [AudioInputDevices.Device] = AudioInputDevices.list()
    ) -> [MicPriorityEntry] {
        var list = micPriorityList(connectedDevices: connectedDevices)
        let targetUID = uid ?? MicPriorityEntry.systemDefaultUID
        if let idx = list.firstIndex(where: { $0.uid == targetUID }) {
            let entry = list.remove(at: idx)
            list.insert(entry, at: 0)
        } else if let uid {
            if let connected = connectedDevices.first(where: { $0.uid == uid }) {
                list.insert(MicPriorityEntry(device: connected), at: 0)
            } else {
                list.insert(MicPriorityEntry(uid: uid, name: uid, transportLabel: nil), at: 0)
            }
        } else {
            list.insert(.systemDefault, at: 0)
        }
        setMicPriorityList(list)
        return Self.normalizedPriorityList(list)
    }

    /// Resolves the highest-priority connected microphone against `connectedDevices`.
    /// Returns `.systemDefault` if `"System default"` is reached before any connected
    /// hardware device or if no ranked device is currently connected.
    public func resolveMicrophone(connectedDevices: [AudioInputDevices.Device]) -> ResolvedMicrophone {
        let list = micPriorityList(connectedDevices: connectedDevices)
        return Self.resolveMicrophone(priorityList: list, connectedDevices: connectedDevices)
    }

    /// Fast O(1)-per-entry resolution using CoreAudio UID translation directly
    /// (`AudioInputDevices.id(for:)`) so dictation start and route-change handlers
    /// never have to enumerate all devices. Returns `nil` when `"System default"`
    /// wins (or when no higher-priority device is currently connected).
    public func resolveActiveMicrophoneID(
        lookupID: (String) -> AudioDeviceID? = AudioInputDevices.id(for:)
    ) -> (uid: String, id: AudioDeviceID)? {
        for entry in micPriorityList {
            if entry.isSystemDefault {
                return nil
            }
            if let deviceID = lookupID(entry.uid) {
                return (entry.uid, deviceID)
            }
        }
        return nil
    }

    /// Pure priority resolver: walks `priorityList` in order and returns the first
    /// entry that is currently connected, stopping immediately at `"System default"`.
    public static func resolveMicrophone(
        priorityList: [MicPriorityEntry],
        connectedDevices: [AudioInputDevices.Device]
    ) -> ResolvedMicrophone {
        let connectedByUID = Dictionary(
            connectedDevices.map { ($0.uid, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        for entry in priorityList {
            if entry.isSystemDefault {
                return .systemDefault
            }
            if let live = connectedByUID[entry.uid] {
                return .device(MicPriorityEntry(device: live))
            }
        }
        return .systemDefault
    }

    /// Pure helper that builds an initial migrated priority list from an optional
    /// legacy `preferredInputDeviceUID` and the currently connected devices.
    public static func buildMigratedPriorityList(
        legacyPreferredUID: String?,
        connectedDevices: [AudioInputDevices.Device]
    ) -> [MicPriorityEntry] {
        var result: [MicPriorityEntry] = []
        let trimmedLegacy = legacyPreferredUID?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let legacyUID = trimmedLegacy, !legacyUID.isEmpty, legacyUID != MicPriorityEntry.systemDefaultUID {
            if let connected = connectedDevices.first(where: { $0.uid == legacyUID }) {
                result.append(MicPriorityEntry(device: connected))
            } else {
                result.append(MicPriorityEntry(uid: legacyUID, name: legacyUID, transportLabel: nil))
            }
        }
        result.append(.systemDefault)
        for device in connectedDevices {
            if !result.contains(where: { $0.uid == device.uid }) {
                result.append(MicPriorityEntry(device: device))
            }
        }
        return normalizedPriorityList(result)
    }

    /// Pure helper that refreshes metadata for known devices and appends newly
    /// connected devices without changing the order of existing entries.
    public static func merging(
        priorityList: [MicPriorityEntry],
        with connectedDevices: [AudioInputDevices.Device]
    ) -> [MicPriorityEntry] {
        let connectedByUID = Dictionary(
            connectedDevices.map { ($0.uid, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var merged = normalizedPriorityList(priorityList).map { entry -> MicPriorityEntry in
            guard !entry.isSystemDefault, let live = connectedByUID[entry.uid] else {
                return entry
            }
            return MicPriorityEntry(device: live)
        }
        var seen = Set(merged.map(\.uid))
        for device in connectedDevices where !seen.contains(device.uid) {
            seen.insert(device.uid)
            merged.append(MicPriorityEntry(device: device))
        }
        return normalizedPriorityList(merged)
    }

    /// Deduplicates entries by `uid` and guarantees the `"System default"`
    /// sentinel is always present and canonically titled.
    public static func normalizedPriorityList(_ entries: [MicPriorityEntry]) -> [MicPriorityEntry] {
        var seen = Set<String>()
        var normalized: [MicPriorityEntry] = []
        var hasSystemDefault = false

        for entry in entries {
            guard !entry.uid.isEmpty, !seen.contains(entry.uid) else { continue }
            seen.insert(entry.uid)
            if entry.isSystemDefault {
                hasSystemDefault = true
                normalized.append(.systemDefault)
            } else {
                normalized.append(entry)
            }
        }
        if !hasSystemDefault {
            normalized.append(.systemDefault)
        }
        return normalized
    }

    private static func loadStoredMicPriorityList() -> [MicPriorityEntry]? {
        guard let data = defaults.data(forKey: micPriorityListKey) else { return nil }
        return try? JSONDecoder().decode([MicPriorityEntry].self, from: data)
    }

    private static func persistMicPriorityListSilently(_ entries: [MicPriorityEntry]) {
        if let data = try? JSONEncoder().encode(entries) {
            defaults.set(data, forKey: micPriorityListKey)
        }
    }

    /// Whether to restore the previous macOS input device after dictation ends
    /// if Sayo had temporarily switched to a higher-priority microphone.
    public var restoreMicAfterDictation: Bool {
        Self.defaults.object(forKey: "restoreMicAfterDictation") as? Bool ?? true
    }

    public func setRestoreMicAfterDictation(_ restore: Bool) {
        Self.set(restore, forKey: "restoreMicAfterDictation")
    }

    // MARK: - Formatting policy

    /// How a dictation gets formatted. Two independent flags rather than a
    /// three-valued enum, because all four combinations are meaningful — in
    /// particular (nativeSmart: false, cleanupPass: true) is the exact pipeline
    /// Jot shipped before native smart existed, and that is the configuration you
    /// want reachable if smart mode ever regresses server-side.
    public struct FormattingPolicy: Equatable, Sendable {
        public var nativeSmart: Bool
        public var cleanupPass: Bool

        public init(nativeSmart: Bool, cleanupPass: Bool) {
            self.nativeSmart = nativeSmart
            self.cleanupPass = cleanupPass
        }

        public var mode: GeminiClient.TranscriptionMode { nativeSmart ? .smart : .verbatim }
        /// The gate only has a real reference to compare against when a second
        /// model actually rewrote the text.
        public var runsValidationGate: Bool { cleanupPass }
    }

    public var formattingPolicy: FormattingPolicy {
        FormattingPolicy(
            nativeSmart: Self.defaults.object(forKey: "smartTranscription") as? Bool ?? true,
            cleanupPass: Self.defaults.object(forKey: "smartCleanupPass") as? Bool ?? false
        )
    }

    /// Native `mode: "smart"` — the default transcription path.
    public var smartTranscriptionEnabled: Bool {
        Self.defaults.object(forKey: "smartTranscription") as? Bool ?? true
    }

    public func setSmartTranscription(_ enabled: Bool) {
        Self.set(enabled, forKey: "smartTranscription")
    }

    /// The opt-in second pass through the cleanup model — this is what carries
    /// per-app tone. Off by default: it costs a round trip and sends the
    /// transcript text a second time.
    public var smartCleanupPassEnabled: Bool {
        Self.defaults.object(forKey: "smartCleanupPass") as? Bool ?? false
    }

    public func setSmartCleanupPass(_ enabled: Bool) {
        if enabled {
            // A deliberate re-enable is a clean slate. This moved here with the
            // gate counter: auto-degrade now switches THIS flag off, so leaving
            // the clear on setSmartFormatting would resurrect the bug where one
            // stale trip inside the old 24h window instantly re-degrades.
            Self.defaults.removeObject(forKey: "gateTrips")
        }
        Self.set(enabled, forKey: "smartCleanupPass")
    }

    /// Escape hatch back to the pre-native-smart transport.
    ///
    /// `/v1beta/interactions` is days old. For the cost of one settings row, a
    /// server-side regression in smart mode becomes something a user can switch
    /// off rather than something that needs a hotfix release. Smart formatting is
    /// unavailable on the legacy endpoint (`mode` returns an empty transcript
    /// there), so this necessarily means verbatim + the optional tone pass.
    /// Remove once native smart has a clean dogfood run.
    public var usesLegacyTranscribeEndpoint: Bool {
        Self.defaults.bool(forKey: "legacyTranscribeEndpoint")
    }

    public func setLegacyTranscribeEndpoint(_ enabled: Bool) {
        Self.set(enabled, forKey: "legacyTranscribeEndpoint")
    }

    public func setHotkeyKey(_ key: HotkeyKey) {
        Self.set(key.rawValue, forKey: "hotkeyKey")
    }

    // MARK: - Custom dictation chord & global shortcuts

    public var dictationChord: GlobalShortcut? {
        Self.loadShortcut(forKey: "dictationChord")
    }

    public func setDictationChord(_ shortcut: GlobalShortcut?) {
        Self.saveShortcut(shortcut, forKey: "dictationChord")
    }

    /// Effective dictation trigger: custom modifier+key chord if configured, otherwise bare modifier.
    public var dictationTrigger: DictationTrigger {
        if let chord = dictationChord, chord.isValidChord {
            return .chord(chord)
        }
        return .bareModifier(hotkeyKey)
    }

    public var pasteLastShortcut: GlobalShortcut? {
        Self.loadShortcut(forKey: "pasteLastShortcut")
    }

    public func setPasteLastShortcut(_ shortcut: GlobalShortcut?) {
        Self.saveShortcut(shortcut, forKey: "pasteLastShortcut")
    }

    public var cycleModeShortcut: GlobalShortcut? {
        Self.loadShortcut(forKey: "cycleModeShortcut")
    }

    public func setCycleModeShortcut(_ shortcut: GlobalShortcut?) {
        Self.saveShortcut(shortcut, forKey: "cycleModeShortcut")
    }

    private static func loadShortcut(forKey key: String) -> GlobalShortcut? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(GlobalShortcut.self, from: data)
    }

    private static func saveShortcut(_ shortcut: GlobalShortcut?, forKey key: String) {
        if let shortcut, let data = try? JSONEncoder().encode(shortcut) {
            Self.set(data, forKey: key)
        } else {
            Self.set(nil, forKey: key)
        }
    }

    // MARK: - HUD placement & audio ducking

    public enum PillPlacement: String, CaseIterable, Codable, Sendable {
        case bottomCenter
        case topCenter
        case nearMousePointer

        public var displayName: String {
            switch self {
            case .bottomCenter: return "Bottom center"
            case .topCenter: return "Top center"
            case .nearMousePointer: return "Near mouse pointer"
            }
        }
    }

    public var pillPlacement: PillPlacement {
        (Self.defaults.string(forKey: "pillPlacement")).flatMap(PillPlacement.init(rawValue:)) ?? .bottomCenter
    }

    public func setPillPlacement(_ placement: PillPlacement) {
        Self.set(placement.rawValue, forKey: "pillPlacement")
    }

    /// Opt-in: lower system output volume while dictating and restore on stop/cancel.
    public var duckAudioWhileDictating: Bool {
        Self.defaults.bool(forKey: "duckAudioWhileDictating")
    }

    public func setDuckAudioWhileDictating(_ enabled: Bool) {
        Self.set(enabled, forKey: "duckAudioWhileDictating")
    }

    /// Target output volume scalar (`0.0` = mute, up to `0.8`) while ducking is active.
    public var audioDuckingLevel: Float {
        guard let stored = Self.defaults.object(forKey: "audioDuckingLevel") as? NSNumber else {
            return 0.15
        }
        return min(0.8, max(0.0, stored.floatValue))
    }

    public func setAudioDuckingLevel(_ level: Float) {
        let clamped = min(0.8, max(0.0, level))
        Self.set(clamped, forKey: "audioDuckingLevel")
    }

    /// Active writing mode override (`nil` = Auto, match the frontmost app's tone rule).
    public var activeModeID: String? {
        let value = Self.defaults.string(forKey: "activeModeID")
        if value == nil || value?.isEmpty == true || value == WritingMode.autoID {
            return nil
        }
        return value
    }

    public func setActiveModeID(_ modeID: String?) {
        let normalized = (modeID?.isEmpty == true || modeID == WritingMode.autoID) ? nil : modeID
        Self.set(normalized, forKey: "activeModeID")
    }

    /// Experimental: judge speech RELATIVE to the room instead of against fixed
    /// thresholds that assume a quiet one, and (once probed) let macOS suppress
    /// background voices. Off by default until dogfood data earns the flip.
    ///
    /// One key gates every behaviour in the noise work, so there is exactly one
    /// thing to turn on, one thing to turn off, and one thing to flip when the
    /// numbers are in. The measurements it would act on are recorded either way —
    /// `NoiseFloorEstimator` runs unconditionally.
    public var experimentalNoiseHandling: Bool {
        Self.defaults.bool(forKey: "experimentalNoiseHandling")
    }

    public func setExperimentalNoiseHandling(_ enabled: Bool) {
        Self.set(enabled, forKey: "experimentalNoiseHandling")
    }

    /// Stream audio to the Live API over a WebSocket and show words as they are
    /// spoken, instead of uploading the clip at key-up.
    ///
    /// Experimental and off by default. It is a genuinely different transport
    /// with a genuinely different failure surface — a socket can die mid-sentence
    /// where an upload either succeeds or does not — so it earns its way on by
    /// dogfooding, not by being the new default.
    ///
    /// Turning this on never risks words. The CAF is written exactly as before,
    /// and a live stream that ends any way other than cleanly is discarded in
    /// favour of the batch upload over that file.
    public var liveTranscription: Bool {
        Self.defaults.bool(forKey: "liveTranscription")
    }

    public func setLiveTranscription(_ enabled: Bool) {
        Self.set(enabled, forKey: "liveTranscription")
    }

    /// Live needs the default Google WebSocket host and the interactions-era
    /// transport. If the legacy endpoint hatch or a custom API endpoint override
    /// is configured, live stands down so traffic never silently bypasses the
    /// configured endpoint.
    public var liveTranscriptionActive: Bool {
        liveTranscription && !usesLegacyTranscribeEndpoint && !hasCustomEndpointOverride
    }

    // MARK: - Transcription model selection

    /// Selected built-in batch transcription model (used unless a valid custom
    /// `transcribeModelOverride` is set in Settings → Advanced).
    public var batchTranscriptionModel: BatchTranscriptionModel {
        Self.defaults.string(forKey: "batchTranscriptionModel")
            .flatMap(BatchTranscriptionModel.init(rawValue:)) ?? .default
    }

    public func setBatchTranscriptionModel(_ model: BatchTranscriptionModel) {
        Self.set(model.rawValue, forKey: "batchTranscriptionModel")
    }

    /// Selected built-in live streaming transcription model (used unless a valid
    /// custom `liveTranscribeModelOverride` is set in Settings → Advanced).
    public var liveTranscriptionModel: LiveTranscriptionModel {
        Self.defaults.string(forKey: "liveTranscriptionModel")
            .flatMap(LiveTranscriptionModel.init(rawValue:)) ?? .default
    }

    public func setLiveTranscriptionModel(_ model: LiveTranscriptionModel) {
        Self.set(model.rawValue, forKey: "liveTranscriptionModel")
    }

    // Raw override values for the Settings UI — panes must not duplicate the
    // defaults keys (a rename would silently desync display from effect).
    public var endpointOverride: String? { Self.defaults.string(forKey: "endpointOverride") }
    public var transcribeModelOverride: String? { Self.defaults.string(forKey: "transcribeModelOverride") }
    public var liveTranscribeModelOverride: String? { Self.defaults.string(forKey: "liveTranscribeModelOverride") }
    public var cleanupModelOverride: String? { Self.defaults.string(forKey: "cleanupModelOverride") }

    /// True when a valid, sanitized custom batch model override is actively superseding the preset picker.
    public var hasEffectiveTranscribeModelOverride: Bool {
        GeminiClient.sanitizedModelName(transcribeModelOverride) != nil
    }

    /// True when a valid, sanitized custom live model override is actively superseding the preset picker.
    public var hasEffectiveLiveTranscribeModelOverride: Bool {
        GeminiClient.sanitizedModelName(liveTranscribeModelOverride) != nil
    }

    public func setEndpointOverride(_ raw: String?) {
        Self.set(raw, forKey: "endpointOverride")
    }

    public func setTranscribeModelOverride(_ raw: String?) {
        Self.set(raw, forKey: "transcribeModelOverride")
    }

    public func setLiveTranscribeModelOverride(_ raw: String?) {
        Self.set(raw, forKey: "liveTranscribeModelOverride")
    }

    public func setCleanupModelOverride(_ raw: String?) {
        Self.set(raw, forKey: "cleanupModelOverride")
    }

    /// Opt-in gate for external URL schemes (`sayo://start-hands-free`) that can
    /// start microphone recording without a local keypress. Off by default so an
    /// untrusted webpage or app cannot silently activate the microphone.
    public var allowURLAutomation: Bool {
        Self.defaults.bool(forKey: "allowURLAutomation")
    }

    public func setAllowURLAutomation(_ enabled: Bool) {
        Self.set(enabled, forKey: "allowURLAutomation")
    }

    /// Days to keep audio files (transcripts are kept until deleted). 0 = forever.
    public var audioRetentionDays: Int {
        Self.defaults.object(forKey: "audioRetentionDays") as? Int ?? 7
    }

    public func setAudioRetentionDays(_ days: Int) {
        Self.set(days, forKey: "audioRetentionDays")
    }

    /// Auto-degrade bookkeeping (F11): ≥3 gate trips in 24h ⇒ verbatim by default.
    public func recordGateTrip(now: Date = Date()) -> Int {
        var trips = (Self.defaults.array(forKey: "gateTrips") as? [Date]) ?? []
        trips = trips.filter { now.timeIntervalSince($0) < 86_400 }
        trips.append(now)
        Self.defaults.set(trips, forKey: "gateTrips")
        return trips.count
    }
}
