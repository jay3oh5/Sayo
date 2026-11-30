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
import CoreAudio
import JotCore

/// Owns the NSStatusItem. Plain NSStatusItem (not MenuBarExtra) so the icon can be
/// animated per state: listening = equalizer bars, processing = sequential pulse.
/// Template-only rendering (menu bar convention; macOS shows its own mic dot).
final class StatusItemController: NSObject {
    enum VisualState {
        case idle
        case listening
        case processing
        case attention // permission missing / key invalid
    }

    private let statusItem: NSStatusItem
    private let onOpenHistory: () -> Void
    private let onPasteLast: () -> Void
    private let onOpenModes: () -> Void
    private let onOpenSettings: () -> Void
    private let onStartHandsFree: () -> Void
    private let onStopHandsFree: () -> Void
    private let onOpenAbout: () -> Void
    private let isRecordingProvider: () -> Bool
    private let canPasteLastProvider: () -> Bool
    private var animationTimer: Timer?
    private var frameIndex = 0
    private var state: VisualState = .idle
    private var baseStatusText = "Starting up…"

    init(
        onOpenHistory: @escaping () -> Void,
        onPasteLast: @escaping () -> Void,
        onOpenModes: @escaping () -> Void,
        onOpenSettings: @escaping () -> Void,
        onStartHandsFree: @escaping () -> Void,
        onStopHandsFree: @escaping () -> Void,
        onOpenAbout: @escaping () -> Void,
        isRecording: @escaping () -> Bool,
        canPasteLast: @escaping () -> Bool
    ) {
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        self.onOpenHistory = onOpenHistory
        self.onPasteLast = onPasteLast
        self.onOpenModes = onOpenModes
        self.onOpenSettings = onOpenSettings
        self.onStartHandsFree = onStartHandsFree
        self.onStopHandsFree = onStopHandsFree
        self.onOpenAbout = onOpenAbout
        self.isRecordingProvider = isRecording
        self.canPasteLastProvider = canPasteLast
        super.init()

        statusItem.button?.image = Self.idleGlyph
        statusItem.button?.toolTip = "Sayo — Ready"
        statusItem.button?.setAccessibilityLabel("Sayo")
        statusItem.button?.setAccessibilityValue("Ready")
        statusItem.menu = makeMenu()
    }

    func setState(_ newState: VisualState) {
        guard newState != state else { return }
        state = newState
        animationTimer?.invalidate()
        animationTimer = nil
        frameIndex = 0

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        switch newState {
        case .idle:
            statusItem.button?.image = Self.idleGlyph
            statusItem.button?.toolTip = "Sayo — Ready"
            statusItem.button?.setAccessibilityValue("Ready")
            grantAccessibilityItem?.isHidden = true
        case .attention:
            statusItem.button?.image = Self.attentionGlyph
            statusItem.button?.toolTip = "Sayo — Attention needed"
            statusItem.button?.setAccessibilityValue("Attention needed")
            grantAccessibilityItem?.isHidden = AXIsProcessTrusted()
        case .listening:
            grantAccessibilityItem?.isHidden = true
            statusItem.button?.toolTip = "Sayo — Listening"
            statusItem.button?.setAccessibilityValue("Listening")
            if reduceMotion {
                statusItem.button?.image = Self.listeningGlyphs[0]
            } else {
                animationTimer = Timer.scheduledTimer(withTimeInterval: 0.12, repeats: true) { [weak self] _ in
                    self?.tickAnimation()
                }
                tickAnimation()
            }
        case .processing:
            grantAccessibilityItem?.isHidden = true
            statusItem.button?.toolTip = "Sayo — Processing"
            statusItem.button?.setAccessibilityValue("Processing")
            if reduceMotion {
                statusItem.button?.image = Self.processingGlyphs[0]
            } else {
                animationTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                    self?.tickAnimation()
                }
                tickAnimation()
            }
        }
        refreshStatusLineTitle()
    }

    private func tickAnimation() {
        frameIndex += 1
        switch state {
        case .listening:
            statusItem.button?.image = Self.listeningGlyphs[frameIndex % Self.listeningGlyphs.count]
        case .processing:
            statusItem.button?.image = Self.processingGlyphs[frameIndex % Self.processingGlyphs.count]
        default:
            statusItem.button?.image = Self.idleGlyph
        }
    }

    // MARK: - Pre-rendered template glyphs (original mark: pill outline + 3 waveform bars)

    private static let idleBars: [CGFloat] = [3.5, 6, 3.5]
    private static let listeningFrames: [[CGFloat]] = [
        [3, 6.5, 4], [5, 4, 6], [6.5, 5.5, 3.5], [4, 7, 5], [3.5, 5, 6.5],
    ]
    private static let processingFrames: [[CGFloat]] = [
        [6, 4, 4], [4, 6, 4], [4, 4, 6], [4, 6, 4],
    ]

    private static let idleGlyph: NSImage = glyph(barHeights: idleBars, dimmed: false)
    private static let attentionGlyph: NSImage = glyph(barHeights: idleBars, dimmed: true)
    private static let listeningGlyphs: [NSImage] = listeningFrames.map { glyph(barHeights: $0, dimmed: false) }
    private static let processingGlyphs: [NSImage] = processingFrames.map { glyph(barHeights: $0, dimmed: false) }

    private static func glyph(barHeights: [CGFloat], dimmed: Bool) -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: false) { _ in
            let alpha: CGFloat = dimmed ? 0.4 : 1.0
            let pill = NSBezierPath(
                roundedRect: NSRect(x: 1, y: 3.5, width: 16, height: 11),
                xRadius: 5.5, yRadius: 5.5
            )
            pill.lineWidth = 1.5
            NSColor.black.withAlphaComponent(alpha).setStroke()
            pill.stroke()

            let barWidth: CGFloat = 1.8
            let xs: [CGFloat] = [5.1, 8.1, 11.1]
            for (x, height) in zip(xs, barHeights) {
                let bar = NSBezierPath(
                    roundedRect: NSRect(x: x, y: 9 - height / 2, width: barWidth, height: height),
                    xRadius: barWidth / 2, yRadius: barWidth / 2
                )
                NSColor.black.withAlphaComponent(alpha).setFill()
                bar.fill()
            }
            return true
        }
        image.isTemplate = true
        return image
    }

    // MARK: - Menu

    private var statusLine: NSMenuItem?
    private var grantAccessibilityItem: NSMenuItem?
    private var handsFreeItem: NSMenuItem?
    private var pasteLastItem: NSMenuItem?

    func setStatusLine(_ text: String) {
        baseStatusText = text
        refreshStatusLineTitle()
    }

    private func refreshStatusLineTitle() {
        switch state {
        case .listening:
            statusLine?.title = "Listening…"
        case .processing:
            statusLine?.title = "Transcribing…"
        case .idle, .attention:
            statusLine?.title = baseStatusText
        }
    }

    private func makeMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self

        let status = NSMenuItem(title: "Starting up…", action: nil, keyEquivalent: "")
        status.isEnabled = false
        statusLine = status
        menu.addItem(status)

        let grantAccessibility = NSMenuItem(
            title: "Open Accessibility Settings…",
            action: #selector(openAccessibilitySettings),
            keyEquivalent: ""
        )
        grantAccessibility.target = self
        grantAccessibility.isHidden = AXIsProcessTrusted()
        grantAccessibilityItem = grantAccessibility
        menu.addItem(grantAccessibility)

        menu.addItem(.separator())

        let handsFree = NSMenuItem(title: "Start Hands-Free Dictation", action: #selector(toggleHandsFree), keyEquivalent: "")
        handsFree.target = self
        handsFreeItem = handsFree
        menu.addItem(handsFree)

        let pasteLast = NSMenuItem(title: "Paste Last Transcript", action: #selector(pasteLastTranscript), keyEquivalent: "")
        pasteLast.target = self
        pasteLastItem = pasteLast
        menu.addItem(pasteLast)

        let history = NSMenuItem(title: "History…", action: #selector(openHistory), keyEquivalent: "")
        history.target = self
        menu.addItem(history)

        menu.addItem(.separator())

        let modeItem = NSMenuItem(title: "Writing Mode", action: nil, keyEquivalent: "")
        let modeMenu = NSMenu(title: "Writing Mode")
        modeMenu.delegate = self
        modeItem.submenu = modeMenu
        menu.addItem(modeItem)

        // Which mic Sayo hears through — moves the SYSTEM default input, exactly
        // like Control Center, so AirPods vs built-in is one click (dogfood).
        let micItem = NSMenuItem(title: "Microphone", action: nil, keyEquivalent: "")
        let micMenu = NSMenu(title: "Microphone")
        micMenu.delegate = self
        micItem.submenu = micMenu
        menu.addItem(micItem)

        let settings = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)

        menu.addItem(.separator())

        let about = NSMenuItem(title: "About Sayo", action: #selector(openAbout), keyEquivalent: "")
        about.target = self
        menu.addItem(about)

        let quit = NSMenuItem(title: "Quit Sayo", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)

        return menu
    }

    @objc private func openHistory() {
        onOpenHistory()
    }

    @objc private func openSettings() {
        onOpenSettings()
    }

    @objc private func toggleHandsFree() {
        if isRecordingProvider() {
            onStopHandsFree()
        } else {
            onStartHandsFree()
        }
    }

    @objc private func pasteLastTranscript() {
        onPasteLast()
    }

    @objc private func openAbout() {
        onOpenAbout()
    }

    @objc private func openAccessibilitySettings() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openModes() {
        onOpenModes()
    }

    @objc private func selectAutoMode() {
        SettingsStore().setActiveModeID(nil)
    }

    @objc private func selectWritingMode(_ sender: NSMenuItem) {
        guard let modeID = sender.representedObject as? String else { return }
        SettingsStore().setActiveModeID(modeID)
    }

    @objc private func selectSystemDefaultMic() {
        SettingsStore().promoteMicrophoneToTop(uid: nil, connectedDevices: AudioInputDevices.list())
    }

    @objc private func selectMicrophone(_ sender: NSMenuItem) {
        guard let uid = sender.representedObject as? String else { return }
        SettingsStore().promoteMicrophoneToTop(uid: uid, connectedDevices: AudioInputDevices.list())
        if !AudioInputDevices.isBluetooth(uid: uid) {
            AudioInputDevices.setDefault(uid: uid)
        }
    }
}

extension StatusItemController: NSMenuDelegate {
    /// Validate dynamic main-menu items and rebuild Writing Mode and Microphone submenus each open.
    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === statusItem.menu {
            refreshStatusLineTitle()
            let recording = isRecordingProvider()
            handsFreeItem?.title = recording ? "Stop Dictation" : "Start Hands-Free Dictation"
            handsFreeItem?.isEnabled = recording || state != .processing
            if let shortcut = SettingsStore().pasteLastShortcut {
                pasteLastItem?.title = "Paste Last Transcript (\(shortcut.displayName))"
            } else {
                pasteLastItem?.title = "Paste Last Transcript"
            }
            pasteLastItem?.isEnabled = canPasteLastProvider()
            return
        }
        if menu.title == "Writing Mode" {
            rebuildWritingModeMenu(menu)
            return
        }
        guard menu.title == "Microphone" else { return }
        menu.removeAllItems()
        let settings = SettingsStore()
        let devices = AudioInputDevices.list()
        let resolved = settings.resolveMicrophone(connectedDevices: devices)
        let currentSystemName = AudioInputDevices.currentDefaultName() ?? "Default"

        let systemItem = NSMenuItem(
            title: "System Default (\(currentSystemName))",
            action: #selector(selectSystemDefaultMic),
            keyEquivalent: ""
        )
        systemItem.target = self
        systemItem.state = (resolved == .systemDefault) ? .on : .off
        menu.addItem(systemItem)

        menu.addItem(.separator())

        if devices.isEmpty {
            let none = NSMenuItem(title: "No microphones found", action: nil, keyEquivalent: "")
            none.isEnabled = false
            menu.addItem(none)
            return
        }
        for device in devices {
            let item = NSMenuItem(title: device.displayName, action: #selector(selectMicrophone(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = device.uid
            item.state = (resolved.targetDeviceUID == device.uid) ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let note = NSMenuItem(
            title: resolved == .systemDefault
                ? "Uses your Mac's default microphone"
                : "Priority #1 — manage order in Settings → Dictation",
            action: nil,
            keyEquivalent: ""
        )
        note.isEnabled = false
        menu.addItem(note)
    }

    private func rebuildWritingModeMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        let activeModeID = SettingsStore().activeModeID
        let modes = ModeStore().modes()

        let autoItem = NSMenuItem(
            title: "Auto (Match active app)",
            action: #selector(selectAutoMode),
            keyEquivalent: ""
        )
        autoItem.target = self
        autoItem.state = (activeModeID == nil) ? .on : .off
        menu.addItem(autoItem)

        menu.addItem(.separator())

        for mode in modes {
            let item = NSMenuItem(
                title: mode.name,
                action: #selector(selectWritingMode(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = mode.id
            item.state = (activeModeID == mode.id) ? .on : .off
            menu.addItem(item)
        }

        menu.addItem(.separator())

        let manage = NSMenuItem(title: "Manage Modes…", action: #selector(openModes), keyEquivalent: "")
        manage.target = self
        menu.addItem(manage)
    }
}
