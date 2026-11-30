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
import CoreGraphics
import Foundation

/// Owns the system-wide CGEventTap that powers the bare-modifier dictation key.
///
/// Design (docs/design/architecture.md — HotkeyEngine):
///  - Dedicated thread with its own CFRunLoop; the callback only classifies events,
///    runs the pure `HotkeyProcessor` under a lock (microseconds), and forwards
///    intents to the owner via a closure.
///  - Consumes the configured key's flagsChanged events (that's what makes fn *ours*)
///    and Esc key-downs, but ONLY while a session is active. Everything else passes.
///  - Self-healing: re-enables on kCGEventTapDisabledBy* and polls tapIsEnabled
///    every 5s — a non-nil tap is not a healthy tap.
public final class EventTapEngine {
    public enum State: Equatable {
        case stopped
        /// Tap creation failed — Accessibility permission is missing.
        case permissionDenied
        case running
    }

    private var _state: State = .stopped
    public var state: State {
        lock.lock()
        defer { lock.unlock() }
        return _state
    }

    /// Called with each intent, on an arbitrary internal thread — the owner hops
    /// to the main actor.
    public var onIntent: ((HotkeyIntent) -> Void)?
    /// Called when a configured global action shortcut (Paste Last, Cycle Mode) fires.
    public var onGlobalAction: ((GlobalShortcutAction) -> Void)?
    /// Called when the tap had to be revived (telemetry for the #1 field failure).
    public var onTapRevived: (() -> Void)?

    private var trigger: DictationTrigger
    private let lock = NSLock()
    private var processor = HotkeyProcessor()
    private var chordTracker = ChordSuppressionTracker()
    private var keyIsDown = false
    /// Set by the app while a session is in flight beyond the grammar's view
    /// (transcribing/inserting, or UI-started hands-free) so Esc still cancels
    /// (audit L8/L13 — the machine supported cancel, the tap never delivered it).
    private var externalSessionActive = false
    /// Temporarily passes through all keyboard events while Settings is recording
    /// a new shortcut so existing bindings do not swallow or fire mid-capture.
    private var suspendedForRecording = false
    /// Monotonic generation incremented on every start/stop so a thread racing
    /// with stop() tears down immediately instead of leaking CFRunLoopRun().
    private var runGeneration: UInt64 = 0

    private var tapThread: Thread?
    private var tapPort: CFMachPort?
    private var runLoop: CFRunLoop?
    private let timerQueue = DispatchQueue(label: "com.ammaar.jot.hotkey.timer")
    private var doubleTapTimer: DispatchSourceTimer?
    private var healthTimer: DispatchSourceTimer?

    public init(key: HotkeyKey = .fn) {
        self.trigger = .bareModifier(key)
    }

    deinit {
        stop()
    }

    public func setKey(_ newKey: HotkeyKey) {
        setDictationTrigger(.bareModifier(newKey))
    }

    public func setDictationTrigger(_ newTrigger: DictationTrigger) {
        lock.lock()
        // Same trigger ⇒ keep keyIsDown / chord state so mid-hold settings
        // notifications never swallow a coming key-up.
        if trigger != newTrigger {
            trigger = newTrigger
            keyIsDown = false
            switch newTrigger {
            case .bareModifier:
                chordTracker.dictationChord = nil
            case .chord(let shortcut):
                chordTracker.dictationChord = shortcut
            }
            chordTracker.reset()
            processor.reset()
        }
        lock.unlock()
    }

    public func setGlobalShortcuts(pasteLast: GlobalShortcut?, cycleMode: GlobalShortcut?) {
        lock.lock()
        chordTracker.pasteLastShortcut = pasteLast
        chordTracker.cycleModeShortcut = cycleMode
        lock.unlock()
    }

    public func setDoubleTapLockEnabled(_ enabled: Bool) {
        lock.lock()
        processor.doubleTapLockEnabled = enabled
        lock.unlock()
    }

    /// The coordinator refused our .begin — the grammar's session is phantom.
    public func resetGrammar() {
        lock.lock()
        processor.reset()
        lock.unlock()
    }

    public func setExternalSessionActive(_ active: Bool) {
        lock.lock()
        externalSessionActive = active
        lock.unlock()
    }

    /// Suspends hotkey interception while the user is recording a new shortcut
    /// in Settings so existing bindings pass through to the local key monitor.
    public func setSuspendedForShortcutRecording(_ suspended: Bool) {
        lock.lock()
        suspendedForRecording = suspended
        if suspended {
            keyIsDown = false
            chordTracker.reset()
            processor.reset()
        }
        lock.unlock()
    }

    /// Starts the tap. Returns false (state == .permissionDenied) without Accessibility trust.
    /// Safe to call again after the user grants Accessibility (onboarding flow).
    @discardableResult
    public func start() -> Bool {
        lock.lock()
        if _state == .permissionDenied {
            tapThread = nil
            _state = .stopped
        }
        if tapThread != nil {
            let running = _state == .running
            lock.unlock()
            return running
        }

        runGeneration &+= 1
        let generation = runGeneration
        let ready = DispatchSemaphore(value: 0)
        // Hold a strong reference to `self` for the lifetime of the runloop thread
        // so the unretained CGEventTap callback pointer can never outlive `self`
        // while the tap is installed. `stop()` breaks the runloop and invalidates
        // the Mach port, letting the thread exit and release `self`.
        let thread = Thread {
            self.threadMain(generation: generation, ready: ready)
        }
        thread.name = "com.ammaar.jot.eventtap"
        thread.qualityOfService = .userInteractive
        tapThread = thread
        lock.unlock()

        thread.start()
        _ = ready.wait(timeout: .now() + 2.0)

        let running = state == .running
        if running {
            startHealthTimer()
        }
        return running
    }

    public func stop() {
        timerQueue.async { [weak self] in
            self?.doubleTapTimer?.cancel()
            self?.doubleTapTimer = nil
            self?.healthTimer?.cancel()
            self?.healthTimer = nil
        }
        lock.lock()
        runGeneration &+= 1
        let port = tapPort
        let loop = runLoop
        tapPort = nil
        runLoop = nil
        tapThread = nil
        _state = .stopped
        keyIsDown = false
        chordTracker.reset()
        processor.reset()
        lock.unlock()

        if let port {
            CGEvent.tapEnable(tap: port, enable: false)
            CFMachPortInvalidate(port)
        }
        if let loop {
            CFRunLoopStop(loop)
        }
    }

    /// Re-enables the tap immediately if macOS disabled it (e.g. across sleep/wake).
    public func ensureEnabled() {
        lock.lock()
        let port = tapPort
        lock.unlock()
        guard let port else { return }
        if !CGEvent.tapIsEnabled(tap: port) {
            CGEvent.tapEnable(tap: port, enable: true)
            Log.hotkey.warning("EventTapEngine: tap was disabled — re-enabled")
            onTapRevived?()
        }
    }

    // MARK: - Tap thread

    private func threadMain(generation: UInt64, ready: DispatchSemaphore) {
        let mask: CGEventMask =
            (1 << CGEventType.flagsChanged.rawValue)
            | (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.keyUp.rawValue)

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, userInfo in
                guard let userInfo else { return Unmanaged.passUnretained(event) }
                let engine = Unmanaged<EventTapEngine>.fromOpaque(userInfo).takeUnretainedValue()
                return engine.handle(type: type, event: event)
            },
            userInfo: selfPtr
        ) else {
            Log.hotkey.error("EventTapEngine: tap creation failed — Accessibility not granted")
            lock.lock()
            if runGeneration == generation {
                _state = .permissionDenied
                tapThread = nil
            }
            lock.unlock()
            ready.signal()
            return
        }

        let currentLoop = CFRunLoopGetCurrent()
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(currentLoop, source, .commonModes)

        lock.lock()
        guard runGeneration == generation else {
            // stop() was called while CGEvent.tapCreate was running — tear down immediately.
            lock.unlock()
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            ready.signal()
            return
        }
        CGEvent.tapEnable(tap: tap, enable: true)
        tapPort = tap
        runLoop = currentLoop
        _state = .running
        let currentTrigger = trigger.displayName
        lock.unlock()
        ready.signal()

        Log.hotkey.info("EventTapEngine: tap running (trigger=\(currentTrigger, privacy: .public))")
        CFRunLoopRun()
        CGEvent.tapEnable(tap: tap, enable: false)
        CFMachPortInvalidate(tap)
        Log.hotkey.info("EventTapEngine: run loop exited")
    }

    // MARK: - Event classification (tap thread)

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        // Tap health: the OS silently disables taps that are slow or during login events.
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            lock.lock()
            let port = tapPort
            // Clear potentially stale held-key/chord state from events missed while disabled.
            keyIsDown = false
            chordTracker.reset()
            lock.unlock()
            if let port {
                CGEvent.tapEnable(tap: port, enable: true)
                Log.hotkey.warning("EventTapEngine: tap disabled by \(type == .tapDisabledByTimeout ? "timeout" : "user input", privacy: .public) — re-enabled")
                onTapRevived?()
            }
            return Unmanaged.passUnretained(event)
        }

        lock.lock()
        let isSuspended = suspendedForRecording
        lock.unlock()
        if isSuspended {
            return Unmanaged.passUnretained(event)
        }

        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        let now = ProcessInfo.processInfo.systemUptime

        switch type {
        case .flagsChanged:
            lock.lock()
            let currentTrigger = trigger
            switch currentTrigger {
            case .bareModifier(let configured):
                guard keyCode == configured.keyCode else {
                    lock.unlock()
                    return Unmanaged.passUnretained(event)
                }
                let isDown = configured.isDown(in: event.flags)
                guard isDown != keyIsDown else {
                    lock.unlock()
                    return Unmanaged.passUnretained(event)
                }
                keyIsDown = isDown
                let fx = processor.handle(isDown ? .hotkeyDown : .hotkeyUp, at: now)
                lock.unlock()
                apply(fx)
                return nil // consume: this key is ours

            case .chord:
                let decision = chordTracker.handleFlagsChanged(flags: event.flags)
                if decision == .dictationChordUp {
                    let fx = processor.handle(.hotkeyUp, at: now)
                    lock.unlock()
                    apply(fx)
                    return Unmanaged.passUnretained(event)
                }
                lock.unlock()
                return Unmanaged.passUnretained(event)
            }

        case .keyDown:
            // Our own synthetic events (the InsertionEngine's ⌘V) are tagged with a
            // magic userData value and must never feed the grammar.
            guard event.getIntegerValueField(.eventSourceUserData) != SyntheticEventTag.magic else {
                return Unmanaged.passUnretained(event)
            }
            let isAutorepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0

            lock.lock()
            // Custom dictation chords and global action shortcuts are matched first
            // and consumed (including autorepeats) so they never leak characters
            // (e.g., non-breaking space on ⌥Space) into the focused application.
            let chordDecision = chordTracker.handleKeyDown(
                keyCode: keyCode,
                flags: event.flags,
                isAutorepeat: isAutorepeat
            )
            switch chordDecision {
            case .consumeOnly:
                lock.unlock()
                return nil
            case .dictationChordDown:
                let fx = processor.handle(.hotkeyDown, at: now)
                lock.unlock()
                apply(fx)
                return nil
            case .triggerAction(let action):
                lock.unlock()
                onGlobalAction?(action)
                return nil
            case .dictationChordUp:
                let fx = processor.handle(.hotkeyUp, at: now)
                lock.unlock()
                apply(fx)
                return nil
            case .passThrough:
                break
            }

            // Autorepeats are echoes, not intent: a key held down before the
            // session started must not abort it, and repeated Space/Esc must not
            // re-fire gestures (audit #14).
            guard !isAutorepeat else {
                lock.unlock()
                return Unmanaged.passUnretained(event)
            }
            // Space while a bare-modifier dictation key is physically held = hands-free lock.
            // Timing-free by construction — both keys are simply down together.
            if case .bareModifier = trigger, keyCode == 49, processor.isKeyHeld {
                let fx = processor.handle(.spaceLock, at: now)
                lock.unlock()
                apply(fx)
                return nil // the Space is a gesture, not typing
            }
            // Esc cancels grammar sessions AND externally-tracked ones
            // (in-flight transcription, UI-started hands-free).
            if keyCode == 53, externalSessionActive, !processor.isSessionActive {
                lock.unlock()
                onIntent?(.cancel)
                return nil
            }
            guard processor.isSessionActive else {
                lock.unlock()
                return Unmanaged.passUnretained(event)
            }
            if keyCode == 53 { // Esc
                let fx = processor.handle(.escDown, at: now)
                lock.unlock()
                apply(fx)
                return nil // consume Esc only while dictating
            }
            let fx = processor.handle(.otherKeyDown, at: now)
            lock.unlock()
            apply(fx)
            return Unmanaged.passUnretained(event) // typing passes through

        case .keyUp:
            guard event.getIntegerValueField(.eventSourceUserData) != SyntheticEventTag.magic else {
                return Unmanaged.passUnretained(event)
            }
            lock.lock()
            let decision = chordTracker.handleKeyUp(keyCode: keyCode)
            switch decision {
            case .dictationChordUp:
                let fx = processor.handle(.hotkeyUp, at: now)
                lock.unlock()
                apply(fx)
                return nil // consume keyUp of custom dictation chord
            case .consumeOnly:
                lock.unlock()
                return nil // consume keyUp of suppressed global shortcut / chord
            default:
                lock.unlock()
                return Unmanaged.passUnretained(event)
            }

        default:
            return Unmanaged.passUnretained(event)
        }
    }

    private func apply(_ fx: HotkeyProcessor.Effects) {
        // Timer lifecycle is confined to timerQueue — apply() runs on the tap
        // thread AND the timer queue, and unsynchronized DispatchSourceTimer
        // mutation is a crash (audit L17).
        if fx.disarmTimer || fx.armTimer != nil {
            let delay = fx.armTimer
            timerQueue.async { [weak self] in
                guard let self else { return }
                self.doubleTapTimer?.cancel()
                self.doubleTapTimer = nil
                guard let delay else { return }
                let timer = DispatchSource.makeTimerSource(queue: self.timerQueue)
                timer.schedule(deadline: .now() + delay)
                timer.setEventHandler { [weak self] in
                    guard let self else { return }
                    self.lock.lock()
                    let fx = self.processor.handle(.doubleTapTimeout, at: ProcessInfo.processInfo.systemUptime)
                    self.lock.unlock()
                    self.apply(fx)
                }
                timer.resume()
                self.doubleTapTimer = timer
            }
        }
        for intent in fx.intents {
            onIntent?(intent)
        }
    }

    // MARK: - Health polling

    private func startHealthTimer() {
        timerQueue.async { [weak self] in
            guard let self else { return }
            self.healthTimer?.cancel()
            let timer = DispatchSource.makeTimerSource(queue: self.timerQueue)
            // 30s interval + 5s leeway avoids 12 idle CPU wakeups/minute while
            // still backing up the instant tapDisabledBy* callbacks and wake checks.
            timer.schedule(deadline: .now() + 30, repeating: 30, leeway: .seconds(5))
            timer.setEventHandler { [weak self] in
                self?.ensureEnabled()
            }
            timer.resume()
            self.healthTimer = timer
        }
    }
}
