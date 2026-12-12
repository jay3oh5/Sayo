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
import ApplicationServices
import AVFoundation
import Combine
import JotCore

/// App-side glue: EventTapEngine → DictationCoordinator → pill HUD + earcons +
/// status item. All HUD timing lives here (experience spec is canonical).
@MainActor
final class DictationController {
    let coordinator: DictationCoordinator
    /// Idle-time capture-graph prewarming — the key press pays only start().
    private let warmEngines = WarmEnginePool()
    private let engine = EventTapEngine(key: .fn)
    private let hud = PillHUDController()
    private let earcons = EarconPlayer()
    private let audioDucker = AudioOutputDucker()
    private let insertionCoordinator = InsertionCoordinator()
    private let transcriptionService: GeminiTranscriptionService
    private let historyStore: HistoryStore?
    private var recoveryScanner: RecoveryScanner?
    private var retryQueue: RetryQueue?
    private var mainWindow: MainWindowController?
    private var onboardingWindow: OnboardingWindowController?
    private var cancellables: Set<AnyCancellable> = []

    private var previousState: DictationState = .idle
    private var sessionStartedAt: Date?
    private var elapsedTimer: Timer?
    private var slowTimer: Timer?
    private var retentionTimer: Timer?
    private var dismissTask: Task<Void, Never>?
    private var duckTask: Task<Void, Never>?
    private var accessibilityPollTimer: Timer?
    private var didPromptAccessibilityThisSession = false
    private var previousSystemDeviceUID: String?
    private var notificationTokens: [NSObjectProtocol] = []
    private var workspaceTokens: [NSObjectProtocol] = []
    private var micReassertTimestamps: [Date] = []
    private var suppressReassertUntil: Date = .distantPast
    private var pendingHandsFreeEarcon = false

    var onStatusChange: ((String) -> Void)?
    var onStatusItemState: ((StatusItemController.VisualState) -> Void)?

    var isRecording: Bool {
        switch coordinator.state {
        case .warming, .recording: return true
        default: return false
        }
    }

    var canPasteLast: Bool {
        lastTranscriptForPaste() != nil
    }

    @MainActor
    private final class LatestContextBox {
        var current = DictationContext()
    }

    /// Builds a live session, or nil — which is the normal answer, since live is
    /// experimental and off by default.
    ///
    /// It lives here rather than in JotCore because it is the one place that
    /// needs both the Keychain and the Dictionary, and the coordinator should
    /// know about neither.
    @MainActor
    private static func makeLiveSession(
        transcriptionService: GeminiTranscriptionService,
        context: DictationContext
    ) -> LiveTranscribing? {
        let settings = SettingsStore()
        guard settings.liveTranscriptionActive else { return nil }
        let config = settings.geminiConfig
        let liveModel = config.liveTranscribeModel
        // A live path that is reliably broken is worse than one that is off: every
        // attempt costs a handshake and then the full upload anyway, so the user
        // pays latency on every dictation for a feature that never delivers. Stop
        // trying after a run of failures; a single success clears the streak, so a
        // bad hotel wifi heals itself without anyone touching a setting.
        let stats = LiveStats(model: liveModel)
        if stats.shouldStopTrying {
            Log.transcription.info(
                "live disabled for now for \(liveModel, privacy: .public) after \(stats.consecutiveFailures) consecutive failures — uploading instead"
            )
            return nil
        }
        guard let key = KeychainStore.loadAPIKey(), !key.isEmpty else { return nil }
        let dictionary = DictionaryStore()
        let resolvedMode = ModeStore().resolveMode(
            activeModeID: settings.activeModeID,
            bundleID: context.targetAppBundleID
        )
        let smart = (resolvedMode?.disablesCleanup == true) ? false : settings.smartTranscriptionEnabled
        let session = LiveTranscriptionSession(
            transport: WebSocketTransport(apiKey: { key }),
            setup: LiveSetup(
                model: liveModel,
                smart: smart,
                // The same sanitized terms the batch path biases with, so switching
                // transports never changes spelling bias or injects raw newlines.
                customVocabulary: dictionary.sanitizedVocabulary()
            )
        )
        let modeTag = smart
            ? GeminiClient.TranscriptionMode.smart.rawValue
            : GeminiClient.TranscriptionMode.verbatim.rawValue
        let baseModelID = "\(liveModel)/\(modeTag)"
        return LiveTranscriber(
            session: session,
            modelID: baseModelID,
            replacementRules: { DictionaryStore().replacementRules() },
            snippetContextProvider: { SnippetTemplateEngine.Context.live(appName: context.targetAppName) },
            postProcess: { raw in
                await transcriptionService.postProcessLiveTranscript(
                    raw: raw,
                    context: context,
                    baseModelID: baseModelID
                )
            },
            stats: stats
        )
    }

    init() {
        KeychainStore.migrateDevKeyFileIfPresent()
        let client = GeminiClient(apiKey: { KeychainStore.loadAPIKey() })
        let service = GeminiTranscriptionService(client: client)
        transcriptionService = service
        historyStore = try? HistoryStore.standard()
        let contextBox = LatestContextBox()
        let sharedInserter = insertionCoordinator
        coordinator = DictationCoordinator(
            audioFactory: { [warmEngines] in warmEngines.take() },
            transcription: service,
            insertion: sharedInserter,
            contextProvider: {
                let app = NSWorkspace.shared.frontmostApplication
                // Wake Electron/Chromium a11y NOW, while the user is still
                // speaking — doing it after the transcript exists put a
                // cross-process stall between their words and seeing them.
                AccessibilityWaker.wakeIfNeeded(
                    bundleID: app?.bundleIdentifier, pid: app?.processIdentifier
                )
                let context = DictationContext(
                    targetAppBundleID: app?.bundleIdentifier,
                    targetAppName: app?.localizedName,
                    targetPID: app?.processIdentifier
                )
                contextBox.current = context
                return context
            },
            makeLiveSession: {
                Self.makeLiveSession(transcriptionService: service, context: contextBox.current)
            }
        )
    }

    deinit {
        accessibilityPollTimer?.invalidate()
        elapsedTimer?.invalidate()
        slowTimer?.invalidate()
        retentionTimer?.invalidate()
        dismissTask?.cancel()
        duckTask?.cancel()
        correctionDeferral?.cancel()
        correctionClearWorkItem?.cancel()
        for token in notificationTokens {
            NotificationCenter.default.removeObserver(token)
        }
        for token in workspaceTokens {
            NSWorkspace.shared.notificationCenter.removeObserver(token)
        }
        audioDucker.restore()
        if let previousUID = previousSystemDeviceUID {
            if SettingsStore().restoreMicAfterDictation {
                AudioInputDevices.setDefault(uid: previousUID)
            }
        }
    }

    private func prepareMicrophoneForDictation() {
        let settings = SettingsStore()
        guard let target = settings.resolveActiveMicrophoneID() else {
            return
        }
        guard let currentUID = AudioInputDevices.currentDefaultUID() else { return }
        if currentUID != target.uid {
            Log.audio.info("Dictation starting — switching input to priority mic: \(target.uid, privacy: .public)")
            previousSystemDeviceUID = currentUID
            AudioInputDevices.setDefault(id: target.id)
        }
    }

    private func restoreMicrophoneAfterDictationIfNeeded() {
        guard let previousUID = previousSystemDeviceUID else { return }
        previousSystemDeviceUID = nil
        let settings = SettingsStore()
        guard settings.restoreMicAfterDictation else { return }
        // Avoid fighting our own intentional restore in the .jotDefaultInputChanged listener.
        suppressReassertUntil = Date().addingTimeInterval(1.5)
        Log.audio.info("Dictation ended — restoring previous input mic: \(previousUID, privacy: .public)")
        AudioInputDevices.setDefault(uid: previousUID)
    }

    private var needsOnboarding: Bool {
        // Once a user has completed onboarding, an app update or transient permission
        // check must NEVER force them through the wizard again.
        guard !SettingsStore().hasCompletedOnboarding else { return false }
        return KeychainStore.loadAPIKey() == nil
            || !AXIsProcessTrusted()
            || AVCaptureDevice.authorizationStatus(for: .audio) != .authorized
    }

    func start() {
        applyHotkeySettings()
        // Intents flow through one AsyncStream consumed sequentially — independent
        // Task hops have no ordering guarantee under load (audit L35).
        let (intentStream, continuation) = AsyncStream.makeStream(of: HotkeyIntent.self)
        engine.onIntent = { intent in
            continuation.yield(intent)
        }
        engine.onGlobalAction = { [weak self] action in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch action {
                case .pasteLast:
                    self.pasteLastTranscript()
                case .cycleMode:
                    self.cycleWritingMode()
                }
            }
        }
        Task { @MainActor [weak self] in
            for await intent in intentStream {
                guard let self else { break }
                if intent == .begin {
                    self.prepareMicrophoneForDictation()
                }
                let accepted = self.coordinator.handle(intent)
                if !accepted, intent == .begin {
                    // Refused begin (secure field / busy): the grammar armed a
                    // phantom session — snap it back or a Space-lock on it
                    // strands .locked and eats the next dictation.
                    self.cancelDuckAndRestore()
                    self.restoreMicrophoneAfterDictationIfNeeded()
                    self.engine.resetGrammar()
                }
            }
        }

        notificationTokens.append(NotificationCenter.default.addObserver(forName: .pillStopTapped, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.coordinator.handle(.finalize)
            }
        })
        notificationTokens.append(NotificationCenter.default.addObserver(forName: .pillDotTapped, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.startHandsFree()
            }
        })
        notificationTokens.append(NotificationCenter.default.addObserver(forName: .jotShortcutRecordingChanged, object: nil, queue: .main) { [weak self] note in
            let isRecording = (note.object as? Bool) ?? false
            Task { @MainActor in
                self?.engine.setSuspendedForShortcutRecording(isRecording)
            }
        })
        // Settings must take effect the moment they're flipped — not on the next
        // unrelated pill transition (dogfood: resting-dot toggle "didn't work").
        notificationTokens.append(NotificationCenter.default.addObserver(forName: .gtSettingDidChange, object: nil, queue: .main) { [weak self] note in
            Task { @MainActor in
                self?.applySettingChange(key: note.object as? String)
            }
        })
        // Auto-degrade must never be silent: the user's next dictations arrive
        // verbatim, and they deserve to know why and where to turn it back on.
        notificationTokens.append(NotificationCenter.default.addObserver(forName: .gtSmartFormattingAutoDegraded, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                // Deferred: this fires MID-SESSION (inside the cleanup call) and a
                // direct notice would be stomped by the session's own transitions.
                // Don't assert what we haven't read: with Smart transcription off,
                // or on the legacy endpoint, "still on" would be a lie.
                let settings = SettingsStore()
                let stillSmart = settings.smartTranscriptionEnabled && !settings.usesLegacyTranscribeEndpoint
                let tail = stillSmart
                    ? "Smart transcription is still on."
                    : "Re-enable it in Settings → Dictation."
                self?.showBackgroundNotice("Turned off tone matching — the second model kept misfiring. \(tail)", for: 5.0, sound: nil)
            }
        })

        // A prewarmed graph is bound to the device it was built for — rebuild it
        // the moment the input moves, so the first dictation on new AirPods is
        // as fast as the last one on the old mic.
        AudioInputDevices.startMonitoringDefaultChanges()
        notificationTokens.append(NotificationCenter.default.addObserver(forName: .jotDefaultInputChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let settings = SettingsStore()
                if Date() >= self.suppressReassertUntil,
                   let target = settings.resolveActiveMicrophoneID(),
                   let currentUID = AudioInputDevices.currentDefaultUID(),
                   currentUID != target.uid,
                   (self.isRecording || !AudioInputDevices.isBluetooth(id: target.id)) {
                    // Circuit breaker: if another app or the OS keeps switching the
                    // default input, back off instead of fighting in an infinite loop.
                    let now = Date()
                    self.micReassertTimestamps.removeAll { now.timeIntervalSince($0) > 5.0 }
                    if self.micReassertTimestamps.count < 3 {
                        self.micReassertTimestamps.append(now)
                        Log.audio.info("default input changed to \(currentUID, privacy: .public) — re-asserting priority mic \(target.uid, privacy: .public)")
                        AudioInputDevices.setDefault(id: target.id)
                        return
                    } else {
                        Log.audio.warning("default input fighting detected — pausing priority-mic re-assertion for 5s")
                    }
                }
                Log.audio.info("default input changed — refreshing the warm capture graph")
                self.warmEngines.refresh()
            }
        })
        notificationTokens.append(NotificationCenter.default.addObserver(forName: .jotAudioDevicesChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if !self.isRecording {
                    self.warmEngines.refresh()
                }
            }
        })

        bind()
        startHistoryServices()

        // F15: finalize gracefully when the Mac sleeps mid-recording (audit L1),
        // skipping the 220ms trailing capture delay so the CAF flushes before sleep.
        workspaceTokens.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch self.coordinator.state {
                case .warming, .recording:
                    Log.session.info("system sleeping — finalizing active dictation immediately")
                    self.coordinator.finalizeForSleep()
                default:
                    break
                }
                self.cancelDuckAndRestore()
            }
        })

        // Rebuild prewarmed audio graph, re-enable any tap disabled across sleep,
        // and reset Electron/Chromium AX wake cache on system wake.
        workspaceTokens.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                Log.session.info("system woke — refreshing audio graph, event tap, and accessibility cache")
                self.warmEngines.refresh()
                self.engine.ensureEnabled()
                AccessibilityWaker.reset()
            }
        })

        notificationTokens.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if !self.engineActive && AXIsProcessTrusted() {
                    self.activateEngine()
                }
            }
        })

        // Retention shouldn't depend on relaunches (audit L11): purge every 6h.
        retentionTimer?.invalidate()
        retentionTimer = Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { _ in
            Task.detached(priority: .utility) {
                RetentionPolicy().purgeExpiredAudio()
            }
        }

        if needsOnboarding {
            presentOnboarding()
            reportSetupIncomplete() // the menu must be truthful even mid-wizard
        } else {
            activateEngine()
        }

        if FnUsageAdvisor.karabinerIsPresent() {
            Log.hotkey.warning("Karabiner-Elements detected — fn capture may conflict")
        }
    }

    /// True once engine.start() has succeeded — status-line rewrites must never
    /// paint "Ready" over an unstarted engine's attention message.
    private var engineActive = false

    /// Triggers macOS's system permission dialog for Accessibility if not already trusted.
    private func promptForAccessibility() {
        guard !didPromptAccessibilityThisSession else { return }
        didPromptAccessibilityThisSession = true
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    /// Monitors Accessibility status via polling when the engine is stopped due to missing permissions.
    /// Once the user toggles Jot on in System Settings, automatically activates the engine without requiring a relaunch.
    private func startAccessibilityMonitoring() {
        guard accessibilityPollTimer == nil else { return }
        accessibilityPollTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if AXIsProcessTrusted() {
                    self.stopAccessibilityMonitoring()
                    Log.hotkey.info("Accessibility granted via poll — activating engine")
                    self.activateEngine()
                }
            }
        }
    }

    private func stopAccessibilityMonitoring() {
        accessibilityPollTimer?.invalidate()
        accessibilityPollTimer = nil
    }

    private func activateEngine() {
        if engine.start() {
            engineActive = true
            stopAccessibilityMonitoring()

            let settings = SettingsStore()
            if let target = settings.resolveActiveMicrophoneID(),
               !AudioInputDevices.isBluetooth(id: target.id),
               let currentUID = AudioInputDevices.currentDefaultUID(),
               currentUID != target.uid {
                Log.audio.info("activateEngine: enforcing priority mic \(target.uid, privacy: .public)")
                AudioInputDevices.setDefault(id: target.id)
            }

            if KeychainStore.loadAPIKey() == nil {
                // New-user path: dictation can't work yet — say exactly where to go.
                onStatusChange?("Add your Gemini API key in Settings → Advanced")
                onStatusItemState?(.attention)
            } else {
                onStatusChange?("Ready — hold \(SettingsStore().dictationTrigger.displayName) to dictate")
                // Clear a lingering attention icon (auth failure, missing key).
                onStatusItemState?(.idle)
                warmEngines.prewarmNext()
            }
            hud.show()
            // Only now does a pill exist to paint into. Called here rather than in
            // start() because the onboarding path never reaches activateEngine()
            // until permissions are granted — and the migrating cohort is exactly
            // the cohort that gets re-prompted.
            announceSmartRestoredIfNeeded()
            // Idle time, not insert time: Sauce's one-time keyboard-layout
            // lookup otherwise lands between transcript-ready and ⌘V.
            Task { @MainActor in PasteInserter.warmKeyboardLayout() }
        } else {
            engineActive = false
            onStatusChange?("Grant Accessibility to enable the dictation key")
            onStatusItemState?(.attention)
            if !AXIsProcessTrusted() {
                promptForAccessibility()
                startAccessibilityMonitoring()
            }
        }
    }

    private func presentOnboarding() {
        guard onboardingWindow == nil else {
            onboardingWindow?.showWindow(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let window = OnboardingWindowController(
            onFinished: { [weak self] in
                guard let self else { return }
                SettingsStore().setHasCompletedOnboarding(true)
                self.onboardingWindow?.close()
            },
            onClosed: { [weak self] in
                guard let self else { return }
                self.onboardingWindow = nil
                // Unconditional: activateEngine handles every sub-state honestly
                // (no key → attention + Settings pointer; no AX → attention +
                // grant message). The old guard left the app INERT with the menu
                // stuck on "Starting up…" (production pass 2).
                self.activateEngine()
                if self.needsOnboarding {
                    self.reportSetupIncomplete()
                }
            },
            // Try-It's reveal card reads the freshest record to show what the
            // cleanup pass did to the user's own words.
            latestRecord: { [historyStore] in historyStore?.records(limit: 1).first }
        )
        onboardingWindow = window
        window.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Names the first missing prerequisite — never leaves the construction
    /// placeholder ("Starting up…") in the menu bar.
    private func reportSetupIncomplete() {
        if !AXIsProcessTrusted() {
            onStatusChange?("Grant Accessibility to enable the dictation key")
        } else if AVCaptureDevice.authorizationStatus(for: .audio) != .authorized {
            onStatusChange?("Allow microphone access in System Settings to dictate")
        } else {
            onStatusChange?("Add your Gemini API key in Settings → Advanced")
        }
        onStatusItemState?(.attention)
    }

    func applyHotkeySettings() {
        let settings = SettingsStore()
        engine.setDictationTrigger(settings.dictationTrigger)
        engine.setGlobalShortcuts(
            pasteLast: settings.pasteLastShortcut,
            cycleMode: settings.cycleModeShortcut
        )
        engine.setDoubleTapLockEnabled(settings.doubleTapLockEnabled)
    }

    private func applySettingChange(key: String?) {
        switch key {
        case "showIdleIndicator":
            // Re-apply only when resting — setPill maps idleDot ⇄ hidden by the
            // setting; never touch an active session's pill.
            if hud.model.state == .idleDot || hud.model.state == .hidden {
                setPill(.idleDot)
            }
        case "pillPlacement":
            hud.repositionToActiveScreen()
        case "hotkeyKey", "dictationChord", "pasteLastShortcut", "cycleModeShortcut", "doubleTapLock":
            applyHotkeySettings()
            // The menu-bar status line names the key — keep it truthful, but
            // never overwrite an attention message ("Grant Accessibility…").
            if engineActive, KeychainStore.loadAPIKey() != nil {
                onStatusChange?("Ready — hold \(SettingsStore().dictationTrigger.displayName) to dictate")
            }
        case SettingsStore.micPriorityListKey, "preferredInputDeviceUID":
            let settings = SettingsStore()
            if let target = settings.resolveActiveMicrophoneID(),
               !AudioInputDevices.isBluetooth(id: target.id),
               AudioInputDevices.currentDefaultUID() != target.uid {
                AudioInputDevices.setDefault(id: target.id)
            }
            warmEngines.refresh()
        case "accessibility":
            // Granted mid-onboarding: wake the engine so the Try-It screen works.
            if !engineActive {
                activateEngine()
            }
        case "apiKey":
            if KeychainStore.loadAPIKey() != nil {
                // Covers the "I'll add it later" onboarding path, where the
                // engine was never started: a key arriving in Settings must
                // bring the whole app to life, not just flip a badge.
                // engine.start() is reentrant; hud.show() is idempotent.
                activateEngine()
            } else {
                onStatusChange?("Add your Gemini API key in Settings → Advanced")
                onStatusItemState?(.attention)
            }
        default:
            break
        }
    }

    // MARK: - History, recovery, retry queue

    private func startHistoryServices() {
        guard let historyStore else {
            Log.history.error("HistoryStore unavailable — history features disabled")
            return
        }
        coordinator.onSessionDiscard = { id in
            historyStore.delete(id: id.uuidString, removeFolder: false)
        }
        coordinator.onSessionUpdate = { meta, folder in
            historyStore.upsert(meta: meta, folder: folder)
            // "Never keep audio": purge the moment a transcript exists (audit #2).
            if SettingsStore().audioRetentionDays < 0, meta.rawTranscript != nil || meta.status == .silent {
                for audio in [FileLayout.audioCAF(in: folder), FileLayout.audioFLAC(in: folder)] {
                    try? FileManager.default.removeItem(at: audio)
                }
            }
        }

        let scanner = RecoveryScanner(store: historyStore, transcription: transcriptionService)
        scanner.onRecovered = { [weak self] message in
            self?.showBackgroundNotice(message, for: 4.0, sound: .success)
        }
        recoveryScanner = scanner

        let queue = RetryQueue(store: historyStore, transcription: transcriptionService)
        queue.onDrained = { [weak self] count in
            let message = count == 1
                ? "Your queued dictation is ready — it's in History"
                : "\(count) queued dictations are ready — they're in History"
            self?.showBackgroundNotice(message, for: 4.0, sound: .success)
        }
        queue.onDrainBlocked = { [weak self] error in
            let message: String
            if case .auth = error {
                message = "Queued dictations are waiting — fix your API key in Settings → Advanced"
            } else {
                message = "Daily quota reached — queued dictations will retry later"
            }
            self?.showBackgroundNotice(message, for: 5.0, sound: nil)
        }
        retryQueue = queue

        // Both walk EVERY recording folder and read every meta.json. On the main
        // actor that grows without bound as history grows — and the hotkey is
        // already armed, so a key press would queue behind it.
        Task {
            await scanner.scanAndRecover()
            queue.start()
            Task.detached(priority: .utility) {
                RetentionPolicy().purgeExpiredAudio()
            }
        }
    }

    func openHistory() {
        openMainWindow(section: .history)
    }

    func openSettings(section: String? = nil) {
        openMainWindow(section: section.flatMap(MainSection.init(rawValue:)) ?? .general)
    }

    func openDictionary() {
        openMainWindow(section: .dictionary)
    }

    func openModes() {
        openMainWindow(section: .modes)
    }

    /// Selects a writing mode by ID, mode name, or `"auto"` (`sayo://mode/<id>`).
    func selectWritingMode(identifier: String) {
        let cleaned = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty || cleaned.caseInsensitiveCompare("auto") == .orderedSame || cleaned == WritingMode.autoID {
            SettingsStore().setActiveModeID(nil)
            showBackgroundNotice("Mode: Auto (match app)", for: 2.0, sound: nil)
            return
        }
        let allModes = ModeStore().modes()
        let match = allModes.first { $0.id == cleaned }
            ?? allModes.first { $0.id.caseInsensitiveCompare(cleaned) == .orderedSame }
            ?? allModes.first { $0.name.caseInsensitiveCompare(cleaned) == .orderedSame }
        guard let match else {
            showBackgroundNotice("Unknown writing mode: \(cleaned)", for: 2.5, sound: nil)
            return
        }
        SettingsStore().setActiveModeID(match.id)
        showBackgroundNotice("Mode: \(match.name)", for: 2.0, sound: nil)
    }

    /// Cycles through `[Auto] + pinned modes` and announces the active mode in the HUD pill.
    func cycleWritingMode() {
        let settings = SettingsStore()
        let modeStore = ModeStore()
        let nextID = modeStore.nextCycleModeID(after: settings.activeModeID)
        settings.setActiveModeID(nextID)
        if let nextID, let mode = modeStore.mode(forID: nextID) {
            showBackgroundNotice("Mode: \(mode.name)", for: 2.0, sound: nil)
        } else {
            showBackgroundNotice("Mode: Auto (match app)", for: 2.0, sound: nil)
        }
    }

    /// jot://onboarding — re-run setup on demand (also drives headless UI checks).
    func presentOnboardingManually() {
        presentOnboarding()
    }

    private func openMainWindow(section: MainSection) {
        if mainWindow == nil {
            mainWindow = MainWindowController(
                store: historyStore,
                onRetry: { [weak self] record in
                    Task { @MainActor [weak self] in
                        guard let self, let queue = self.retryQueue else { return }
                        switch await queue.retrySingle(record) {
                        case .stillOffline:
                            self.showNotice("Still offline — will retry automatically when you're back", for: 4.0, sound: nil)
                        case .busy:
                            self.showNotice("Already retrying your queued dictations…", for: 2.5, sound: nil)
                        case .failed:
                            self.showNotice("Retry didn't work — the row has the details", for: 3.0, sound: nil)
                        case .recovered, .blocked, .alreadyDone:
                            break // recovered → drain notice; blocked → onDrainBlocked notice
                        }
                    }
                },
                onDeleteAllHistory: { [weak self] in
                    guard let self else { return }
                    if let store = self.historyStore {
                        store.deleteAll(
                            removeFolders: true,
                            sparing: self.coordinator.activeSessionFolder
                        )
                    } else {
                        // No DB handle (quarantined at launch) must not turn the
                        // destructive button into a silent no-op — the folders
                        // are the actual data; sweep them directly.
                        let folders = (try? FileManager.default.contentsOfDirectory(
                            at: FileLayout.recordingsRoot, includingPropertiesForKeys: nil
                        )) ?? []
                        let active = self.coordinator.activeSessionFolder?.standardizedFileURL
                        for folder in folders where folder.hasDirectoryPath && folder.standardizedFileURL != active {
                            try? FileManager.default.removeItem(at: folder)
                        }
                    }
                    // Wiping history also forgets the paste-last buffer.
                    self.coordinator.clearLastResult()
                }
            )
        }
        mainWindow?.show(section: section)
    }

    /// UI-initiated hands-free session (idle-dot click, menu item). Note: the
    /// hotkey engine's grammar stays idle for these, so ending the session is via
    /// the pill's stop button or a press-and-release of the dictation key.
    func startHandsFree() {
        if !engineActive && AXIsProcessTrusted() {
            activateEngine()
        }
        // No session without a visible pill and a working stop path: before the
        // engine is active there is no pill surface and no fn stop gesture — a
        // hot mic with zero UI (production pass 2).
        guard engineActive else {
            if needsOnboarding {
                presentOnboarding()
            } else if !AXIsProcessTrusted() {
                promptForAccessibility()
                startAccessibilityMonitoring()
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                    NSWorkspace.shared.open(url)
                }
                NSSound.beep()
            } else {
                NSSound.beep()
            }
            return
        }
        prepareMicrophoneForDictation()
        pendingHandsFreeEarcon = true
        let accepted = coordinator.handle(.begin)
        if accepted {
            coordinator.handle(.lockIn)
        } else {
            pendingHandsFreeEarcon = false
            restoreMicrophoneAfterDictationIfNeeded()
        }
    }

    func stopHandsFree() {
        coordinator.handle(.finalize)
    }

    func showURLAutomationBlockedNotice() {
        showNotice("URL automation is off — enable it in Settings → Advanced", for: 4.5, sound: nil)
    }

    /// Cmd-Q mid-recording must not strand the words until next launch —
    /// finalize synchronously enough that the CAF is complete and meta says
    /// .recorded; next launch's RecoveryScanner picks the transcript up.
    func prepareForTermination() {
        switch coordinator.state {
        case .warming, .recording:
            Log.session.info("terminating — finalizing active dictation")
            coordinator.finalizeForSleep()
        default:
            break
        }
        engine.stop()
        cancelDuckAndRestore()
        restoreMicrophoneAfterDictationIfNeeded()
    }

    private func lastTranscriptForPaste() -> String? {
        if let recent = coordinator.lastResult, !recent.isEmpty {
            return recent
        }
        if let record = historyStore?.records(limit: 10).first(where: { !$0.displayText.isEmpty }) {
            return record.displayText
        }
        return nil
    }

    func pasteLastTranscript() {
        switch coordinator.state {
        case .warming, .recording, .finalizing, .inserting:
            return
        default:
            break
        }
        guard let text = lastTranscriptForPaste() else {
            // A silent no-op reads as a broken menu item.
            showNotice("Nothing to paste yet — dictate something first", for: 2.5, sound: nil)
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let app = NSWorkspace.shared.frontmostApplication
            let context = DictationContext(
                targetAppBundleID: app?.bundleIdentifier,
                targetAppName: app?.localizedName,
                targetPID: app?.processIdentifier
            )
            switch await self.insertionCoordinator.insert(text, context: context) {
            case .inserted:
                break
            case .fellBackToClipboard, .frontmostChanged:
                self.showNotice("Copied — press ⌘V to paste", for: 3.0, sound: nil)
            case .blockedSecureField:
                self.showNotice("Secure input is on — can't paste here", for: 3.0, sound: nil)
            }
        }
    }

    // MARK: - State → HUD/earcons (frame-synced: sound fires on the same tick)

    /// Matches GeminiSweep's duration — the finished sentence stays up exactly
    /// as long as the sweep across it takes.
    private static let correctionHold: TimeInterval = 1.5
    private var correctionHoldUntil = Date.distantPast
    private var correctionDeferral: DispatchWorkItem?
    private var correctionClearWorkItem: DispatchWorkItem?

    private func cancelDuckAndRestore() {
        duckTask?.cancel()
        duckTask = nil
        audioDucker.restore()
    }

    private func bind() {
        coordinator.$state
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                self?.transition(to: state)
            }
            .store(in: &cancellables)

        coordinator.$micLevel
            .receive(on: DispatchQueue.main)
            .sink { [weak self] level in
                self?.hud.model.updateLevel(level)
            }
            .store(in: &cancellables)

        coordinator.$coachingHint
            .compactMap { $0 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] hint in
                self?.showNotice(hint, for: 3.0, sound: nil)
            }
            .store(in: &cancellables)

        // Deliberately NOT routed through coachingHint: that sink calls
        // showNotice(for: 3.0), which would arm a fresh three-second dismiss
        // timer on every token and leave the pill flickering between states for
        // the whole dictation.
        coordinator.$partialTranscript
            .receive(on: DispatchQueue.main)
            .sink { [weak self] text in
                guard let self else { return }
                // The session ends immediately after the correction lands, which
                // clears this — and clearing it mid-sweep means the animation the
                // whole treatment exists for is never actually seen. How long the
                // finished sentence stays on screen is a display decision, so the
                // display layer makes it: ignore the clear until the sweep is done.
                if text.isEmpty, Date() < self.correctionHoldUntil { return }
                self.hud.model.partial = text
            }
            .store(in: &cancellables)

        coordinator.$liveCorrection
            .compactMap { $0 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] correction in
                guard let self, !correction.text.isEmpty else { return }
                self.hud.model.corrected = correction.text
                self.hud.model.correction = correction.segments
                // An edit needs longer on screen than a plain swap: the marked
                // words have to be readable before they collapse.
                let hold = correction.segments.isEmpty
                    ? Self.correctionHold
                    : CorrectionView.total + 0.35
                self.correctionHoldUntil = Date().addingTimeInterval(hold)
                // Clear it ourselves once the sweep has run, so the pill does not
                // carry the last dictation's words into the next one.
                self.correctionClearWorkItem?.cancel()
                let clearWork = DispatchWorkItem { [weak self] in
                    guard let self, self.coordinator.partialTranscript.isEmpty else { return }
                    self.hud.model.partial = ""
                    self.hud.model.corrected = ""
                    self.hud.model.correction = []
                }
                self.correctionClearWorkItem = clearWork
                DispatchQueue.main.asyncAfter(deadline: .now() + hold, execute: clearWork)
            }
            .store(in: &cancellables)
    }

    private func transition(to state: DictationState) {
        defer { previousState = state }
        dismissTask?.cancel()

        // Esc must reach us even when the grammar is idle: in-flight transcription
        // and UI-started hands-free are "externally active" (audit L8/L13).
        // NOT .inserting: cancel is rejected there by design (the text exists),
        // so consuming Esc would just eat the user's keystroke for ~1s.
        switch state {
        case .finalizing, .transcribing, .recording:
            engine.setExternalSessionActive(true)
        default:
            engine.setExternalSessionActive(false)
        }

        // Background notices deferred during a live session flush once it ends.
        if case .idle = state { flushPendingNotice() }
        if state.isTerminal { flushPendingNotice() }

        switch state {
        case .idle:
            pendingHandsFreeEarcon = false
            setPill(.idleDot)
            onStatusItemState?(.idle)

        case .warming:
            correctionDeferral?.cancel()
            correctionDeferral = nil
            correctionClearWorkItem?.cancel()
            correctionClearWorkItem = nil
            correctionHoldUntil = .distantPast
            duckTask?.cancel()
            duckTask = nil
            sessionStartedAt = Date()
            // Hands-free starts straight into a locked session — play the lock
            // earcon once instead of firing .start followed immediately by .lock.
            // Play the earcon BEFORE ducking/muting output so it remains audible.
            earcons.play(pendingHandsFreeEarcon ? .lock : .start)
            let settings = SettingsStore()
            if settings.duckAudioWhileDictating {
                let targetLevel = settings.audioDuckingLevel
                if settings.soundsEnabled {
                    duckTask = Task { @MainActor [weak self] in
                        try? await Task.sleep(nanoseconds: 120_000_000)
                        guard !Task.isCancelled, let self else { return }
                        switch self.coordinator.state {
                        case .warming, .recording:
                            self.audioDucker.duck(targetLevel: targetLevel)
                        default:
                            break
                        }
                    }
                } else {
                    audioDucker.duck(targetLevel: targetLevel)
                }
            }
            hud.repositionToActiveScreen() // follow the dictation display (audit L14)
            setPill(.listening(locked: pendingHandsFreeEarcon))
            startElapsedTimer()
            onStatusItemState?(.listening)

        case .recording(let locked):
            if case .recording(false) = previousState, locked, !pendingHandsFreeEarcon {
                earcons.play(.lock)
            }
            pendingHandsFreeEarcon = false
            setPill(.listening(locked: locked))
            onStatusItemState?(.listening)

        case .finalizing:
            cancelDuckAndRestore()
            earcons.play(.stop)
            stopElapsedTimer()
            setPill(.processing)
            armSlowTimer()
            onStatusItemState?(.processing)

        case .transcribing, .inserting:
            setPill(.processing)
            onStatusItemState?(.processing)

        case .done(let outcome):
            pendingHandsFreeEarcon = false
            cancelDuckAndRestore()
            restoreMicrophoneAfterDictationIfNeeded()
            clearSlowTimer()
            onStatusItemState?(.idle)
            warmEngines.prewarmNext()
            // The text has ALREADY landed at the cursor by now — insertion is not
            // waiting on anything here. What waits is the pill: a correction that
            // just fired needs its sweep to finish, and jumping straight to the
            // success badge cuts it off mid-travel, which is exactly the "it just
            // switched back and showed the new text" complaint. Only the visual
            // is deferred, never the words.
            let remaining = correctionHoldUntil.timeIntervalSinceNow
            if remaining > 0 {
                let work = DispatchWorkItem { [weak self] in self?.handleOutcome(outcome) }
                correctionDeferral?.cancel()
                correctionDeferral = work
                DispatchQueue.main.asyncAfter(deadline: .now() + remaining, execute: work)
            } else {
                handleOutcome(outcome)
            }

        case .cancelled:
            pendingHandsFreeEarcon = false
            cancelDuckAndRestore()
            restoreMicrophoneAfterDictationIfNeeded()
            clearSlowTimer()
            stopElapsedTimer()
            onStatusItemState?(.idle)
            warmEngines.prewarmNext()
            // Short accidental taps stay silent; deliberate cancels get the soft damp.
            if let startedAt = sessionStartedAt, Date().timeIntervalSince(startedAt) > 0.5 {
                earcons.play(.cancel)
            }
            setPill(.idleDot)

        case .failed(let failure):
            pendingHandsFreeEarcon = false
            cancelDuckAndRestore()
            restoreMicrophoneAfterDictationIfNeeded()
            clearSlowTimer()
            stopElapsedTimer()
            warmEngines.prewarmNext()
            earcons.play(.error)
            // Key/permission problems persist beyond the toast — the menu bar
            // icon carries the attention state until resolved (audit L12).
            onStatusItemState?(failure == .auth || failure == .modelAccess ? .attention : .idle)
            showError(Self.copy(for: failure))
        }
    }

    private func handleOutcome(_ outcome: DictationOutcome) {
        switch outcome {
        case .inserted:
            let words = coordinator.lastResult.map { $0.split(separator: " ").count }
            setPill(.success(words: words))
            dismissAfter(0.7)
        case .copiedToClipboard:
            earcons.play(.success)
            showNotice("Copied — press ⌘V to paste", for: 4.0, sound: nil)
        case .awaitingChip:
            showNotice("You switched apps — press ⌘V to paste", for: 5.0, sound: nil)
        case .heldForSecureField:
            showNotice("Secure input is on — saved to History", for: 4.0, sound: nil)
        case .queuedForRetry:
            showNotice("You're offline — saved to History", for: 4.0, sound: nil)
        case .silent:
            consecutiveSilentSessions += 1
            if AVCaptureDevice.authorizationStatus(for: .audio) != .authorized {
                showNotice("Microphone access is off — re-enable it in System Settings → Privacy & Security", for: 5.0, sound: nil)
                onStatusItemState?(.attention)
            } else if coordinator.lastSilenceReason == .tooNoisy {
                // A loud room with nothing above it. The recording is kept, so say
                // where it went — this is the one no-speech case with a Retry.
                showNotice("Too noisy to make out speech — saved to History", for: 4.0, sound: nil)
            } else if consecutiveSilentSessions >= 2 {
                // Twice in a row is a muted/zero-volume mic, not a quiet user.
                showNotice("Didn't catch any speech — check your mic's input volume in System Settings", for: 5.0, sound: nil)
            } else {
                showNotice("Didn't catch any speech", for: 2.0, sound: nil)
            }
        }
        if case .silent = outcome {} else {
            consecutiveSilentSessions = 0
        }
    }

    /// Consecutive no-speech outcomes — two in a row means the MIC is the
    /// problem, and the user deserves better advice than a shrug.
    private var consecutiveSilentSessions = 0

    // MARK: - Pill helpers

    private func setPill(_ state: PillState) {
        // "Only while dictating" preference: the resting dot becomes nothing.
        if case .idleDot = state, !SettingsStore().showIdleIndicator {
            hud.model.state = .hidden
        } else {
            hud.model.state = state
        }
        if case .processing = state {} else {
            hud.model.slow = false
        }
    }

    /// Notices about BACKGROUND events (retry drain, recovery, auto-degrade)
    /// must never hijack a live session's pill — they wait for it to end.
    /// Session-critical notices (cap warning, device change) still interrupt.
    private var pendingNotice: (message: String, seconds: TimeInterval, sound: EarconPlayer.Earcon?)?

    /// The migration flips formatting back on for users the OLD auto-degrade had
    /// switched off — they were degraded because the cleanup model was unreliable,
    /// and native smart transcription is a different mechanism entirely. Telling
    /// them is not optional: this codebase's rule is that auto-degrade must never
    /// be silent, and silently UN-degrading is the same rule broken in the other
    /// direction. Deferred, because it fires during launch.
    private func announceSmartRestoredIfNeeded() {
        let key = "shouldAnnounceSmartRestored"
        guard UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.removeObject(forKey: key)
        // showBackgroundNotice, not showNotice: bind() replays the coordinator's
        // current .idle state a moment after launch, which repaints the pill and
        // would stomp a directly-shown notice.
        showBackgroundNotice(
            "Smart transcription is back on — the model does the formatting itself now.",
            for: 5.0, sound: nil
        )
    }

    private func showBackgroundNotice(_ message: String, for seconds: TimeInterval, sound: EarconPlayer.Earcon?) {
        switch coordinator.state {
        case .idle, .done, .cancelled, .failed:
            showNotice(message, for: seconds, sound: sound)
        default:
            pendingNotice = (message, seconds, sound)
        }
    }

    private func flushPendingNotice() {
        guard let notice = pendingNotice else { return }
        pendingNotice = nil
        // Give the terminal pill (success check / error chip) its moment first.
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            guard let self else { return }
            switch self.coordinator.state {
            case .idle, .done, .cancelled, .failed:
                self.showNotice(notice.message, for: notice.seconds, sound: notice.sound)
            default:
                // A new session started — re-queue for its end.
                self.pendingNotice = self.pendingNotice ?? notice
            }
        }
    }

    private func showNotice(_ message: String, for seconds: TimeInterval, sound: EarconPlayer.Earcon?) {
        if let sound {
            earcons.play(sound)
        }
        setPill(.notice(message))
        dismissAfter(seconds)
    }

    private func showError(_ message: String) {
        setPill(.error(message))
        dismissAfter(6.0)
    }

    private func dismissAfter(_ seconds: TimeInterval) {
        dismissTask?.cancel()
        dismissTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            // Re-derive from coordinator state — a hardcoded .idleDot after the
            // 9-min cap warning stranded a HOT MIC behind the resting dot
            // (production pass 2, P0). Terminal/idle states still land on the dot.
            self.setPill(Self.restingPill(for: self.coordinator.state))
        }
    }

    private static func restingPill(for state: DictationState) -> PillState {
        switch state {
        case .warming: return .listening(locked: false)
        case .recording(let locked): return .listening(locked: locked)
        case .finalizing, .transcribing, .inserting: return .processing
        default: return .idleDot
        }
    }

    // MARK: - Timers

    private func startElapsedTimer() {
        hud.model.elapsed = 0
        elapsedTimer?.invalidate()
        elapsedTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let startedAt = self.sessionStartedAt else { return }
                self.hud.model.elapsed = Date().timeIntervalSince(startedAt)
            }
        }
    }

    private func stopElapsedTimer() {
        elapsedTimer?.invalidate()
        elapsedTimer = nil
    }

    private func armSlowTimer() {
        slowTimer?.invalidate()
        slowTimer = Timer.scheduledTimer(withTimeInterval: TimeoutPolicy.slowStateUI, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.hud.model.slow = true
            }
        }
    }

    private func clearSlowTimer() {
        slowTimer?.invalidate()
        slowTimer = nil
        hud.model.slow = false
    }

    // MARK: - Copy

    private static func copy(for failure: DictationFailure) -> String {
        switch failure {
        case .network: return "Couldn't reach Gemini — saved to History"
        case .auth:
            return KeychainStore.loadAPIKey() == nil
                ? "Add your Gemini API key in Settings — recording saved to History"
                : "API key isn't working — saved to History"
        case .modelAccess:
            let settings = SettingsStore()
            let model = settings.geminiConfig.transcribeModel
            return settings.hasEffectiveTranscribeModelOverride
                ? "Model \"\(model)\" isn't available to your key — check Settings → Advanced. Saved to History"
                : "Your key can't use \(model) yet — try switching models in Settings → Dictation. Saved to History"
        case .badRequest: return "Gemini rejected the request — saved to History"
        case .rateLimited: return "Rate limited — History will retry it shortly"
        case .noMicrophone: return "No microphone found — connect one to dictate"
        case .quotaExhausted: return "Daily quota reached for your key — check Google AI Studio. Saved to History"
        case .timeout: return "Timed out — saved to History"
        case .validation: return "Couldn't transcribe — saved to History"
        case .safetyBlocked: return "The API declined this one — saved to History"
        case .noAudio: return "Mic didn't start in time — try again"
        case .audio: return "Mic didn't start — try again"
        case .storage: return "Disk problem — couldn't save the audio"
        }
    }
}
