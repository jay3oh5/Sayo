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
import AVFoundation
import CoreAudio
import JotCore
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Local 10-second microphone test controller

/// Records up to 10 seconds to a private temporary CAF file via Sayo's
/// crash-safe `AudioCaptureEngine` (preserving the system-default capture
/// invariant — never hardware-pinning `AVAudioEngine`), plays it back locally,
/// and deletes the temporary file on completion, cancellation, or teardown.
@MainActor
final class MicTestController: ObservableObject {
    enum Phase: Equatable {
        case idle
        case recording(remainingSeconds: Int)
        case playing
    }

    static let maxDuration: TimeInterval = 10.0

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var inputLevel: Float = 0
    @Published private(set) var playbackProgress: Double = 0
    @Published private(set) var errorMessage: String?

    private var captureEngine: AudioCaptureEngine?
    private var audioPlayer: AVAudioPlayer?
    private var playbackDelegate: MicTestPlaybackDelegate?
    private var countdownTask: Task<Void, Never>?
    private var playbackTimer: Timer?
    private var tempFileURL: URL?
    private var previousSystemDeviceUID: String?
    private var isStarting = false

    var isBusy: Bool { phase != .idle || isStarting }

    func toggle() {
        switch phase {
        case .idle:
            guard !isStarting else { return }
            isStarting = true
            Task { @MainActor in
                await startRecording()
            }
        case .recording:
            Task { @MainActor in
                await stopRecordingAndPlayBack()
            }
        case .playing:
            stopAndCleanup()
        }
    }

    func stopAndCleanup() {
        isStarting = false
        countdownTask?.cancel()
        countdownTask = nil
        playbackTimer?.invalidate()
        playbackTimer = nil

        audioPlayer?.stop()
        audioPlayer = nil
        playbackDelegate = nil

        if let engine = captureEngine {
            captureEngine = nil
            engine.cancel()
        }

        restorePreviousMicIfNeeded()
        removeTempFile()

        inputLevel = 0
        playbackProgress = 0
        phase = .idle
    }

    private func startRecording() async {
        defer { isStarting = false }
        errorMessage = nil

        guard await ensureMicrophonePermission() else {
            errorMessage = "Allow microphone access in System Settings → Privacy & Security to test your mic."
            phase = .idle
            return
        }
        guard isStarting else { return }

        // Apply highest-priority connected mic via system default (no AUHAL pinning).
        let settings = SettingsStore()
        if let target = settings.resolveActiveMicrophoneID(),
           let currentUID = AudioInputDevices.currentDefaultUID(),
           currentUID != target.uid {
            previousSystemDeviceUID = currentUID
            AudioInputDevices.setDefault(id: target.id)
            // Let CoreAudio settle the route before AudioCaptureEngine opens inputNode.
            try? await Task.sleep(nanoseconds: 120_000_000)
        }
        guard isStarting else {
            restorePreviousMicIfNeeded()
            return
        }

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("sayo-mic-test-\(UUID().uuidString).caf")
        tempFileURL = url

        let engine = AudioCaptureEngine()
        engine.onLevel = { [weak self] level in
            Task { @MainActor [weak self] in
                guard let self, case .recording = self.phase else { return }
                // Light smoothing for the inline level meter.
                self.inputLevel = max(level, self.inputLevel * 0.72)
            }
        }
        engine.onEngineDied = { [weak self] message in
            Task { @MainActor [weak self] in
                self?.stopAndCleanup()
                self?.errorMessage = message
            }
        }

        do {
            captureEngine = engine
            try await engine.start(writingTo: url, pcmSink: nil)
        } catch {
            Log.audio.error("MicTestController: capture start failed: \(String(describing: error), privacy: .public)")
            stopAndCleanup()
            errorMessage = "Could not start microphone test — check that your mic is connected."
            return
        }
        guard isStarting, captureEngine === engine else {
            engine.cancel()
            restorePreviousMicIfNeeded()
            removeTempFile()
            return
        }

        let startedAt = Date()
        phase = .recording(remainingSeconds: Int(Self.maxDuration))

        countdownTask?.cancel()
        countdownTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 100_000_000)
                guard !Task.isCancelled, let self, case .recording = self.phase else { break }
                let elapsed = Date().timeIntervalSince(startedAt)
                if elapsed >= Self.maxDuration {
                    await self.stopRecordingAndPlayBack()
                    break
                }
                let remaining = max(1, Int(ceil(Self.maxDuration - elapsed)))
                if case .recording(let current) = self.phase, current != remaining {
                    self.phase = .recording(remainingSeconds: remaining)
                }
            }
        }
    }

    private func stopRecordingAndPlayBack() async {
        countdownTask?.cancel()
        countdownTask = nil

        guard let engine = captureEngine else {
            stopAndCleanup()
            return
        }
        captureEngine = nil

        let result = await engine.stop()
        restorePreviousMicIfNeeded()
        inputLevel = 0

        guard let url = tempFileURL,
              result.framesWritten > 0,
              FileManager.default.fileExists(atPath: url.path) else {
            removeTempFile()
            phase = .idle
            errorMessage = "No audio was captured — check your microphone volume."
            return
        }

        do {
            let player = try AVAudioPlayer(contentsOf: url)
            let delegate = MicTestPlaybackDelegate { [weak self] in
                Task { @MainActor [weak self] in
                    self?.stopAndCleanup()
                }
            }
            player.delegate = delegate
            player.prepareToPlay()
            guard player.play() else {
                removeTempFile()
                phase = .idle
                errorMessage = "Could not play back the test recording."
                return
            }

            audioPlayer = player
            playbackDelegate = delegate
            playbackProgress = 0
            phase = .playing

            playbackTimer?.invalidate()
            playbackTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, let player = self.audioPlayer, player.duration > 0 else { return }
                    self.playbackProgress = min(1, max(0, player.currentTime / player.duration))
                }
            }
        } catch {
            Log.audio.error("MicTestController: playback failed: \(error.localizedDescription, privacy: .public)")
            removeTempFile()
            phase = .idle
            errorMessage = "Could not play back the test recording."
        }
    }

    private func ensureMicrophonePermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    private func restorePreviousMicIfNeeded() {
        guard let previousUID = previousSystemDeviceUID else { return }
        previousSystemDeviceUID = nil
        AudioInputDevices.setDefault(uid: previousUID)
    }

    private func removeTempFile() {
        guard let url = tempFileURL else { return }
        tempFileURL = nil
        try? FileManager.default.removeItem(at: url)
    }

    deinit {
        countdownTask?.cancel()
        playbackTimer?.invalidate()
        audioPlayer?.stop()
        captureEngine?.cancel()
        if let previousUID = previousSystemDeviceUID {
            AudioInputDevices.setDefault(uid: previousUID)
        }
        if let url = tempFileURL {
            try? FileManager.default.removeItem(at: url)
        }
    }
}

private final class MicTestPlaybackDelegate: NSObject, AVAudioPlayerDelegate {
    private let onFinish: () -> Void

    init(onFinish: @escaping () -> Void) {
        self.onFinish = onFinish
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        onFinish()
    }

    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        onFinish()
    }
}

// MARK: - Priority-Ordered Microphone Card

struct MicrophonePriorityCard: View {
    @Binding var entries: [MicPriorityEntry]
    let connectedUIDs: Set<String>
    let activeEntryID: String
    let onRefresh: () -> Void
    let onPersistOrder: ([MicPriorityEntry]) -> Void

    @State private var draggingUID: String?
    @State private var hoveringRefresh = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: JotUI.Spacing.s) {
            header
            priorityList
        }
        .padding(.vertical, 2)
    }

    private var header: some View {
        HStack(alignment: .top, spacing: JotUI.Spacing.s) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Microphone")
                    .font(JotUI.TypeScale.title())
                    .foregroundStyle(JotUI.Colors.onSurface)
                Text("Voice input uses the first connected microphone in this list.")
                    .font(JotUI.TypeScale.label())
                    .foregroundStyle(JotUI.Colors.onSurfaceVariant)
            }
            Spacer(minLength: JotUI.Spacing.s)
            Button(action: onRefresh) {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(JotUI.Colors.onSurface)
                    .frame(width: 30, height: 30)
                    .background(
                        RoundedRectangle(cornerRadius: JotUI.Radius.small)
                            .fill(hoveringRefresh
                                  ? Color.primary.opacity(JotUI.StateLayer.hover)
                                  : JotUI.Colors.surfaceContainer.opacity(0.65))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: JotUI.Radius.small)
                            .stroke(JotUI.Colors.outlineVariant.opacity(0.55), lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)
            .onHover { hoveringRefresh = $0 }
            .help("Refresh microphones")
            .accessibilityLabel("Refresh microphones")
            .accessibilityHint("Scans for newly connected microphones without changing your priority order")
        }
    }

    private var priorityList: some View {
        VStack(spacing: 0) {
            ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                MicrophonePriorityRow(
                    index: index,
                    totalCount: entries.count,
                    entry: entry,
                    isConnected: entry.isSystemDefault || connectedUIDs.contains(entry.uid),
                    isActive: entry.id == activeEntryID,
                    isDragging: draggingUID == entry.uid,
                    onMoveUp: { move(from: index, to: index - 1) },
                    onMoveDown: { move(from: index, to: index + 1) },
                    onRemove: { remove(entry) }
                )
                .onDrag {
                    draggingUID = entry.uid
                    return NSItemProvider(object: entry.uid as NSString)
                }
                .onDrop(
                    of: [UTType.plainText],
                    delegate: MicPriorityDropDelegate(
                        targetUID: entry.uid,
                        entries: $entries,
                        draggingUID: $draggingUID,
                        reduceMotion: reduceMotion,
                        onReorderCommitted: onPersistOrder
                    )
                )

                if index < entries.count - 1 {
                    Divider()
                        .overlay(JotUI.Colors.outlineVariant.opacity(0.35))
                }
            }
        }
        .background(
            RoundedRectangle(cornerRadius: JotUI.Radius.small)
                .fill(JotUI.Colors.surface.opacity(0.55))
        )
        .clipShape(RoundedRectangle(cornerRadius: JotUI.Radius.small))
        .overlay(
            RoundedRectangle(cornerRadius: JotUI.Radius.small)
                .stroke(JotUI.Colors.outlineVariant.opacity(0.45), lineWidth: 1)
        )
    }

    private func move(from sourceIndex: Int, to destinationIndex: Int) {
        guard sourceIndex != destinationIndex,
              entries.indices.contains(sourceIndex),
              entries.indices.contains(destinationIndex) else {
            return
        }
        let update = {
            let item = entries.remove(at: sourceIndex)
            entries.insert(item, at: destinationIndex)
        }
        if reduceMotion {
            update()
        } else {
            withAnimation(JotMotion.fastSpatial) {
                update()
            }
        }
        onPersistOrder(entries)
    }

    private func remove(_ entry: MicPriorityEntry) {
        guard !entry.isSystemDefault else { return }
        let update = {
            entries.removeAll { $0.id == entry.id }
        }
        if reduceMotion {
            update()
        } else {
            withAnimation(JotMotion.fastSpatial) {
                update()
            }
        }
        onPersistOrder(entries)
    }
}

private struct MicrophonePriorityRow: View {
    let index: Int
    let totalCount: Int
    let entry: MicPriorityEntry
    let isConnected: Bool
    let isActive: Bool
    let isDragging: Bool
    let onMoveUp: () -> Void
    let onMoveDown: () -> Void
    let onRemove: () -> Void

    @State private var hovering = false

    private var canMoveUp: Bool { index > 0 }
    private var canMoveDown: Bool { index < totalCount - 1 }

    var body: some View {
        HStack(spacing: JotUI.Spacing.xs) {
            Text("\(index + 1)")
                .font(JotUI.TypeScale.numeric())
                .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                .frame(width: 22, alignment: .leading)
                .accessibilityHidden(true)

            Text(entry.displayTitle)
                .font(JotUI.TypeScale.body())
                .foregroundStyle(isConnected ? JotUI.Colors.onSurface : JotUI.Colors.onSurface.opacity(0.72))
                .lineLimit(1)
                .truncationMode(.tail)

            if isActive {
                Text("In use")
                    .font(JotUI.TypeScale.labelSmall())
                    .foregroundStyle(JotUI.Colors.success)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: JotUI.Radius.xs)
                            .fill(JotUI.Colors.success.opacity(0.16))
                    )
                    .fixedSize()
            } else if !isConnected {
                Text("Not connected")
                    .font(JotUI.TypeScale.labelSmall())
                    .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                    .fixedSize()
            }

            Spacer(minLength: JotUI.Spacing.xs)

            HStack(spacing: 4) {
                SixDotGrip()
                    .foregroundStyle(JotUI.Colors.onSurfaceVariant.opacity(hovering ? 0.95 : 0.65))
                    .frame(width: 22, height: 24)
                    .contentShape(Rectangle())
                    .help("Drag to reorder")
                    .accessibilityLabel("Reorder \(entry.displayTitle)")
                    .accessibilityHint("Drag to change microphone priority")

                RowIconButton(
                    systemName: "arrow.up",
                    disabled: !canMoveUp,
                    help: "Move up",
                    accessibilityLabel: "Move \(entry.displayTitle) up",
                    action: onMoveUp
                )

                RowIconButton(
                    systemName: "arrow.down",
                    disabled: !canMoveDown,
                    help: "Move down",
                    accessibilityLabel: "Move \(entry.displayTitle) down",
                    action: onMoveDown
                )

                if entry.isSystemDefault {
                    Color.clear
                        .frame(width: 24, height: 24)
                        .accessibilityHidden(true)
                } else {
                    RowIconButton(
                        systemName: "xmark",
                        disabled: false,
                        help: "Remove microphone",
                        accessibilityLabel: "Remove \(entry.displayTitle)",
                        action: onRemove
                    )
                }
            }
        }
        .padding(.horizontal, JotUI.Spacing.s)
        .padding(.vertical, 9)
        .background(
            isDragging
                ? JotUI.Colors.primary.opacity(JotUI.StateLayer.dragged)
                : hovering
                    ? Color.primary.opacity(JotUI.StateLayer.hover * 0.6)
                    : Color.clear
        )
        .opacity(isDragging ? 0.7 : 1.0)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
}

private struct RowIconButton: View {
    let systemName: String
    let disabled: Bool
    let help: String
    let accessibilityLabel: String
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(
                    disabled
                        ? JotUI.Colors.onSurfaceVariant.opacity(0.28)
                        : hovering
                            ? JotUI.Colors.onSurface
                            : JotUI.Colors.onSurfaceVariant
                )
                .frame(width: 24, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: JotUI.Radius.xs)
                        .fill(hovering && !disabled
                              ? Color.primary.opacity(JotUI.StateLayer.hover)
                              : Color.clear)
                )
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityLabel(accessibilityLabel)
    }
}

/// 6-dot (2×3) vertical drag grip matching the reference layout.
private struct SixDotGrip: View {
    var body: some View {
        VStack(spacing: 2.5) {
            ForEach(0..<3, id: \.self) { _ in
                HStack(spacing: 2.5) {
                    Circle().frame(width: 2.2, height: 2.2)
                    Circle().frame(width: 2.2, height: 2.2)
                }
            }
        }
    }
}

private struct MicPriorityDropDelegate: DropDelegate {
    let targetUID: String
    @Binding var entries: [MicPriorityEntry]
    @Binding var draggingUID: String?
    let reduceMotion: Bool
    let onReorderCommitted: ([MicPriorityEntry]) -> Void

    func dropEntered(info: DropInfo) {
        guard let draggingUID,
              draggingUID != targetUID,
              let fromIndex = entries.firstIndex(where: { $0.uid == draggingUID }),
              let toIndex = entries.firstIndex(where: { $0.uid == targetUID }) else {
            return
        }
        let move = {
            entries.move(
                fromOffsets: IndexSet(integer: fromIndex),
                toOffset: toIndex > fromIndex ? toIndex + 1 : toIndex
            )
        }
        if reduceMotion {
            move()
        } else {
            withAnimation(JotMotion.fastSpatial) {
                move()
            }
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        draggingUID = nil
        onReorderCommitted(entries)
        return true
    }
}

// MARK: - Test Microphone Card

struct TestMicrophoneCard: View {
    @ObservedObject var controller: MicTestController
    let activeMicName: String

    @State private var hoveringButton = false

    var body: some View {
        VStack(alignment: .leading, spacing: JotUI.Spacing.xs) {
            HStack(alignment: .center, spacing: JotUI.Spacing.m) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Test microphone")
                        .font(JotUI.TypeScale.title())
                        .foregroundStyle(JotUI.Colors.onSurface)
                    Text("Record ten seconds and play it back. The audio stays on this device.")
                        .font(JotUI.TypeScale.label())
                        .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                }
                Spacer(minLength: JotUI.Spacing.s)
                actionButton
            }

            switch controller.phase {
            case .idle:
                EmptyView()
            case .recording(let remainingSeconds):
                VStack(alignment: .leading, spacing: 4) {
                    InlineMeterBar(
                        progress: Double(min(1, max(0, controller.inputLevel))),
                        tint: JotUI.Colors.success
                    )
                    Text("Recording from \(activeMicName) · \(remainingSeconds)s remaining")
                        .font(JotUI.TypeScale.labelSmall())
                        .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                        .monospacedDigit()
                }
                .padding(.top, 2)
            case .playing:
                VStack(alignment: .leading, spacing: 4) {
                    InlineMeterBar(
                        progress: controller.playbackProgress,
                        tint: JotUI.Colors.primary
                    )
                    Text("Playing back local test recording…")
                        .font(JotUI.TypeScale.labelSmall())
                        .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                }
                .padding(.top, 2)
            }

            if let errorMessage = controller.errorMessage {
                Text(errorMessage)
                    .font(JotUI.TypeScale.labelSmall())
                    .foregroundStyle(JotUI.Colors.error)
                    .padding(.top, 2)
            }
        }
        .padding(.vertical, 2)
    }

    private var actionButton: some View {
        Button(action: { controller.toggle() }) {
            HStack(spacing: 6) {
                Image(systemName: buttonIcon)
                    .font(.system(size: 12, weight: .medium))
                Text(buttonTitle)
                    .font(JotUI.TypeScale.body())
                    .monospacedDigit()
            }
            .foregroundStyle(buttonForeground)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: JotUI.Radius.small)
                    .fill(buttonFill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: JotUI.Radius.small)
                    .stroke(buttonStroke, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .onHover { hoveringButton = $0 }
        .accessibilityLabel(buttonAccessibilityLabel)
        .accessibilityHint(buttonAccessibilityHint)
    }

    private var buttonIcon: String {
        switch controller.phase {
        case .idle: return "mic"
        case .recording, .playing: return "stop.fill"
        }
    }

    private var buttonTitle: String {
        switch controller.phase {
        case .idle: return "Record"
        case .recording(let remaining): return "Stop (\(remaining)s)"
        case .playing: return "Stop"
        }
    }

    private var buttonForeground: Color {
        switch controller.phase {
        case .idle: return JotUI.Colors.onSurface
        case .recording: return JotUI.Colors.error
        case .playing: return JotUI.Colors.primary
        }
    }

    private var buttonFill: Color {
        switch controller.phase {
        case .idle:
            return hoveringButton
                ? Color.primary.opacity(JotUI.StateLayer.hover)
                : JotUI.Colors.surfaceContainer.opacity(0.65)
        case .recording:
            return JotUI.Colors.error.opacity(hoveringButton ? 0.18 : 0.12)
        case .playing:
            return JotUI.Colors.primary.opacity(hoveringButton ? 0.18 : 0.12)
        }
    }

    private var buttonStroke: Color {
        switch controller.phase {
        case .idle: return JotUI.Colors.outlineVariant.opacity(0.55)
        case .recording: return JotUI.Colors.error.opacity(0.45)
        case .playing: return JotUI.Colors.primary.opacity(0.45)
        }
    }

    private var buttonAccessibilityLabel: String {
        switch controller.phase {
        case .idle: return "Record microphone test"
        case .recording(let remaining): return "Stop microphone test recording, \(remaining) seconds remaining"
        case .playing: return "Stop microphone test playback"
        }
    }

    private var buttonAccessibilityHint: String {
        switch controller.phase {
        case .idle: return "Records up to ten seconds locally using your active microphone and plays it back"
        case .recording: return "Stops recording and plays back the captured audio"
        case .playing: return "Stops playback and deletes the temporary test recording"
        }
    }
}

private struct InlineMeterBar: View {
    let progress: Double
    let tint: Color

    var body: some View {
        GeometryReader { proxy in
            let clamped = min(1, max(0, progress))
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(JotUI.Colors.outlineVariant.opacity(0.28))
                Capsule()
                    .fill(tint)
                    .frame(width: max(clamped > 0 ? 4 : 0, proxy.size.width * clamped))
            }
        }
        .frame(height: 4)
        .accessibilityHidden(true)
    }
}
