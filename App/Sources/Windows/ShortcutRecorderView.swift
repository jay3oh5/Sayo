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
import SwiftUI
import JotCore

extension Notification.Name {
    static let jotShortcutRecordingChanged = Notification.Name("com.jay3oh5.sayo.shortcut-recording-changed")
}

/// Ensures only one `ShortcutRecorderRow` records at a time and suspends the
/// global `EventTapEngine` while recording so existing chords can be re-recorded.
@MainActor
private final class ShortcutRecorderCoordinator {
    static let shared = ShortcutRecorderCoordinator()
    private var activeID: UUID?
    private var stopActive: (() -> Void)?

    func begin(id: UUID, stop: @escaping () -> Void) {
        if let activeID, activeID != id {
            stopActive?()
        }
        activeID = id
        stopActive = stop
        NotificationCenter.default.post(name: .jotShortcutRecordingChanged, object: true)
    }

    func end(id: UUID) {
        guard activeID == id else { return }
        activeID = nil
        stopActive = nil
        NotificationCenter.default.post(name: .jotShortcutRecordingChanged, object: false)
    }
}

/// Native macOS shortcut recorder row with live key capture, duplicate prevention,
/// and reserved/system-conflict warnings (e.g., ⌘Space, ⌥Space, ⌘⇥).
struct ShortcutRecorderRow: View {
    let title: String
    let placeholder: String
    @Binding var shortcut: GlobalShortcut?
    let otherShortcuts: () -> [(label: String, shortcut: GlobalShortcut)]
    let onCommit: (GlobalShortcut?) -> Void

    @State private var recorderID = UUID()
    @State private var isRecording = false
    @State private var monitor: Any?
    @State private var feedback: ShortcutConflictWarning?
    @Environment(\.colorScheme) private var scheme
    private var grad: CGFloat { scheme == .dark ? 25 : 0 }

    private var activeWarning: ShortcutConflictWarning? {
        if let feedback { return feedback }
        guard let shortcut else { return nil }
        return SystemShortcutAdvisor.evaluate(shortcut, existingShortcuts: otherShortcuts())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: JotUI.Spacing.xs) {
                Text(title)
                    .font(JotUI.TypeScale.body(grad: grad))
                Spacer()
                Button {
                    if isRecording {
                        stopRecording()
                    } else {
                        startRecording()
                    }
                } label: {
                    Text(buttonLabel)
                        .font(JotUI.TypeScale.code)
                        .foregroundStyle(isRecording ? JotUI.Colors.primary : (shortcut == nil ? .secondary : JotUI.Colors.onSurface))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(
                            RoundedRectangle(cornerRadius: 6)
                                .fill(isRecording ? JotUI.Colors.primaryContainer.opacity(0.6) : JotUI.Colors.surfaceContainer)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .strokeBorder(isRecording ? JotUI.Colors.primary : JotUI.Colors.outlineVariant, lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isRecording ? "Listening for \(title) shortcut" : "\(title) shortcut")
                .accessibilityValue(isRecording ? "Listening" : (shortcut?.displayName ?? placeholder))
                .accessibilityHint(
                    isRecording
                        ? "Press a key combination with Command, Option, or Control, Backspace to clear, or Escape to cancel"
                        : "Activate to record a keyboard shortcut"
                )

                if shortcut != nil && !isRecording {
                    Button {
                        shortcut = nil
                        feedback = nil
                        onCommit(nil)
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Clear shortcut")
                    .accessibilityLabel("Clear \(title) shortcut")
                }
            }

            if let warning = activeWarning {
                Label(
                    warning.message,
                    systemImage: warning.severity == .error ? "xmark.circle.fill" : "exclamationmark.triangle.fill"
                )
                .font(JotUI.TypeScale.labelSmall(grad: grad))
                .foregroundStyle(warning.severity == .error ? JotUI.Colors.error : Color(nsColor: .systemOrange))
            }
        }
        .onDisappear {
            stopRecording()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            if isRecording {
                stopRecording()
            }
        }
    }

    private var buttonLabel: String {
        if isRecording { return "Press shortcut…" }
        return shortcut?.displayName ?? placeholder
    }

    private func startRecording() {
        stopRecording()
        feedback = nil
        isRecording = true
        ShortcutRecorderCoordinator.shared.begin(id: recorderID) {
            stopRecording()
        }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let keyCode = Int64(event.keyCode)
            // Esc cancels recording without modifying the current binding.
            if keyCode == 53 {
                stopRecording()
                return nil
            }
            // Bare Backspace/Delete clears the binding.
            let cgFlags = Self.cgFlags(from: event.modifierFlags)
            let normalizedMods = GlobalShortcut.normalizedModifiers(from: cgFlags)
            if (keyCode == 51 || keyCode == 117) && normalizedMods == 0 {
                shortcut = nil
                feedback = nil
                onCommit(nil)
                stopRecording()
                return nil
            }

            let candidate = GlobalShortcut(keyCode: keyCode, modifiers: normalizedMods)
            let advice = SystemShortcutAdvisor.evaluate(candidate, existingShortcuts: otherShortcuts())
            if advice?.severity == .error {
                feedback = advice
                return nil
            }

            shortcut = candidate
            feedback = advice
            onCommit(candidate)
            stopRecording()
            return nil
        }
    }

    private func stopRecording() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
        isRecording = false
        ShortcutRecorderCoordinator.shared.end(id: recorderID)
    }

    private static func cgFlags(from flags: NSEvent.ModifierFlags) -> CGEventFlags {
        var result: CGEventFlags = []
        if flags.contains(.command) { result.insert(.maskCommand) }
        if flags.contains(.option) { result.insert(.maskAlternate) }
        if flags.contains(.control) { result.insert(.maskControl) }
        if flags.contains(.shift) { result.insert(.maskShift) }
        return result
    }
}
