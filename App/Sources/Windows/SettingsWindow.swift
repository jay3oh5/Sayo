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

import AppKit
import Combine
import CoreAudio
import ServiceManagement
import SwiftUI
import JotCore

/// The one app window — System Settings idiom: icon-tile sidebar, grouped detail.
/// Your data (History, Dictionary) on top; app configuration below.
@MainActor
final class MainWindowController: NSWindowController {
    private let model: MainWindowModel
    private var titleObserver: AnyCancellable?

    init(
        store: HistoryStore?,
        onRetry: @escaping (DictationRecord) -> Void,
        onDeleteAllHistory: @escaping () -> Void
    ) {
        model = MainWindowModel()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 880, height: 580),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.minSize = NSSize(width: 760, height: 480)
        window.title = model.selection.title
        window.titlebarAppearsTransparent = true
        window.center()
        window.setFrameAutosaveName("SayoMainWindow")
        super.init(window: window)
        // System Settings idiom: the titlebar names the selected pane (the app
        // name already anchors the sidebar header).
        titleObserver = model.$selection.sink { [weak window] section in
            window?.title = section.title
        }
        window.contentView = NSHostingView(rootView: MainView(
            model: model,
            store: store,
            onRetry: onRetry,
            onDeleteAllHistory: onDeleteAllHistory
        ))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(section: MainSection) {
        model.selection = section
        showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

enum MainSection: String, CaseIterable, Identifiable {
    case history, dictionary, modes
    case general, dictation, privacy, advanced
    case about
    var id: String { rawValue }

    var title: String {
        switch self {
        case .history: return "History"
        case .dictionary: return "Dictionary"
        case .modes: return "Modes"
        case .general: return "General"
        case .dictation: return "Dictation"
        case .privacy: return "Privacy & Storage"
        case .advanced: return "Advanced"
        case .about: return "About"
        }
    }

    var icon: String {
        switch self {
        case .history: return "clock.arrow.circlepath"
        case .dictionary: return "character.book.closed.fill"
        case .modes: return "slider.horizontal.3"
        case .general: return "gearshape.fill"
        case .dictation: return "waveform"
        case .privacy: return "hand.raised.fill"
        case .advanced: return "wrench.and.screwdriver.fill"
        case .about: return "info.circle.fill"
        }
    }

    var tileColor: Color {
        switch self {
        case .history: return JotUI.Colors.gBlue
        case .dictionary: return Color(nsColor: .systemOrange)
        case .modes: return Color(nsColor: .systemPurple)
        case .general: return Color(nsColor: .systemGray)
        case .dictation: return Color(nsColor: .systemTeal)
        case .privacy: return Color(nsColor: .systemGreen)
        case .advanced: return Color(nsColor: .systemIndigo)
        case .about: return Color(nsColor: .systemPink)
        }
    }

    static let dataSections: [MainSection] = [.history, .dictionary, .modes]
    static let settingsSections: [MainSection] = [.general, .dictation, .privacy, .advanced, .about]
}

@MainActor
final class MainWindowModel: ObservableObject {
    @Published var selection: MainSection = .history
}

private struct MainView: View {
    @ObservedObject var model: MainWindowModel
    let store: HistoryStore?
    let onRetry: (DictationRecord) -> Void
    let onDeleteAllHistory: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            detail
        }
        .frame(minWidth: 760, minHeight: 480)
    }

    private func shortcutKey(for section: MainSection) -> KeyEquivalent? {
        switch section {
        case .history: return "1"
        case .dictionary: return "2"
        case .modes: return "3"
        case .general: return "4"
        case .dictation: return "5"
        case .privacy: return "6"
        case .advanced: return "7"
        case .about: return "8"
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Sayo")
                .font(JotUI.TypeScale.title())
                .padding(.horizontal, 14)
                .padding(.top, 20)
                .padding(.bottom, 12)
            ForEach(MainSection.dataSections) { section in
                SidebarRow(section: section, selected: model.selection == section, shortcut: shortcutKey(for: section)) {
                    model.selection = section
                }
            }
            Text("Settings")
                .font(JotUI.TypeScale.labelSmall())
                .foregroundStyle(.secondary)
                .padding(.horizontal, 14)
                .padding(.top, 16)
                .padding(.bottom, 4)
            ForEach(MainSection.settingsSections) { section in
                SidebarRow(section: section, selected: model.selection == section, shortcut: shortcutKey(for: section)) {
                    model.selection = section
                }
            }
            Spacer()
        }
        .padding(.horizontal, 8)
        .frame(width: 210)
        .background(.thickMaterial)
    }

    @ViewBuilder
    private var detail: some View {
        Group {
            switch model.selection {
            case .history:
                if let store {
                    HistoryPane(store: store, onRetry: onRetry)
                } else {
                    ContentUnavailableView("History unavailable", systemImage: "clock.badge.exclamationmark")
                }
            case .dictionary:
                DictionaryView()
            case .modes:
                ModesView()
            case .general:
                GeneralPane().formStyle(.grouped)
            case .dictation:
                DictationPane().formStyle(.grouped)
            case .privacy:
                PrivacyPane(onDeleteAllHistory: onDeleteAllHistory).formStyle(.grouped)
            case .advanced:
                AdvancedPane().formStyle(.grouped)
            case .about:
                AboutPane()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

private struct SidebarRow: View {
    let section: MainSection
    let selected: Bool
    var shortcut: KeyEquivalent? = nil
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        rowButton
            .modifier(OptionalCommandShortcut(key: shortcut))
    }

    private var rowButton: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: section.icon)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 22, height: 22)
                    .background(RoundedRectangle(cornerRadius: 6).fill(section.tileColor))
                    .accessibilityHidden(true)
                Text(section.title)
                    .font(JotUI.TypeScale.body())
                    .foregroundStyle(selected ? JotUI.Colors.onPrimary : .primary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .contentShape(RoundedRectangle(cornerRadius: JotUI.Radius.small))
            .background(
                RoundedRectangle(cornerRadius: JotUI.Radius.small)
                    .fill(selected ? JotUI.Colors.primary
                          : hovering ? Color.primary.opacity(JotUI.StateLayer.hover)
                          : .clear)
            )
        }
        .buttonStyle(.plain)
        .focusEffectDisabled(false)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct OptionalCommandShortcut: ViewModifier {
    let key: KeyEquivalent?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let key {
            content.keyboardShortcut(key, modifiers: .command)
        } else {
            content
        }
    }
}

// MARK: - General

struct GeneralPane: View {
    private let settings = SettingsStore()

    @State private var hotkey = SettingsStore().hotkeyKey
    @State private var dictationChord = SettingsStore().dictationChord
    @State private var pasteLastShortcut = SettingsStore().pasteLastShortcut
    @State private var cycleModeShortcut = SettingsStore().cycleModeShortcut
    @State private var doubleTapLock = SettingsStore().doubleTapLockEnabled
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled

    var body: some View {
        Form {
            Section {
                Picker("Modifier key", selection: $hotkey) {
                    ForEach(HotkeyKey.allCases, id: \.self) { key in
                        Text(key.displayName).tag(key)
                    }
                }
                .disabled(dictationChord != nil)
                .onChange(of: hotkey) { _, newKey in
                    settings.setHotkeyKey(newKey)
                }

                ShortcutRecorderRow(
                    title: "Custom dictation chord",
                    placeholder: "Use modifier key above",
                    shortcut: $dictationChord,
                    otherShortcuts: {
                        var list: [(label: String, shortcut: GlobalShortcut)] = []
                        if let pasteLastShortcut { list.append((label: "Paste Last Transcript", shortcut: pasteLastShortcut)) }
                        if let cycleModeShortcut { list.append((label: "Cycle Writing Mode", shortcut: cycleModeShortcut)) }
                        return list
                    },
                    onCommit: { newChord in
                        settings.setDictationChord(newChord)
                    }
                )

                Toggle("Double-tap to lock hands-free", isOn: $doubleTapLock)
                    .onChange(of: doubleTapLock) { _, enabled in
                        settings.setDoubleTapLock(enabled)
                    }
            } header: {
                Text("Dictation Key")
            } footer: {
                if dictationChord != nil {
                    Text("Hold your custom chord to talk (Sayo suppresses its keystrokes while active). Clear it to go back to a bare modifier key. Esc cancels.")
                } else {
                    Text("Hold to talk. Tap Space while holding to go hands-free. Esc cancels. Set a custom chord if your external keyboard lacks an fn key.")
                }
            }

            Section {
                ShortcutRecorderRow(
                    title: "Paste Last Transcript",
                    placeholder: "Not set",
                    shortcut: $pasteLastShortcut,
                    otherShortcuts: {
                        var list: [(label: String, shortcut: GlobalShortcut)] = []
                        if let dictationChord { list.append((label: "Custom dictation chord", shortcut: dictationChord)) }
                        if let cycleModeShortcut { list.append((label: "Cycle Writing Mode", shortcut: cycleModeShortcut)) }
                        return list
                    },
                    onCommit: { newShortcut in
                        settings.setPasteLastShortcut(newShortcut)
                    }
                )

                ShortcutRecorderRow(
                    title: "Cycle Writing Mode",
                    placeholder: "Not set",
                    shortcut: $cycleModeShortcut,
                    otherShortcuts: {
                        var list: [(label: String, shortcut: GlobalShortcut)] = []
                        if let dictationChord { list.append((label: "Custom dictation chord", shortcut: dictationChord)) }
                        if let pasteLastShortcut { list.append((label: "Paste Last Transcript", shortcut: pasteLastShortcut)) }
                        return list
                    },
                    onCommit: { newShortcut in
                        settings.setCycleModeShortcut(newShortcut)
                    }
                )
            } header: {
                Text("Global Shortcuts")
            } footer: {
                Text("Work from any app without opening the menu bar. Press Backspace while recording to clear, or Esc to cancel.")
            }

            Section {
                Toggle("Start Sayo at login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, enabled in
                        // The failure-path revert below re-enters onChange with the
                        // inverted value — this guard stops the bounce from calling
                        // into SMAppService a second time.
                        guard enabled != (SMAppService.mainApp.status == .enabled) else { return }
                        do {
                            if enabled {
                                try SMAppService.mainApp.register()
                            } else {
                                try SMAppService.mainApp.unregister()
                            }
                        } catch {
                            Log.ui.error("launch-at-login toggle failed: \(error)")
                            launchAtLogin = SMAppService.mainApp.status == .enabled
                        }
                    }
            }
        }
        // Login-item state lives in macOS, not in our defaults, so it can change
        // with the app running — System Settings › General › Login Items turns it
        // off without telling us. A stale ON toggle is worse than cosmetic here:
        // the onChange guard above compares against the REAL status, so tapping
        // the stale toggle decides nothing changed and silently does nothing.
        // Re-reading on appear also covers reopening the window.
        .onAppear {
            launchAtLogin = SMAppService.mainApp.status == .enabled
            hotkey = settings.hotkeyKey
            dictationChord = settings.dictationChord
            pasteLastShortcut = settings.pasteLastShortcut
            cycleModeShortcut = settings.cycleModeShortcut
            doubleTapLock = settings.doubleTapLockEnabled
        }
        // The other panes guard the same way; these can move under us from
        // the DEBUG jot://set driver.
        .onReceive(NotificationCenter.default.publisher(for: .gtSettingDidChange).receive(on: RunLoop.main)) { note in
            switch note.object as? String {
            case "hotkeyKey": hotkey = settings.hotkeyKey
            case "dictationChord": dictationChord = settings.dictationChord
            case "pasteLastShortcut": pasteLastShortcut = settings.pasteLastShortcut
            case "cycleModeShortcut": cycleModeShortcut = settings.cycleModeShortcut
            case "doubleTapLock": doubleTapLock = settings.doubleTapLockEnabled
            default: break
            }
        }
    }
}

// MARK: - Dictation

struct DictationPane: View {
    private let settings = SettingsStore()
    @State private var sounds = SettingsStore().soundsEnabled
    @State private var smartTranscription = SettingsStore().smartTranscriptionEnabled
    @State private var cleanupPass = SettingsStore().smartCleanupPassEnabled
    @State private var showIdleDot = SettingsStore().showIdleIndicator
    @State private var pillPlacement = SettingsStore().pillPlacement
    @State private var duckAudio = SettingsStore().duckAudioWhileDictating
    @State private var duckingLevel = Double(SettingsStore().audioDuckingLevel)
    @State private var noiseHandling = SettingsStore().experimentalNoiseHandling
    @State private var liveTranscription = SettingsStore().liveTranscription
    @State private var legacyEndpoint = SettingsStore().usesLegacyTranscribeEndpoint
    @State private var hasCustomEndpoint = SettingsStore().hasCustomEndpointOverride
    @State private var batchModel = SettingsStore().batchTranscriptionModel
    @State private var liveModel = SettingsStore().liveTranscriptionModel
    @State private var hasBatchOverride = SettingsStore().hasEffectiveTranscribeModelOverride
    @State private var hasLiveOverride = SettingsStore().hasEffectiveLiveTranscribeModelOverride
    @State private var effectiveBatchModel = SettingsStore().geminiConfig.transcribeModel
    @State private var effectiveLiveModel = SettingsStore().geminiConfig.liveTranscribeModel

    @State private var connectedDevices: [AudioInputDevices.Device] = []
    @State private var micPriorityEntries: [MicPriorityEntry] = []
    @State private var restoreMic: Bool = SettingsStore().restoreMicAfterDictation
    @State private var currentSystemMicName: String? = AudioInputDevices.currentDefaultName()
    @StateObject private var micTest = MicTestController()

    private var connectedUIDs: Set<String> {
        Set(connectedDevices.map(\.uid))
    }

    private var resolvedMicrophone: ResolvedMicrophone {
        SettingsStore.resolveMicrophone(
            priorityList: micPriorityEntries,
            connectedDevices: connectedDevices
        )
    }

    private var activeMicDisplayName: String {
        switch resolvedMicrophone {
        case .device(let entry):
            return entry.displayTitle
        case .systemDefault:
            return currentSystemMicName ?? "System default"
        }
    }

    var body: some View {
        Form {
            Section {
                MicrophonePriorityCard(
                    entries: $micPriorityEntries,
                    connectedUIDs: connectedUIDs,
                    activeEntryID: resolvedMicrophone.activeEntryID,
                    onRefresh: { refreshAudioDevices(mergeNew: true) },
                    onPersistOrder: { updated in
                        settings.setMicPriorityList(updated)
                        micPriorityEntries = settings.micPriorityList(connectedDevices: connectedDevices)
                    }
                )

                TestMicrophoneCard(
                    controller: micTest,
                    activeMicName: activeMicDisplayName
                )

                if resolvedMicrophone != .systemDefault {
                    Toggle("Restore previous microphone after dictating", isOn: $restoreMic)
                        .onChange(of: restoreMic) { _, restore in
                            settings.setRestoreMicAfterDictation(restore)
                        }
                }
            } header: {
                Text("Input")
            }

            Section {
                Toggle("Sounds", isOn: $sounds)
                    .onChange(of: sounds) { _, enabled in settings.setSoundsEnabled(enabled) }
                Toggle("Show resting indicator", isOn: $showIdleDot)
                    .onChange(of: showIdleDot) { _, show in settings.setShowIdleIndicator(show) }
                Picker("Indicator position", selection: $pillPlacement) {
                    ForEach(SettingsStore.PillPlacement.allCases, id: \.self) { placement in
                        Text(placement.displayName).tag(placement)
                    }
                }
                .onChange(of: pillPlacement) { _, placement in
                    settings.setPillPlacement(placement)
                }
            } footer: {
                Text("The resting dot grows into a Dictate button on hover; click it for hands-free. \"Near mouse pointer\" anchors the pill near your mouse pointer (not the text caret), clamped inside the active display.")
            }

            Section {
                Toggle("Lower system volume while dictating", isOn: $duckAudio)
                    .onChange(of: duckAudio) { _, enabled in
                        settings.setDuckAudioWhileDictating(enabled)
                    }
                if duckAudio {
                    HStack(spacing: JotUI.Spacing.s) {
                        Text("Ducked volume")
                            .font(JotUI.TypeScale.body())
                        Slider(value: $duckingLevel, in: 0.0...0.8, step: 0.05)
                            .accessibilityLabel("Ducked volume")
                            .accessibilityValue(duckingLevel <= 0.01 ? "Muted" : "\(Int((duckingLevel * 100).rounded())) percent")
                            .onChange(of: duckingLevel) { _, level in
                                settings.setAudioDuckingLevel(Float(level))
                            }
                        Text(duckingLevel <= 0.01 ? "Mute" : "\(Int((duckingLevel * 100).rounded()))%")
                            .font(JotUI.TypeScale.numeric())
                            .foregroundStyle(.secondary)
                            .frame(width: 44, alignment: .trailing)
                    }
                }
            } header: {
                Text("Background Audio")
            } footer: {
                Text("Lowers or mutes Mac output audio while you speak and restores it immediately on release. Falls back to mute or a safe no-op on fixed-level USB DACs.")
            }

            Section {
                Picker("Batch model", selection: $batchModel) {
                    ForEach(BatchTranscriptionModel.allCases) { model in
                        Text(model.displayName).tag(model)
                    }
                }
                .disabled(hasBatchOverride)
                .onChange(of: batchModel) { _, model in
                    guard model != settings.batchTranscriptionModel else { return }
                    settings.setBatchTranscriptionModel(model)
                }
                if hasBatchOverride {
                    HStack(spacing: JotUI.Spacing.xs) {
                        Text("Custom override active in Advanced: \(effectiveBatchModel)")
                            .font(JotUI.TypeScale.labelSmall())
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Reset") {
                            settings.setTranscribeModelOverride(nil)
                        }
                        .buttonStyle(.link)
                        .font(JotUI.TypeScale.labelSmall())
                    }
                }

                Picker("Live model", selection: $liveModel) {
                    ForEach(LiveTranscriptionModel.allCases) { model in
                        Text(model.displayName).tag(model)
                    }
                }
                .disabled(hasLiveOverride || legacyEndpoint || hasCustomEndpoint)
                .onChange(of: liveModel) { _, model in
                    guard model != settings.liveTranscriptionModel else { return }
                    settings.setLiveTranscriptionModel(model)
                    LiveStats(model: settings.geminiConfig.liveTranscribeModel).clearStreak()
                }
                if hasLiveOverride {
                    HStack(spacing: JotUI.Spacing.xs) {
                        Text("Custom override active in Advanced: \(effectiveLiveModel)")
                            .font(JotUI.TypeScale.labelSmall())
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Reset") {
                            settings.setLiveTranscribeModelOverride(nil)
                        }
                        .buttonStyle(.link)
                        .font(JotUI.TypeScale.labelSmall())
                    }
                }
            } header: {
                Text("Transcription Models")
            } footer: {
                Text("Batch uses \(effectiveBatchModel) for uploads and live fallback. Live streaming uses \(effectiveLiveModel) when enabled below. Pin a custom model ID anytime in Advanced.")
            }

            Section {
                Toggle("Smart transcription", isOn: $smartTranscription)
                    .onChange(of: smartTranscription) { _, enabled in
                        settings.setSmartTranscription(enabled)
                    }
            } footer: {
                Text("Removes filler words and applies self-corrections (\"at 2 — actually 3\") as it transcribes. Off = word for word — unless tone matching below is on, which rewrites either way.")
            }

            Section {
                Toggle("Match tone to the app you're in", isOn: $cleanupPass)
                    .onChange(of: cleanupPass) { _, enabled in
                        guard enabled != settings.smartCleanupPassEnabled else { return }
                        settings.setSmartCleanupPass(enabled)
                    }
                Toggle("Better hearing in loud rooms", isOn: $noiseHandling)
                    .onChange(of: noiseHandling) { _, enabled in
                        settings.setExperimentalNoiseHandling(enabled)
                    }
                Toggle("Live transcription", isOn: $liveTranscription)
                    .onChange(of: liveTranscription) { _, enabled in
                        settings.setLiveTranscription(enabled)
                        // Switching it on is an explicit "try again" — clear the
                        // streak that suppressed it, but keep the history so the
                        // footer still tells the truth about how it has gone.
                        if enabled { LiveStats(model: effectiveLiveModel).clearStreak() }
                    }
                    // The legacy transport and custom API endpoints cannot run
                    // against Google's default Live WebSocket host. Disabling the
                    // control says so instead of leaving it tappable but inert.
                    .disabled(legacyEndpoint || hasCustomEndpoint)
            } header: {
                Text("Experimental")
            } footer: {
                if legacyEndpoint {
                    Text("Live transcription is unavailable while the legacy transcription endpoint is on in Advanced.")
                } else if hasCustomEndpoint {
                    Text("Live transcription is unavailable while a custom API endpoint is set in Advanced.")
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Tone runs a second model over the transcript so email reads like email and chat like chat — it adds about half a second and sends the transcript text once more. Loud rooms judges your voice against the actual room noise instead of a fixed level. Live streams your voice as you speak instead of uploading at the end — if the connection stumbles it quietly falls back to the normal upload, so nothing is ever lost. All off by default.")
                        // Live failing is invisible by design — it just looks like
                        // a slower dictation — so without this the question "is it
                        // actually working?" has no answer.
                        if let summary = LiveStats(model: effectiveLiveModel).summary {
                            Text("\(effectiveLiveModel): \(summary)")
                        }
                    }
                }
            }
        }
        .onAppear {
            AudioInputDevices.startMonitoringDefaultChanges()
            refreshAudioDevices(mergeNew: true)
            restoreMic = settings.restoreMicAfterDictation
            legacyEndpoint = settings.usesLegacyTranscribeEndpoint
            hasCustomEndpoint = settings.hasCustomEndpointOverride
            pillPlacement = settings.pillPlacement
            duckAudio = settings.duckAudioWhileDictating
            duckingLevel = Double(settings.audioDuckingLevel)
            syncModelState()
        }
        .onDisappear {
            micTest.stopAndCleanup()
        }
        .onReceive(NotificationCenter.default.publisher(for: .jotDefaultInputChanged).receive(on: RunLoop.main)) { _ in
            refreshAudioDevices(mergeNew: false)
        }
        .onReceive(NotificationCenter.default.publisher(for: .jotAudioDevicesChanged).receive(on: RunLoop.main)) { _ in
            refreshAudioDevices(mergeNew: true)
        }
        .onReceive(NotificationCenter.default.publisher(for: .gtSettingDidChange).receive(on: RunLoop.main)) { note in
            let changedKey = note.object as? String
            if changedKey == SettingsStore.micPriorityListKey || changedKey == "preferredInputDeviceUID" {
                micPriorityEntries = settings.micPriorityList(connectedDevices: connectedDevices)
            }
            if changedKey == "restoreMicAfterDictation" {
                restoreMic = settings.restoreMicAfterDictation
            }
            if changedKey == "pillPlacement" {
                pillPlacement = settings.pillPlacement
            }
            if changedKey == "duckAudioWhileDictating" {
                duckAudio = settings.duckAudioWhileDictating
            }
            if changedKey == "audioDuckingLevel" {
                duckingLevel = Double(settings.audioDuckingLevel)
            }
            if changedKey == "smartTranscription" {
                smartTranscription = settings.smartTranscriptionEnabled
            }
            if changedKey == "liveTranscription" {
                liveTranscription = settings.liveTranscription
            }
            if changedKey == "legacyTranscribeEndpoint" {
                legacyEndpoint = settings.usesLegacyTranscribeEndpoint
            }
            if changedKey == "endpointOverride" {
                hasCustomEndpoint = settings.hasCustomEndpointOverride
            }
            if changedKey == "batchTranscriptionModel"
                || changedKey == "liveTranscriptionModel"
                || changedKey == "transcribeModelOverride"
                || changedKey == "liveTranscribeModelOverride" {
                syncModelState()
            }
            // Auto-degrade flips this one off after three gate trips, so a stale
            // ON toggle would make the user's next tap a silent no-op.
            if changedKey == "smartCleanupPass" {
                cleanupPass = settings.smartCleanupPassEnabled
            }
            // jot://set drives this headlessly in DEBUG — the pane must not show
            // a stale toggle after the flag moved underneath it.
            if changedKey == "experimentalNoiseHandling" {
                noiseHandling = settings.experimentalNoiseHandling
            }
        }
    }

    private func syncModelState() {
        batchModel = settings.batchTranscriptionModel
        liveModel = settings.liveTranscriptionModel
        hasBatchOverride = settings.hasEffectiveTranscribeModelOverride
        hasLiveOverride = settings.hasEffectiveLiveTranscribeModelOverride
        let config = settings.geminiConfig
        effectiveBatchModel = config.transcribeModel
        effectiveLiveModel = config.liveTranscribeModel
    }

    private func refreshAudioDevices(mergeNew: Bool) {
        let liveDevices = AudioInputDevices.list()
        connectedDevices = liveDevices
        currentSystemMicName = AudioInputDevices.currentDefaultName()
        if mergeNew {
            micPriorityEntries = settings.mergeConnectedDevices(liveDevices, persist: true)
        } else {
            micPriorityEntries = settings.micPriorityList(connectedDevices: liveDevices)
        }
    }
}

// MARK: - Privacy & Storage

struct PrivacyPane: View {
    let onDeleteAllHistory: () -> Void
    private let settings = SettingsStore()
    @State private var retentionDays = SettingsStore().audioRetentionDays
    @State private var confirmingDelete = false

    var body: some View {
        Form {
            Section {
                Picker("Keep audio recordings", selection: $retentionDays) {
                    Text("Never (disables Retry)").tag(-1)
                    Text("24 hours").tag(1)
                    Text("7 days").tag(7)
                    Text("30 days").tag(30)
                    Text("Forever").tag(0)
                }
                .onChange(of: retentionDays) { _, days in
                    settings.setAudioRetentionDays(days)
                    // Off the main thread — the purge walks every recording folder
                    // and would hitch the pane with a large history (the 6h timer
                    // path already detaches).
                    Task.detached(priority: .utility) {
                        RetentionPolicy(audioRetentionDays: days).purgeExpiredAudio()
                    }
                }
            } footer: {
                Text("Transcripts stay in History until you delete them.")
            }

            Section {
                LabeledContent("Audio") { Text("Sent to the Gemini API with your key") }
                LabeledContent("Transcript text") { Text("Only if tone matching or a writing mode is active — otherwise it never leaves") }
                LabeledContent("Dictionary terms") { Text("Sent with the audio, so names are spelled right as you speak") }
                LabeledContent("Everything else") { Text("Never leaves this Mac") }
            } header: {
                Text("What leaves your Mac")
            } footer: {
                Text("No middleman server, no account, no analytics, no screenshots, no keystroke logging. One network host.")
            }

            Section {
                Button("Delete All History…", role: .destructive) {
                    confirmingDelete = true
                }
                .confirmationDialog(
                    "Delete all dictation history? Audio and transcripts will be removed from this Mac.",
                    isPresented: $confirmingDelete
                ) {
                    Button("Delete Everything", role: .destructive) { onDeleteAllHistory() }
                }
            }
        }
    }
}

// MARK: - Advanced

struct AdvancedPane: View {
    private let settings = SettingsStore()
    /// Placeholders derive from the REAL defaults — a hardcoded string went
    /// stale the day the preview model was retired (dogfood).
    private static let defaultConfig = GeminiConfig()
    @State private var apiKey = ""
    @State private var storedKeyExists = KeychainStore.loadAPIKey() != nil
    @State private var keyStatus: KeyStatus = KeychainStore.loadAPIKey() == nil ? .missing : .stored
    @State private var confirmingRemoveKey = false
    @State private var endpoint = SettingsStore().endpointOverride ?? ""
    @State private var transcribeModel = SettingsStore().transcribeModelOverride ?? ""
    @State private var liveTranscribeModel = SettingsStore().liveTranscribeModelOverride ?? ""
    @State private var cleanupModel = SettingsStore().cleanupModelOverride ?? ""
    @State private var batchPresetRaw = SettingsStore().batchTranscriptionModel.rawValue
    @State private var livePresetRaw = SettingsStore().liveTranscriptionModel.rawValue
    @State private var allowURLAutomation = SettingsStore().allowURLAutomation

    enum KeyStatus { case missing, stored, validating, valid, invalid, saveFailed, savedOffline }

    private var hasStoredKey: Bool { storedKeyExists || keyStatus == .stored || keyStatus == .valid || keyStatus == .savedOffline }

    private var endpointLooksBroken: Bool {
        // Same predicate the effective config uses — the warning and reality
        // can never drift apart (SettingsStore.usableEndpointURL).
        let trimmed = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && SettingsStore.usableEndpointURL(trimmed) == nil
    }

    private func modelOverrideLooksInvalid(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && GeminiClient.sanitizedModelName(trimmed) == nil
    }

    private var customEndpointHost: String? {
        let trimmed = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = SettingsStore.usableEndpointURL(trimmed),
              url.host?.lowercased() != Self.defaultConfig.endpoint.host?.lowercased() else {
            return nil
        }
        return url.host
    }

    @State private var legacyEndpoint = SettingsStore().usesLegacyTranscribeEndpoint

    var body: some View {
        Form {
            Section {
                HStack {
                    SecureField("API key", text: $apiKey,
                                prompt: Text(hasStoredKey ? "••••••••  (stored in Keychain)" : "Paste your key"))
                        .font(JotUI.TypeScale.code)
                        .onSubmit { saveAndValidate() }
                    keyStatusBadge
                }
                if keyStatus == .invalid, storedKeyExists {
                    Text("That key didn't work — your saved key is unchanged.")
                        .font(JotUI.TypeScale.labelSmall())
                        .foregroundStyle(JotUI.Colors.error)
                }
                if keyStatus == .saveFailed {
                    Text("The key validated but couldn't be saved to your Keychain — try again.")
                        .font(JotUI.TypeScale.labelSmall())
                        .foregroundStyle(JotUI.Colors.error)
                }
                if keyStatus == .savedOffline {
                    Text("You look offline — key saved; it'll be checked on your first dictation.")
                        .font(JotUI.TypeScale.labelSmall())
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Button("Save & Validate") { saveAndValidate() }
                        .disabled(apiKey.trimmingCharacters(in: .whitespaces).isEmpty)
                    if hasStoredKey {
                        Button("Remove Key…", role: .destructive) {
                            confirmingRemoveKey = true
                        }
                        .confirmationDialog(
                            "Remove your Gemini API key from this Mac's Keychain? Dictation won't work until you add another key.",
                            isPresented: $confirmingRemoveKey
                        ) {
                            Button("Remove Key", role: .destructive) { removeKey() }
                        }
                    }
                    Spacer()
                    Link("Get a key in Google AI Studio", destination: URL(string: "https://aistudio.google.com/apikey")!)
                        .font(JotUI.TypeScale.labelSmall())
                }
            } header: {
                Text("Gemini API key")
            } footer: {
                if let customHost = customEndpointHost {
                    Text("Stored in your Mac's Keychain. With the custom endpoint below active, your API key and audio are sent to \(customHost).")
                } else {
                    Text("Stored in your Mac's Keychain and only ever sent to Google.")
                }
            }

            Section {
                TextField("Endpoint", text: $endpoint,
                          prompt: Text(Self.defaultConfig.endpoint.absoluteString))
                    .font(JotUI.TypeScale.code)
                    .onChange(of: endpoint) { _, value in
                        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                        settings.setEndpointOverride(trimmed.isEmpty ? nil : trimmed)
                    }
                if endpointLooksBroken {
                    Text("Must be an https:// URL (or http://localhost for local testing) without embedded credentials — the default endpoint is being used.")
                        .font(JotUI.TypeScale.labelSmall())
                        .foregroundStyle(JotUI.Colors.error)
                } else if let customHost = customEndpointHost {
                    Label("Custom endpoint active: audio and your API key will be sent to \(customHost) instead of Google.", systemImage: "exclamationmark.triangle.fill")
                        .font(JotUI.TypeScale.labelSmall())
                        .foregroundStyle(JotUI.Colors.error)
                }
                TextField("Batch transcription model", text: $transcribeModel,
                          prompt: Text(batchPresetRaw))
                    .font(JotUI.TypeScale.code)
                    .onChange(of: transcribeModel) { _, value in
                        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                        settings.setTranscribeModelOverride(trimmed.isEmpty ? nil : trimmed)
                    }
                if modelOverrideLooksInvalid(transcribeModel) {
                    Text("Use a bare model ID (e.g. \(BatchTranscriptionModel.default.rawValue)) without spaces or \"models/\" — the selected preset is being used.")
                        .font(JotUI.TypeScale.labelSmall())
                        .foregroundStyle(JotUI.Colors.error)
                }
                TextField("Live transcription model", text: $liveTranscribeModel,
                          prompt: Text(livePresetRaw))
                    .font(JotUI.TypeScale.code)
                    .onChange(of: liveTranscribeModel) { _, value in
                        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                        settings.setLiveTranscribeModelOverride(trimmed.isEmpty ? nil : trimmed)
                        LiveStats(model: settings.geminiConfig.liveTranscribeModel).clearStreak()
                    }
                if modelOverrideLooksInvalid(liveTranscribeModel) {
                    Text("Use a bare model ID (e.g. \(LiveTranscriptionModel.default.rawValue)) without spaces or \"models/\" — the selected preset is being used.")
                        .font(JotUI.TypeScale.labelSmall())
                        .foregroundStyle(JotUI.Colors.error)
                }
                TextField("Formatting model", text: $cleanupModel,
                          prompt: Text(Self.defaultConfig.cleanupModel))
                    .font(JotUI.TypeScale.code)
                    .onChange(of: cleanupModel) { _, value in
                        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                        settings.setCleanupModelOverride(trimmed.isEmpty ? nil : trimmed)
                    }
                if modelOverrideLooksInvalid(cleanupModel) {
                    Text("Use a bare model ID (e.g. \(Self.defaultConfig.cleanupModel)) without spaces or \"models/\" — the default is being used.")
                        .font(JotUI.TypeScale.labelSmall())
                        .foregroundStyle(JotUI.Colors.error)
                }
            } header: {
                Text("Model overrides")
            } footer: {
                Text("Leave blank to use the models selected in Dictation (or defaults). Preview models get renamed — override here with a bare model ID if a model 404s. Every edit saves as you type.")
            }

            Section {
                Toggle("Use the previous transcription endpoint", isOn: $legacyEndpoint)
                    .onChange(of: legacyEndpoint) { _, enabled in
                        settings.setLegacyTranscribeEndpoint(enabled)
                    }
            } footer: {
                Text("Sayo transcribes through Gemini's newer interactions endpoint, which is what makes Smart transcription possible. If it starts misbehaving, this switches back to the older one — transcription still works, but it will be word-for-word and Smart transcription will have no effect.")
            }

            Section {
                Toggle("Allow URL scheme automation", isOn: $allowURLAutomation)
                    .onChange(of: allowURLAutomation) { _, enabled in
                        settings.setAllowURLAutomation(enabled)
                    }
            } header: {
                Text("Automation")
            } footer: {
                Text("Lets tools like Raycast or Shortcuts control dictation and switch writing modes via sayo://start-hands-free, sayo://stop, and sayo://mode/<name>. Off by default so websites or links cannot activate your microphone or change modes unexpectedly.")
            }
        }
        .onAppear {
            storedKeyExists = KeychainStore.loadAPIKey() != nil
            if keyStatus == .missing || keyStatus == .stored {
                keyStatus = storedKeyExists ? .stored : .missing
            }
            allowURLAutomation = settings.allowURLAutomation
            legacyEndpoint = settings.usesLegacyTranscribeEndpoint
            endpoint = settings.endpointOverride ?? ""
            transcribeModel = settings.transcribeModelOverride ?? ""
            liveTranscribeModel = settings.liveTranscribeModelOverride ?? ""
            cleanupModel = settings.cleanupModelOverride ?? ""
            batchPresetRaw = settings.batchTranscriptionModel.rawValue
            livePresetRaw = settings.liveTranscriptionModel.rawValue
        }
        // Key saved elsewhere (onboarding, dev-file migration) while this pane is
        // open: refresh the badge — but never clobber in-flight feedback.
        .onReceive(NotificationCenter.default.publisher(for: .gtSettingDidChange).receive(on: RunLoop.main)) { note in
            let changedKey = note.object as? String
            if changedKey == "apiKey" {
                storedKeyExists = KeychainStore.loadAPIKey() != nil
                if keyStatus == .missing || keyStatus == .stored {
                    keyStatus = storedKeyExists ? .stored : .missing
                }
            } else if changedKey == "allowURLAutomation" {
                allowURLAutomation = settings.allowURLAutomation
            } else if changedKey == "legacyTranscribeEndpoint" {
                legacyEndpoint = settings.usesLegacyTranscribeEndpoint
            } else if changedKey == "endpointOverride" {
                let latest = settings.endpointOverride ?? ""
                if endpoint != latest { endpoint = latest }
            } else if changedKey == "transcribeModelOverride" {
                let latest = settings.transcribeModelOverride ?? ""
                if transcribeModel != latest { transcribeModel = latest }
            } else if changedKey == "liveTranscribeModelOverride" {
                let latest = settings.liveTranscribeModelOverride ?? ""
                if liveTranscribeModel != latest { liveTranscribeModel = latest }
            } else if changedKey == "cleanupModelOverride" {
                let latest = settings.cleanupModelOverride ?? ""
                if cleanupModel != latest { cleanupModel = latest }
            } else if changedKey == "batchTranscriptionModel" {
                batchPresetRaw = settings.batchTranscriptionModel.rawValue
            } else if changedKey == "liveTranscriptionModel" {
                livePresetRaw = settings.liveTranscriptionModel.rawValue
            }
        }
    }

    @ViewBuilder
    private var keyStatusBadge: some View {
        switch keyStatus {
        case .missing:
            Image(systemName: "key.slash").foregroundStyle(.secondary)
                .help("API key is missing")
                .accessibilityLabel("API key is missing")
        case .stored, .savedOffline:
            Image(systemName: "checkmark.circle").foregroundStyle(.secondary)
                .help("API key is stored")
                .accessibilityLabel("API key is stored")
        case .validating:
            ProgressView().controlSize(.small)
                .help("Validating API key")
                .accessibilityLabel("Validating API key")
        case .valid:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(JotUI.Colors.success)
                .help("API key is valid")
                .accessibilityLabel("API key is valid")
        case .invalid, .saveFailed:
            Image(systemName: "xmark.circle.fill").foregroundStyle(JotUI.Colors.error)
                .help("API key is invalid or failed to save")
                .accessibilityLabel("API key is invalid or failed to save")
        }
    }

    private func saveAndValidate() {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        keyStatus = .validating
        Task {
            let client = GeminiClient(apiKey: { key })
            let check = await client.validateKey(endpoint: settings.geminiConfig.endpoint)
            // Same rule as onboarding: a key the server REJECTED never gets
            // saved, but a check we simply could not perform must not wall the
            // user out. The distinction now comes from the response itself
            // instead of a reachability probe that false-negatives.
            switch check {
            case .valid, .unreachable:
                if KeychainStore.saveAPIKey(key) {
                    apiKey = ""
                    storedKeyExists = true
                    keyStatus = check == .valid ? .valid : .savedOffline
                } else {
                    // A green check over a lost key is the worst possible lie.
                    keyStatus = .saveFailed
                }
            case .rejected:
                keyStatus = .invalid
            }
        }
    }

    private func removeKey() {
        KeychainStore.deleteAPIKey(notify: true)
        apiKey = ""
        storedKeyExists = false
        keyStatus = .missing
    }
}

// MARK: - About

/// Who made this, what version it is, and where to go next. Deliberately a
/// plain page rather than a Form: it is a colophon, not settings.
struct AboutPane: View {
    /// Read from the bundle directly: NSApp.applicationIconImage is set at
    /// launch but the standard About panel ignores it for an LSUIElement app,
    /// which is exactly why this pane exists.
    static let appIcon: NSImage? = (Bundle.main.url(forResource: "Sayo", withExtension: "icns")
        ?? Bundle.main.url(forResource: "Jot", withExtension: "icns"))
        .flatMap(NSImage.init(contentsOf:))

    private var version: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        return "Version \(short) (\(Bundle.main.buildNumber))"
    }

    var body: some View {
        VStack(spacing: JotUI.Spacing.m) {
            Spacer()
            if let icon = AboutPane.appIcon {
                Image(nsImage: icon)
                    .resizable()
                    .frame(width: 96, height: 96)
                    .accessibilityHidden(true)
            }
            VStack(spacing: 4) {
                Text("Sayo")
                    .font(JotUI.TypeScale.display())
                    .foregroundStyle(JotUI.Colors.onSurface)
                Text(version)
                    .font(JotUI.TypeScale.body())
                    .foregroundStyle(JotUI.Colors.onSurfaceVariant)
            }
            VStack(spacing: 4) {
                HStack(spacing: 4) {
                    Text("Maintained by")
                        .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                    Link("Jay", destination: SayoLinks.author)
                }
                .font(JotUI.TypeScale.body())

                HStack(spacing: 4) {
                    Text("Forked from Jot by")
                        .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                    Link("Ammaar Reshi", destination: SayoLinks.originalAuthor)
                }
                .font(JotUI.TypeScale.labelSmall())
            }

            HStack(spacing: JotUI.Spacing.m) {
                Link("Source", destination: SayoLinks.repository)
                Link("Original Project", destination: SayoLinks.originalRepository)
                Link("Privacy", destination: SayoLinks.privacy)
                Link("Report a bug", destination: SayoLinks.issues)
            }
            .font(JotUI.TypeScale.body())

            Text("Open source under the Apache License 2.0.\nThis is a community-maintained fork and not an officially supported Google product.")
                .font(JotUI.TypeScale.labelSmall())
                .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                .multilineTextAlignment(.center)
                .padding(.top, JotUI.Spacing.xs)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
