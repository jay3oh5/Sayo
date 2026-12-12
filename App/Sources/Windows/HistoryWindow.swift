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
import SwiftUI
import UniformTypeIdentifiers
import JotCore

/// The History pane of the main window: proof that nothing is ever lost.
/// Stats up top, filterable day-grouped searchable list, row → detail sheet with
/// Cleaned/Raw, inline editing, Add to Dictionary, interactive audio scrubber, retry, delete.
struct HistoryPane: View {
    let store: HistoryStore
    let onRetry: (DictationRecord) -> Void

    @State private var query = ""
    @State private var statusFilter: HistoryStatusFilter = .all
    @State private var selectedApp: String?
    @State private var availableApps: [String] = []
    @State private var records: [DictationRecord] = []
    @State private var attention: [DictationRecord] = []
    @State private var groupedTimeline: [(day: String, items: [DictationRecord])] = []
    @State private var stats = HistoryStore.Stats(totalWords: 0, totalDictations: 0, averageWPM: 0)
    @State private var detailRecord: DictationRecord?
    @State private var showAllAttention = false
    @State private var confirmingDiscardAll = false
    @State private var exportFeedback: String?
    @State private var exportFeedbackTask: Task<Void, Never>?
    @Environment(\.colorScheme) private var scheme
    private var grad: CGFloat { scheme == .dark ? 25 : 0 }

    private var hasActiveFilters: Bool {
        !query.isEmpty || statusFilter != .all || selectedApp != nil
    }

    private static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.doesRelativeDateFormatting = true
        return formatter
    }()

    var body: some View {
        VStack(spacing: 0) {
            header
            if records.isEmpty {
                emptyState
            } else {
                recordList
            }
        }
        .onAppear(perform: reloadAll)
        .onDisappear {
            exportFeedbackTask?.cancel()
            exportFeedbackTask = nil
        }
        // Live pane: dictations landing, retries draining, and deletions all
        // announce themselves — no polling, no guessed delays.
        .onReceive(
            NotificationCenter.default.publisher(for: .gtHistoryDidChange)
                .debounce(for: .milliseconds(250), scheduler: RunLoop.main)
        ) { _ in
            reloadAll()
        }
        .sheet(item: $detailRecord) { record in
            RecordDetailSheet(
                record: record,
                onUpdateTranscript: { updated in
                    if store.updateTranscript(id: record.id, cleanedTranscript: updated) {
                        var refreshed = record
                        refreshed.cleanedTranscript = updated.trimmingCharacters(in: .whitespacesAndNewlines)
                        detailRecord = refreshed
                        reloadAll()
                    }
                },
                onRetry: { onRetry(record) },
                onDelete: {
                    store.delete(id: record.id, removeFolder: true)
                    detailRecord = nil
                    reloadAll()
                }
            )
        }
    }

    // MARK: - Header (stats + search + filters)

    private var header: some View {
        VStack(spacing: JotUI.Spacing.s) {
            HStack(spacing: JotUI.Spacing.xl) {
                stat(value: "\(stats.totalWords)", label: "words dictated")
                stat(value: "\(stats.totalDictations)", label: "dictations")
                stat(value: stats.averageWPM > 0 ? "\(stats.averageWPM)" : "—", label: "avg WPM")
                Spacer()

                Menu {
                    Button("Copy as Markdown") {
                        copyMarkdownExport()
                    }
                    Divider()
                    ForEach(HistoryExportFormat.allCases, id: \.self) { format in
                        Button("Export \(format.displayName)…") {
                            exportToFile(format: format)
                        }
                    }
                } label: {
                    Label(
                        exportFeedback ?? "Export",
                        systemImage: exportFeedback != nil ? "checkmark" : "square.and.arrow.up"
                    )
                    .font(JotUI.TypeScale.labelSmall(grad: grad))
                    .foregroundStyle(exportFeedback != nil ? JotUI.Colors.primary : .secondary)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Copy or export visible dictations as Markdown, Plain Text, or JSON")
                .accessibilityLabel("Export history")
                .disabled(records.isEmpty)

                HStack(spacing: 3) {
                    ForEach(0..<4, id: \.self) { index in
                        Capsule().fill(JotUI.Colors.brandQuad[index])
                            .frame(width: 12, height: 4)
                    }
                }
                .accessibilityHidden(true)
            }
            HStack(spacing: JotUI.Spacing.xs) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField("Search your dictations", text: $query)
                    .textFieldStyle(.plain)
                    .font(JotUI.TypeScale.body(grad: grad))
                    .onChange(of: query) { _, _ in reloadRecords() }
                if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Clear search")
                    .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, JotUI.Spacing.s)
            .padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: JotUI.Radius.small).fill(.quaternary.opacity(0.5)))

            HStack(spacing: JotUI.Spacing.s) {
                Picker("Status", selection: $statusFilter) {
                    ForEach(HistoryStatusFilter.allCases, id: \.self) { filter in
                        Text(filter.displayName).tag(filter)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.small)
                .frame(width: 240)
                .onChange(of: statusFilter) { _, _ in reloadRecords() }

                if !availableApps.isEmpty || selectedApp != nil {
                    Picker("App", selection: $selectedApp) {
                        Text("All Apps").tag(String?.none)
                        ForEach(availableApps, id: \.self) { app in
                            Text(app).tag(Optional(app))
                        }
                    }
                    .labelsHidden()
                    .controlSize(.small)
                    .frame(maxWidth: 180)
                    .onChange(of: selectedApp) { _, _ in reloadRecords() }
                }

                Spacer()

                if hasActiveFilters {
                    Button("Clear Filters") {
                        clearFilters()
                    }
                    .buttonStyle(.link)
                    .font(JotUI.TypeScale.labelSmall(grad: grad))
                }
            }
        }
        .padding(.horizontal, JotUI.Spacing.l)
        .padding(.top, JotUI.Spacing.l)
        .padding(.bottom, JotUI.Spacing.s)
    }

    private func stat(value: String, label: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(value)
                .font(JotUI.TypeScale.title(grad: grad))
                .monospacedDigit()
            Text(label)
                .font(JotUI.TypeScale.labelSmall(grad: grad))
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: - List

    private var recordList: some View {
        List {
            if !attention.isEmpty {
                Section {
                    // Capped shelf: attention must never bury the timeline of words.
                    ForEach(showAllAttention ? attention : Array(attention.prefix(3)), id: \.id) { record in
                        attentionRow(record)
                    }
                    if attention.count > 3 {
                        Button(showAllAttention ? "Show less" : "Show \(attention.count - 3) more") {
                            showAllAttention.toggle()
                        }
                        .buttonStyle(.link)
                        .font(JotUI.TypeScale.labelSmall(grad: grad))
                    }
                } header: {
                    HStack(spacing: JotUI.Spacing.xxs) {
                        Circle().fill(JotUI.Colors.gYellow).frame(width: 6, height: 6)
                        Text("Needs attention (\(attention.count))")
                            .font(JotUI.TypeScale.labelSmall(grad: grad))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Discard All") {
                            confirmingDiscardAll = true
                        }
                        .buttonStyle(.link)
                        .font(JotUI.TypeScale.labelSmall(grad: grad))
                        .confirmationDialog(
                            "Discard all \(attention.count) recordings that need attention? Their audio will be deleted.",
                            isPresented: $confirmingDiscardAll
                        ) {
                            Button("Discard \(attention.count) Recordings", role: .destructive) {
                                for record in attention {
                                    store.delete(id: record.id, removeFolder: true)
                                }
                                reloadAll()
                            }
                        }
                    }
                }
            }
            ForEach(groupedTimeline, id: \.day) { group in
                Section {
                    ForEach(group.items, id: \.id) { record in
                        row(record)
                    }
                } header: {
                    Text(group.day)
                        .font(JotUI.TypeScale.labelSmall(grad: grad))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
    }

    private func attentionRow(_ record: DictationRecord) -> some View {
        HStack(spacing: JotUI.Spacing.s) {
            VStack(alignment: .leading, spacing: 3) {
                Text(attentionTitle(record))
                    .font(JotUI.TypeScale.body(grad: grad))
                    .foregroundStyle(.primary)
                HStack(spacing: JotUI.Spacing.xs) {
                    if let app = record.targetAppName { Text(app) }
                    if let duration = record.durationSeconds {
                        Text(String(format: "%.0fs of audio", duration))
                    }
                    Text(record.startedAt.formatted(date: .abbreviated, time: .shortened))
                }
                .font(JotUI.TypeScale.labelSmall(grad: grad))
                .foregroundStyle(.secondary)
            }
            Spacer()
            // Retry needs something to retry: no audio and no transcript is a
            // dead-end button that can only re-fail (production pass 2).
            if audioExists(record) || record.rawTranscript != nil {
                Button("Retry") {
                    onRetry(record)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            Button {
                store.delete(id: record.id, removeFolder: true)
                reloadAll()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Discard this recording")
            .accessibilityLabel("Discard recording")
        }
        .padding(.vertical, 3)
    }

    private func audioExists(_ record: DictationRecord) -> Bool {
        FileManager.default.fileExists(atPath: FileLayout.audioCAF(in: record.folderURL).path)
    }

    private func attentionTitle(_ record: DictationRecord) -> String {
        switch SessionMeta.Status(rawValue: record.status) {
        case .queuedForRetry: return "Waiting for network"
        case .cancelled:
            // Only claim "audio kept" when it actually is (retention truth).
            return audioExists(record)
                ? "Cancelled recording — audio kept"
                : "Cancelled recording — audio deleted by your retention setting"
        case .failed where record.errorCode == "audio_purged":
            return "Audio was deleted by your retention setting"
        case .failed where record.errorCode == "tooNoisy":
            return "Too noisy — no speech heard"
        case .failed where record.errorCode == "bad_request": return "Couldn't process this one"
        case .failed where record.errorCode == "model": return "Model not available to your key — see Settings → Advanced"
        case .failed: return "Transcription failed"
        default: return "Recovered recording"
        }
    }

    private func row(_ record: DictationRecord) -> some View {
        Button {
            detailRecord = record
        } label: {
            HStack(spacing: JotUI.Spacing.s) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(record.displayText.isEmpty ? "—" : String(record.displayText.prefix(110)))
                        .font(JotUI.TypeScale.body(grad: grad))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    HStack(spacing: JotUI.Spacing.xs) {
                        if let app = record.targetAppName {
                            Text(app)
                        }
                        if let duration = record.durationSeconds {
                            Text(String(format: "%.0fs", duration))
                        }
                        Text(record.startedAt.formatted(date: .omitted, time: .shortened))
                    }
                    .font(JotUI.TypeScale.labelSmall(grad: grad))
                    .foregroundStyle(.secondary)
                }
                Spacer()
                statusChip(record)
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .contextMenu {
            Button("Copy") { copy(record) }
            if audioExists(record) || record.rawTranscript != nil {
                Button("Retry Transcription") { onRetry(record) }
            }
            Divider()
            Button("Delete", role: .destructive) {
                store.delete(id: record.id, removeFolder: true)
                reloadAll()
            }
        }
    }

    @ViewBuilder
    private func statusChip(_ record: DictationRecord) -> some View {
        // Timeline rows all carry words; only paste-state chips remain relevant
        // (failures live in the Needs-attention shelf above).
        switch SessionMeta.Status(rawValue: record.status) {
        case .awaitingChip:
            // Only trustworthy for a few minutes — the clipboard moves on.
            if Date().timeIntervalSince(record.startedAt) < 300 {
                chip("Ready to paste", color: JotUI.Colors.primary)
            } else {
                chip("Wasn't pasted", color: Color.secondary)
            }
        case .recovered:
            chip("Recovered", color: JotUI.Colors.primary)
        case .heldSecure:
            chip("Kept — secure field", color: Color.secondary)
        case .cancelled:
            chip("Cancelled", color: Color.secondary)
        default:
            EmptyView()
        }
    }

    /// Human words, never raw enum values, in the detail sheet.
    static func statusDisplayName(_ record: DictationRecord) -> String {
        switch SessionMeta.Status(rawValue: record.status) {
        case .inserted: return "Inserted at the cursor"
        case .copiedToClipboard: return "Copied to the clipboard"
        case .awaitingChip: return "Ready to paste"
        case .recovered: return "Recovered — use Copy to grab the text"
        case .heldSecure: return "Kept — secure field blocked insertion"
        case .queuedForRetry: return "Queued — retries automatically"
        case .cancelled: return "Cancelled"
        case .failed: return "Failed"
        case .silent: return "No speech detected"
        case .recording, .recorded, .transcribing, .none: return record.status
        }
    }

    private func chip(_ text: String, color: Color) -> some View {
        Text(text)
            .font(JotUI.TypeScale.labelSmall(grad: grad))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.12)))
    }

    private var emptyState: some View {
        VStack(spacing: JotUI.Spacing.m) {
            Spacer()
            if !hasActiveFilters {
                HStack(spacing: 5) {
                    ForEach(0..<4, id: \.self) { index in
                        RoundedRectangle(cornerRadius: 3)
                            .fill(JotUI.Colors.brandQuad[index])
                            .frame(width: 6, height: [18, 30, 24, 14][index])
                    }
                }
                .accessibilityHidden(true)
                Text("Nothing here yet")
                    .font(JotUI.TypeScale.title(grad: grad))
                Text("Hold \(SettingsStore().dictationTrigger.displayName) and say hello.")
                    .font(JotUI.TypeScale.body(grad: grad))
                    .foregroundStyle(.secondary)
            } else {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 24))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text("No matching dictations")
                    .font(JotUI.TypeScale.title(grad: grad))
                Button("Clear Filters") { clearFilters() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Actions

    private func clearFilters() {
        query = ""
        statusFilter = .all
        selectedApp = nil
        reloadRecords()
    }

    private func copyMarkdownExport() {
        guard !records.isEmpty else { return }
        let markdown = HistoryExporter.export(records, format: .markdown)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(markdown, forType: .string)
        showExportFeedback("Copied!")
    }

    private func exportToFile(format: HistoryExportFormat) {
        guard !records.isEmpty else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = format.defaultFileName
        panel.canCreateDirectories = true
        if let contentType = UTType(filenameExtension: format.fileExtension) {
            panel.allowedContentTypes = [contentType]
        }
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        let contents = HistoryExporter.export(records, format: format)
        do {
            try contents.write(to: destination, atomically: true, encoding: .utf8)
            showExportFeedback("Exported!")
        } catch {
            Log.history.error("History export failed: \(error)")
            showExportFeedback("Export failed")
        }
    }

    private func showExportFeedback(_ message: String) {
        exportFeedbackTask?.cancel()
        exportFeedback = message
        exportFeedbackTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            if exportFeedback == message {
                exportFeedback = nil
            }
        }
    }

    private func copy(_ record: DictationRecord) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(record.displayText, forType: .string)
    }

    private func reloadAll() {
        reloadRecords()
        reloadStats()
    }

    private func reloadStats() {
        stats = store.stats()
    }

    private func reloadRecords() {
        let apps = store.distinctAppNames()
        availableApps = apps
        if let selectedApp, !apps.contains(selectedApp) {
            self.selectedApp = nil
        }

        let fetched = store.records(
            matching: query.isEmpty ? nil : query,
            appName: selectedApp,
            statusFilter: statusFilter
        )
        records = fetched

        var nextAttention: [DictationRecord] = []
        var groups: [(day: String, items: [DictationRecord])] = []
        for record in fetched {
            let status = SessionMeta.Status(rawValue: record.status)
            let needsAttention = record.displayText.isEmpty || status == .queuedForRetry || status == .failed
            if needsAttention {
                nextAttention.append(record)
            } else {
                let day = Self.dayFormatter.string(from: record.startedAt)
                if groups.last?.day == day {
                    groups[groups.count - 1].items.append(record)
                } else {
                    groups.append((day: day, items: [record]))
                }
            }
        }
        attention = nextAttention
        groupedTimeline = groups

        if let openDetail = detailRecord {
            if let refreshed = fetched.first(where: { $0.id == openDetail.id })
                ?? store.records(limit: 500).first(where: { $0.id == openDetail.id }) {
                if refreshed != openDetail {
                    detailRecord = refreshed
                }
            }
        }
    }

}

// MARK: - Detail sheet

private struct RecordDetailSheet: View {
    let record: DictationRecord
    let onUpdateTranscript: (String) -> Void
    let onRetry: () -> Void
    let onDelete: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @State private var showRaw = false
    @State private var isEditing = false
    @State private var draftText = ""
    @State private var showingAddWord = false
    @State private var dictTerm = ""
    @State private var dictMisspelling = ""
    @State private var dictAddError: String?
    @State private var addedDictionaryBanner = false

    @State private var player: AVAudioPlayer?
    @State private var isPlaying = false
    @State private var playbackRate: Float = 1.0
    @State private var currentTime: TimeInterval = 0
    @State private var audioDuration: TimeInterval = 0
    @State private var isScrubbing = false
    @State private var audioExists = false
    @State private var playbackTask: Task<Void, Never>?
    private var grad: CGFloat { scheme == .dark ? 25 : 0 }

    var body: some View {
        VStack(alignment: .leading, spacing: JotUI.Spacing.m) {
            HStack(spacing: JotUI.Spacing.s) {
                // Native smart transcription formats as it transcribes, so on the
                // default path there is no separate raw text to compare against —
                // the two tabs would be byte-identical. A segmented control whose
                // halves match reads as broken, so it only appears when a second
                // model actually rewrote something.
                if hasDistinctRaw && !isEditing {
                    Picker("Transcript version", selection: $showRaw) {
                        Text("Cleaned").tag(false)
                        Text("Raw").tag(true)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 170)
                }
                Spacer()
                if isEditing {
                    Button("Cancel") {
                        isEditing = false
                    }
                    Button("Save") {
                        onUpdateTranscript(draftText)
                        isEditing = false
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                } else {
                    Button {
                        draftText = record.cleanedTranscript ?? record.rawTranscript ?? ""
                        showRaw = false
                        isEditing = true
                    } label: {
                        Label("Edit", systemImage: "pencil")
                    }
                    .disabled(record.displayText.isEmpty)

                    Button {
                        dictTerm = ""
                        dictMisspelling = ""
                        dictAddError = nil
                        showingAddWord = true
                    } label: {
                        Label(
                            addedDictionaryBanner ? "Added!" : "Add Word…",
                            systemImage: addedDictionaryBanner ? "checkmark" : "character.book.closed"
                        )
                    }
                    .popover(isPresented: $showingAddWord, arrowEdge: .bottom) {
                        addToDictionaryPopover
                    }

                    Button {
                        let pasteboard = NSPasteboard.general
                        pasteboard.clearContents()
                        pasteboard.setString(shownText, forType: .string)
                    } label: {
                        Label("Copy", systemImage: "doc.on.doc")
                    }
                }
            }

            if isEditing {
                TextEditor(text: $draftText)
                    .font(JotUI.TypeScale.bodyLarge(grad: grad))
                    .scrollContentBackground(.hidden)
                    .padding(JotUI.Spacing.s)
                    .background(
                        RoundedRectangle(cornerRadius: JotUI.Radius.small)
                            .fill(Color.primary.opacity(0.04))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: JotUI.Radius.small)
                            .strokeBorder(JotUI.Colors.primary.opacity(0.35), lineWidth: 1)
                    )
                    .frame(minHeight: 120, maxHeight: 260)
            } else {
                ScrollView {
                    Text(shownText)
                        .font(JotUI.TypeScale.bodyLarge(grad: grad))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(minHeight: 120, maxHeight: 260)
            }

            audioPlayerSection

            HStack(spacing: JotUI.Spacing.s) {
                if audioExists || record.rawTranscript != nil {
                    Button("Retry Transcription") { onRetry() }
                }
                Spacer()
                Button(role: .destructive) { onDelete() } label: {
                    Image(systemName: "trash")
                }
                .help("Delete this dictation")
                .accessibilityLabel("Delete dictation")
            }

            Divider()

            Grid(alignment: .leading, horizontalSpacing: JotUI.Spacing.l, verticalSpacing: 4) {
                if let app = record.targetAppName {
                    GridRow {
                        metaLabel("Dictated into"); metaValue(app)
                    }
                }
                if let duration = record.durationSeconds {
                    GridRow {
                        metaLabel("Duration"); metaValue(String(format: "%.1fs", duration))
                    }
                }
                if let pipeline = record.pipelineSeconds {
                    GridRow {
                        metaLabel("Pipeline"); metaValue(String(format: "%.2fs", pipeline))
                    }
                }
                if let modelID = record.modelID, !modelID.isEmpty {
                    GridRow {
                        metaLabel("Model"); metaValue(modelID)
                    }
                }
                GridRow {
                    metaLabel("Status"); metaValue(HistoryPane.statusDisplayName(record))
                }
                if let message = record.errorMessage, !message.isEmpty {
                    GridRow {
                        metaLabel("Details"); metaValue(String(message.prefix(160)))
                    }
                }
            }

            HStack {
                Spacer()
                if isEditing {
                    Button("Done") { dismiss() }
                } else {
                    Button("Done") { dismiss() }
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(JotUI.Spacing.l)
        .frame(width: 560)
        .onAppear {
            loadAudioMetadata()
        }
        .onDisappear {
            stopPlayback()
        }
    }

    private var addToDictionaryPopover: some View {
        VStack(alignment: .leading, spacing: JotUI.Spacing.s) {
            Text("Add to Dictionary")
                .font(JotUI.TypeScale.title(grad: grad))
            TextField("Word or phrase (e.g. Kubernetes)", text: $dictTerm)
                .textFieldStyle(.roundedBorder)
                .onChange(of: dictTerm) { _, _ in dictAddError = nil }
            TextField("Gemini hears it as… (optional)", text: $dictMisspelling)
                .textFieldStyle(.roundedBorder)
            if let dictAddError {
                Text(dictAddError)
                    .font(JotUI.TypeScale.labelSmall(grad: grad))
                    .foregroundStyle(JotUI.Colors.error)
            }
            HStack {
                Spacer()
                Button("Cancel") { showingAddWord = false }
                Button("Add") {
                    let trimmedTerm = dictTerm.trimmingCharacters(in: .whitespacesAndNewlines)
                    let misspelling = dictMisspelling.trimmingCharacters(in: .whitespacesAndNewlines)
                    let added = DictionaryStore().add(
                        term: trimmedTerm,
                        misspelling: misspelling.isEmpty ? nil : misspelling,
                        isSnippet: false
                    )
                    guard added else {
                        dictAddError = trimmedTerm.count > 60
                            ? "Keep terms under 60 characters."
                            : "Already in your dictionary."
                        return
                    }
                    showingAddWord = false
                    addedDictionaryBanner = true
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                        addedDictionaryBanner = false
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(dictTerm.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(JotUI.Spacing.m)
        .frame(width: 300)
    }

    private func loadAudioMetadata() {
        let cafURL = FileLayout.audioCAF(in: record.folderURL)
        audioExists = FileManager.default.fileExists(atPath: cafURL.path)
        guard audioExists else { return }
        if let loaded = try? AVAudioPlayer(contentsOf: cafURL) {
            loaded.enableRate = true
            loaded.prepareToPlay()
            player = loaded
            audioDuration = loaded.duration
        }
    }

    private func startPlaybackPolling() {
        playbackTask?.cancel()
        playbackTask = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 60_000_000)
                guard !Task.isCancelled, let activePlayer = player else { break }
                if activePlayer.isPlaying {
                    if !isScrubbing {
                        currentTime = activePlayer.currentTime
                    }
                } else {
                    isPlaying = false
                    if activePlayer.currentTime == 0 {
                        currentTime = 0
                    }
                    break
                }
            }
            playbackTask = nil
        }
    }

    private func togglePlayPause() {
        if player == nil {
            loadAudioMetadata()
        }
        guard let activePlayer = player else { return }
        if activePlayer.isPlaying {
            activePlayer.pause()
            isPlaying = false
            playbackTask?.cancel()
            playbackTask = nil
        } else {
            if audioDuration > 0, currentTime >= audioDuration - 0.05 {
                currentTime = 0
            }
            activePlayer.currentTime = currentTime
            activePlayer.rate = playbackRate
            if activePlayer.play() {
                isPlaying = true
                startPlaybackPolling()
            } else {
                stopPlayback()
            }
        }
    }

    private func stopPlayback() {
        playbackTask?.cancel()
        playbackTask = nil
        player?.stop()
        player = nil
        isPlaying = false
        currentTime = 0
    }

    private var hasDistinctRaw: Bool {
        guard let raw = record.rawTranscript, let clean = record.cleanedTranscript else { return false }
        return raw != clean
    }

    private var shownText: String {
        (showRaw && hasDistinctRaw) ? (record.rawTranscript ?? "—")
                : (record.cleanedTranscript ?? record.rawTranscript ?? "—")
    }

    @ViewBuilder
    private var audioPlayerSection: some View {
        if audioExists {
            VStack(alignment: .leading, spacing: JotUI.Spacing.xs) {
                HStack(spacing: JotUI.Spacing.s) {
                    Button(action: togglePlayPause) {
                        Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                            .frame(width: 14)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityLabel(isPlaying ? "Pause audio" : "Play audio")

                    Slider(
                        value: $currentTime,
                        in: 0...max(audioDuration, 0.01),
                        onEditingChanged: { editing in
                            isScrubbing = editing
                            if !editing {
                                player?.currentTime = currentTime
                            }
                        }
                    )
                    .disabled(audioDuration <= 0)
                    .accessibilityLabel("Audio position")
                    .accessibilityValue("\(formatTime(currentTime)) of \(formatTime(audioDuration))")
                    .onChange(of: currentTime) { _, newValue in
                        if isScrubbing {
                            player?.currentTime = newValue
                        }
                    }

                    Text("\(formatTime(currentTime)) / \(formatTime(audioDuration))")
                        .font(JotUI.TypeScale.labelSmall(grad: grad))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .frame(minWidth: 74, alignment: .trailing)

                    Picker("Playback speed", selection: $playbackRate) {
                        Text("1×").tag(Float(1.0))
                        Text("1.25×").tag(Float(1.25))
                        Text("1.5×").tag(Float(1.5))
                        Text("2×").tag(Float(2.0))
                    }
                    .labelsHidden()
                    .accessibilityLabel("Playback speed")
                    .controlSize(.small)
                    .frame(width: 68)
                    .onChange(of: playbackRate) { _, newRate in
                        player?.rate = newRate
                    }
                }
            }
            .padding(.horizontal, JotUI.Spacing.s)
            .padding(.vertical, JotUI.Spacing.xs)
            .background(
                RoundedRectangle(cornerRadius: JotUI.Radius.small)
                    .fill(Color.primary.opacity(0.04))
            )
        } else {
            Text("Audio removed by retention policy")
                .font(JotUI.TypeScale.labelSmall(grad: grad))
                .foregroundStyle(.secondary)
        }
    }

    private func formatTime(_ interval: TimeInterval) -> String {
        let clamped = max(0, interval)
        let minutes = Int(clamped) / 60
        let seconds = Int(clamped) % 60
        return String(format: "%d:%02d", minutes, seconds)
    }

    private func metaLabel(_ text: String) -> some View {
        Text(text).font(JotUI.TypeScale.labelSmall(grad: grad)).foregroundStyle(.secondary)
    }

    private func metaValue(_ text: String) -> some View {
        Text(text).font(JotUI.TypeScale.labelSmall(grad: grad))
    }
}
