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
import SwiftUI
import JotCore

/// Owns the non-activating NSPanel that hosts the pill. Fixed-size panel; the pill
/// animates its own bounds inside (avoids NSWindow frame-animation jank).
/// The panel never becomes key except transiently for the locked-state stop button.
@MainActor
final class PillHUDController {
    let model = PillModel()
    private let panel: NSPanel
    private var stateBag: AnyCancellable?
    private var isShown = false

    init() {
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 96),
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.acceptsMouseMovedEvents = true
        panel.ignoresMouseEvents = true
        panel.contentView = NSHostingView(
            rootView: PillRootView(model: model)
        )
        reposition()

        stateBag = model.$state
            .removeDuplicates()
            .sink { [weak self] newState in
                self?.syncPanelInteractivity(for: newState)
                self?.announceIfVoiceOverActive(newState)
            }
    }

    func show() {
        isShown = true
        reposition()
        syncPanelInteractivity(for: model.state)
    }

    /// Called at each session start so the pill follows the display the user is
    /// actually dictating on (audit L14 — it used to stick to the launch screen).
    func repositionToActiveScreen() {
        reposition()
    }

    func hide() {
        isShown = false
        panel.ignoresMouseEvents = true
        panel.orderOut(nil)
    }

    /// Ensures the `.screenSaver`-level panel never intercepts clicks/hovers or
    /// wastes WindowServer compositing when hidden or displaying non-interactive UI.
    private func syncPanelInteractivity(for state: PillState) {
        guard isShown else { return }
        switch state {
        case .hidden:
            panel.ignoresMouseEvents = true
            panel.orderOut(nil)
        case .idleDot, .listening(locked: true):
            panel.ignoresMouseEvents = false
            panel.orderFrontRegardless()
        case .listening(locked: false), .processing, .success, .notice, .error:
            panel.ignoresMouseEvents = true
            panel.orderFrontRegardless()
        }
    }

    /// Non-activating HUD panels never receive VoiceOver focus, so post explicit
    /// accessibility announcements for critical status changes.
    private func announceIfVoiceOverActive(_ state: PillState) {
        guard NSWorkspace.shared.isVoiceOverEnabled else { return }
        let message: String?
        switch state {
        case .listening(locked: true):
            message = "Hands-free dictation locked"
        case .notice(let text):
            message = text
        case .error(let text):
            message = "Error: \(text)"
        case .success(let words):
            message = words.map { "Inserted \($0) words" } ?? "Text inserted"
        case .hidden, .idleDot, .listening(locked: false), .processing:
            message = nil
        }
        guard let message, !message.isEmpty else { return }
        NSAccessibility.post(
            element: NSApp as Any,
            notification: .announcementRequested,
            userInfo: [
                .announcement: message,
                .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ]
        )
    }

    /// Positions the pill according to `SettingsStore().pillPlacement`:
    /// - `.bottomCenter` / `.topCenter`: anchored to the screen hosting the focused window.
    /// - `.nearMousePointer`: anchored near `NSEvent.mouseLocation` (mouse pointer, not text caret)
    ///   and clamped safely inside that screen's `visibleFrame`.
    /// Called at session start or when the placement setting changes — never jumps mid-session.
    private func reposition() {
        let placement = SettingsStore().pillPlacement
        let margin: CGFloat = 8

        switch placement {
        case .bottomCenter:
            guard let screen = focusedOrFallbackScreen() else { return }
            let frame = screen.visibleFrame
            panel.setFrameOrigin(NSPoint(
                x: frame.midX - panel.frame.width / 2,
                y: frame.minY + 16
            ))

        case .topCenter:
            guard let screen = focusedOrFallbackScreen() else { return }
            let frame = screen.visibleFrame
            // PillRootView anchors the pill near the bottom of the 96pt panel,
            // so offsetting from frame.maxY keeps the visible pill ~12pt below the menu bar.
            let targetY = min(frame.maxY - panel.frame.height + 24, frame.maxY - 64)
            let clampedY = max(frame.minY + margin, targetY)
            panel.setFrameOrigin(NSPoint(
                x: frame.midX - panel.frame.width / 2,
                y: clampedY
            ))

        case .nearMousePointer:
            let mouse = NSEvent.mouseLocation
            let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) })
                ?? focusedOrFallbackScreen()
            guard let screen else { return }
            let frame = screen.visibleFrame
            let minX = frame.minX + margin
            let maxX = max(minX, frame.maxX - panel.frame.width - margin)
            let x = min(maxX, max(minX, mouse.x - panel.frame.width / 2))

            // Prefer just below the mouse pointer; flip above if too close to the bottom edge.
            let belowY = mouse.y - 62
            let aboveY = mouse.y + 16
            let preferredY = (belowY >= frame.minY + margin) ? belowY : aboveY
            let minY = frame.minY + margin
            let maxY = max(minY, frame.maxY - panel.frame.height - margin)
            let y = min(maxY, max(minY, preferredY))
            panel.setFrameOrigin(NSPoint(x: x, y: y))
        }
    }

    private func focusedOrFallbackScreen() -> NSScreen? {
        Self.screenOfFocusedWindow()
            ?? NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
            ?? NSScreen.main
    }

    /// Screen hosting the frontmost app's front window, via the window list —
    /// a local syscall, never an AX round-trip into the target app. The AX
    /// version could block ~100ms per attribute on a busy app, and this runs
    /// on the key-press path where the pill must appear instantly (dogfood).
    private static func screenOfFocusedWindow() -> NSScreen? {
        // Single-display early-out: skips synchronous WindowServer IPC completely.
        if NSScreen.screens.count <= 1 {
            return NSScreen.screens.first
        }
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        // The list is front-to-back; the first normal-layer window owned by the
        // frontmost app is its focused/front window.
        guard let info = windows.first(where: {
            ($0[kCGWindowOwnerPID as String] as? pid_t) == pid
                && (($0[kCGWindowLayer as String] as? Int) ?? 1) == 0
        }), let bounds = info[kCGWindowBounds as String] as? [String: CGFloat] else {
            return nil
        }
        let midX = (bounds["X"] ?? 0) + (bounds["Width"] ?? 0) / 2
        let midY = (bounds["Y"] ?? 0) + (bounds["Height"] ?? 0) / 2
        // Window-list coords are top-left-origin global; flip into Cocoa space.
        guard let primary = NSScreen.screens.first else { return nil }
        let cocoaPoint = NSPoint(x: midX, y: primary.frame.maxY - midY)
        return NSScreen.screens.first(where: { $0.frame.contains(cocoaPoint) })
    }
}

private struct PillRootView: View {
    @ObservedObject var model: PillModel

    var body: some View {
        VStack {
            Spacer(minLength: 0)
            PillView(model: model)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .padding(.bottom, 8)
    }
}
