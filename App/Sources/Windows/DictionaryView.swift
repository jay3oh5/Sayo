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
import SwiftUI
import JotCore

/// The dictionary manager: teach it your words once, they're spelled right forever.
/// Terms ride in the cleanup prompt; explicit misspelling rules are enforced
/// deterministically after every dictation.
struct DictionaryView: View {
    private let store = DictionaryStore()

    @State private var entries: [DictionaryEntry] = []
    @State private var newTerm = ""
    @State private var newMisspelling = ""
    @State private var search = ""
    @State private var isSnippetMode = false
    /// Transient feedback under the add row / in the footer ("Already in your
    /// dictionary", "Imported 12 words") — silence on a failed action reads as
    /// a broken button.
    @State private var feedback: String?
    @State private var feedbackTask: Task<Void, Never>?
    @State private var editorTarget: EditorTarget?
    @Environment(\.colorScheme) private var scheme
    private var grad: CGFloat { scheme == .dark ? 25 : 0 }

    private struct EditorTarget: Identifiable {
        let id = UUID()
        let entry: DictionaryEntry?
        let isSnippet: Bool
    }

    var body: some View {
        VStack(spacing: 0) {
            addRow
            if !entries.isEmpty {
                searchBar
            }
            if entries.isEmpty {
                emptyState
            } else if filtered.isEmpty {
                noMatchesState
            } else {
                entryList
            }
            footer
        }
        .onAppear(perform: reload)
        .onDisappear {
            feedbackTask?.cancel()
            feedbackTask = nil
        }
        .sheet(item: $editorTarget) { target in
            DictionaryEntryEditorSheet(
                existing: target.entry,
                initialIsSnippet: target.isSnippet,
                onSave: { term, misspelling, isSnippet in
                    let ok: Bool
                    if let existing = target.entry {
                        ok = store.update(id: existing.id, term: term, misspelling: misspelling, isSnippet: isSnippet)
                    } else {
                        ok = store.add(term: term, misspelling: misspelling, isSnippet: isSnippet)
                    }
                    if ok {
                        reload()
                        showFeedback(target.entry == nil ? (isSnippet ? "Snippet added" : "Word added") : "Changes saved")
                    }
                    return ok
                }
            )
        }
    }

    private var addRow: some View {
        VStack(alignment: .leading, spacing: JotUI.Spacing.s) {
            HStack {
                Picker("Mode", selection: $isSnippetMode) {
                    Text("Words").tag(false)
                    Text("Snippets").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 200)

                Spacer()

                if isSnippetMode {
                    Button {
                        editorTarget = EditorTarget(entry: nil, isSnippet: true)
                    } label: {
                        Label("Multi-line Snippet…", systemImage: "text.badge.plus")
                            .font(JotUI.TypeScale.labelSmall(grad: grad))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            HStack(spacing: JotUI.Spacing.xs) {
                if isSnippetMode {
                    TextField("Spoken phrase…", text: $newMisspelling)
                        .textFieldStyle(.plain)
                        .font(JotUI.TypeScale.body(grad: grad))
                        .onSubmit(add)
                    TextField("Expands to… (supports {{date}}, {{clipboard}})", text: $newTerm)
                        .textFieldStyle(.plain)
                        .font(JotUI.TypeScale.body(grad: grad))
                        .onSubmit(add)
                } else {
                    TextField("Add a word or phrase…", text: $newTerm)
                        .textFieldStyle(.plain)
                        .font(JotUI.TypeScale.body(grad: grad))
                        .onSubmit(add)
                    TextField("Gemini hears it as… (optional)", text: $newMisspelling)
                        .textFieldStyle(.plain)
                        .font(JotUI.TypeScale.body(grad: grad))
                        .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                        .onSubmit(add)
                }

                Button(action: add) {
                    Image(systemName: "plus.circle.fill")
                        .foregroundStyle(addIsDisabled ? JotUI.Colors.onSurfaceVariant : JotUI.Colors.primary)
                }
                .buttonStyle(.plain)
                .disabled(addIsDisabled)
                .help(isSnippetMode ? "Add snippet" : "Add word")
                .accessibilityLabel(isSnippetMode ? "Add snippet" : "Add word")
            }
            .padding(JotUI.Spacing.s)
            .background(RoundedRectangle(cornerRadius: JotUI.Radius.medium).fill(JotUI.Colors.surfaceContainer))
        }
        .padding(JotUI.Spacing.m)
    }
    
    private var addIsDisabled: Bool {
        let trimmedTerm = newTerm.trimmingCharacters(in: .whitespacesAndNewlines)
        if isSnippetMode {
            let trimmedTrigger = newMisspelling.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmedTerm.isEmpty || trimmedTrigger.isEmpty
        } else {
            return trimmedTerm.isEmpty
        }
    }

    private var filtered: [FilteredEntry] {
        let base = entries.sorted {
            if $0.starred != $1.starred { return $0.starred }
            return $0.createdAt > $1.createdAt
        }
        let matching = search.isEmpty ? base : base.filter {
            $0.term.localizedCaseInsensitiveContains(search)
                || ($0.misspelling?.localizedCaseInsensitiveContains(search) ?? false)
        }
        return matching.map { FilteredEntry(entry: $0) }
    }

    private struct FilteredEntry: Identifiable {
        let entry: DictionaryEntry
        var id: UUID { entry.id }
    }

    private var searchBar: some View {
        HStack(spacing: JotUI.Spacing.xs) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField("Search dictionary", text: $search)
                .textFieldStyle(.plain)
                .font(JotUI.TypeScale.body(grad: grad))
            if !search.isEmpty {
                Button {
                    search = ""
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
        .padding(.horizontal, JotUI.Spacing.m)
        .padding(.bottom, JotUI.Spacing.s)
    }

    private var noMatchesState: some View {
        VStack(spacing: JotUI.Spacing.s) {
            Spacer()
            Image(systemName: "magnifyingglass")
                .font(.system(size: 24))
                .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                .accessibilityHidden(true)
            Text("No matching entries")
                .font(JotUI.TypeScale.title(grad: grad))
                .foregroundStyle(JotUI.Colors.onSurface)
            Button("Clear Search") { search = "" }
                .buttonStyle(.bordered)
                .controlSize(.small)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var entryList: some View {
        List(filtered) { item in
            let entry = item.entry
            let displayName = entry.isSnippet == true ? (entry.misspelling ?? entry.term) : entry.term
            HStack(spacing: JotUI.Spacing.s) {
                Button {
                    store.toggleStar(id: entry.id)
                    reload()
                } label: {
                    Image(systemName: entry.starred ? "star.fill" : "star")
                        .foregroundStyle(entry.starred ? JotUI.Colors.gYellow : JotUI.Colors.onSurfaceVariant.opacity(0.5))
                }
                .buttonStyle(.plain)
                .help(entry.starred ? (entry.isSnippet == true ? "Unstar snippet" : "Unstar word") : (entry.isSnippet == true ? "Star snippet" : "Star word"))
                .accessibilityLabel(entry.starred ? "Unstar \(displayName)" : "Star \(displayName)")

                VStack(alignment: .leading, spacing: 2) {
                    if entry.isSnippet == true {
                        Text("\"\(entry.misspelling ?? "")\" expands to:")
                            .font(JotUI.TypeScale.labelSmall(grad: grad))
                            .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                        Text(entry.term)
                            .font(JotUI.TypeScale.body(grad: grad))
                            .foregroundStyle(JotUI.Colors.onSurface)
                            .lineLimit(3)
                    } else {
                        Text(entry.term)
                            .font(JotUI.TypeScale.body(grad: grad))
                            .foregroundStyle(JotUI.Colors.onSurface)
                        if let misspelling = entry.misspelling, !misspelling.isEmpty {
                            Text("\"\(misspelling)\" → \(entry.term)")
                                .font(JotUI.TypeScale.labelSmall(grad: grad))
                                .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                        }
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    editorTarget = EditorTarget(entry: entry, isSnippet: entry.isSnippet == true)
                }
                Spacer()
                Button {
                    editorTarget = EditorTarget(entry: entry, isSnippet: entry.isSnippet == true)
                } label: {
                    Image(systemName: "pencil")
                        .font(.system(size: 11))
                        .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                }
                .buttonStyle(.plain)
                .help(entry.isSnippet == true ? "Edit snippet" : "Edit word")
                .accessibilityLabel("Edit \(displayName)")

                Button {
                    store.remove(id: entry.id)
                    reload()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10))
                        .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                }
                .buttonStyle(.plain)
                .help(entry.isSnippet == true ? "Remove snippet" : "Remove word")
                .accessibilityLabel("Remove \(displayName)")
            }
            .padding(.vertical, 2)
            .contextMenu {
                Button("Edit…") {
                    editorTarget = EditorTarget(entry: entry, isSnippet: entry.isSnippet == true)
                }
                Button(entry.starred ? "Unstar" : "Star") {
                    store.toggleStar(id: entry.id)
                    reload()
                }
                Divider()
                Button("Delete", role: .destructive) {
                    store.remove(id: entry.id)
                    reload()
                }
            }
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
    }

    private var emptyState: some View {
        VStack(spacing: JotUI.Spacing.s) {
            Spacer()
            Image(systemName: "character.book.closed")
                .font(.system(size: 28))
                .foregroundStyle(JotUI.Colors.onSurfaceVariant)
            Text("Teach it your words")
                .font(JotUI.TypeScale.title(grad: grad))
                .foregroundStyle(JotUI.Colors.onSurface)
            Text("Names, jargon, product terms — add them once,\nthey're spelled right in every dictation.")
                .font(JotUI.TypeScale.body(grad: grad))
                .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                .multilineTextAlignment(.center)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var footerSummary: String {
        let hasSnippets = entries.contains { $0.isSnippet == true }
        if hasSnippets {
            return "\(entries.count) \(entries.count == 1 ? "entry" : "entries")"
        }
        return "\(entries.count) \(entries.count == 1 ? "word" : "words")"
    }

    private var footer: some View {
        HStack {
            Text(feedback ?? footerSummary)
                .font(JotUI.TypeScale.labelSmall(grad: grad))
                .foregroundStyle(feedback == nil ? JotUI.Colors.onSurfaceVariant : JotUI.Colors.primary)
            Spacer()
            Button("Import CSV…", action: importCSV)
                .font(JotUI.TypeScale.labelSmall(grad: grad))
            Button("Export CSV…", action: exportCSV)
                .font(JotUI.TypeScale.labelSmall(grad: grad))
                .disabled(entries.isEmpty)
        }
        .buttonStyle(.link)
        .padding(JotUI.Spacing.m)
    }

    // MARK: - Actions

    private func add() {
        guard !addIsDisabled else { return }
        let trimmedTerm = newTerm.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedMisspelling = newMisspelling.trimmingCharacters(in: .whitespacesAndNewlines)
        guard store.add(term: trimmedTerm, misspelling: trimmedMisspelling.isEmpty ? nil : trimmedMisspelling, isSnippet: isSnippetMode) else {
            if isSnippetMode {
                showFeedback("Trigger already exists or empty")
            } else {
                showFeedback(trimmedTerm.count > 60 ? "Keep terms under 60 characters" : "Already in your dictionary")
            }
            return
        }
        newTerm = ""
        newMisspelling = ""
        reload()
    }

    private func reload() {
        entries = store.entries()
    }

    private func showFeedback(_ message: String) {
        feedbackTask?.cancel()
        feedback = message
        feedbackTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else { return }
            feedback = nil
        }
    }

    private func importCSV() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.commaSeparatedText, .plainText]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url,
              let csv = try? String(contentsOf: url, encoding: .utf8) else { return }
        let count = store.importCSV(csv)
        Log.ui.info("Dictionary: imported \(count) entries")
        reload()
        showFeedback(count == 0 ? "Nothing new to import" : "Imported \(count) \(count == 1 ? "entry" : "entries")")
    }

    private func exportCSV() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "sayo-dictionary.csv"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try store.exportCSV().write(to: url, atomically: true, encoding: .utf8)
            showFeedback("Exported \(entries.count) \(entries.count == 1 ? "entry" : "entries")")
        } catch {
            Log.ui.error("Dictionary export failed: \(error)")
            showFeedback("Export failed — couldn't write the file")
        }
    }
}

// MARK: - In-Place Entry & Multi-Line Snippet Editor

private struct DictionaryEntryEditorSheet: View {
    let existing: DictionaryEntry?
    let onSave: (_ term: String, _ misspelling: String?, _ isSnippet: Bool) -> Bool

    @Environment(\.dismiss) private var dismiss
    @State private var isSnippet: Bool
    @State private var term: String
    @State private var misspelling: String
    @State private var errorMessage: String?

    init(
        existing: DictionaryEntry?,
        initialIsSnippet: Bool,
        onSave: @escaping (_ term: String, _ misspelling: String?, _ isSnippet: Bool) -> Bool
    ) {
        self.existing = existing
        self.onSave = onSave
        _isSnippet = State(initialValue: existing?.isSnippet ?? initialIsSnippet)
        _term = State(initialValue: existing?.term ?? "")
        _misspelling = State(initialValue: existing?.misspelling ?? "")
    }

    private var canSave: Bool {
        let trimmedTerm = term.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedMisspelling = misspelling.trimmingCharacters(in: .whitespacesAndNewlines)
        if isSnippet {
            return !trimmedTerm.isEmpty && !trimmedMisspelling.isEmpty
        }
        return !trimmedTerm.isEmpty && trimmedTerm.count <= 60
    }

    var body: some View {
        VStack(alignment: .leading, spacing: JotUI.Spacing.m) {
            Text(existing == nil ? (isSnippet ? "New Snippet" : "New Dictionary Word") : (isSnippet ? "Edit Snippet" : "Edit Dictionary Word"))
                .font(JotUI.TypeScale.title())

            if isSnippet {
                VStack(alignment: .leading, spacing: JotUI.Spacing.xs) {
                    Text("Spoken trigger phrase")
                        .font(JotUI.TypeScale.labelSmall())
                        .foregroundStyle(.secondary)
                    TextField("e.g., my signature", text: $misspelling)
                        .textFieldStyle(.roundedBorder)
                }

                VStack(alignment: .leading, spacing: JotUI.Spacing.xs) {
                    Text("Expands to (multi-line supported)")
                        .font(JotUI.TypeScale.labelSmall())
                        .foregroundStyle(.secondary)
                    TextEditor(text: $term)
                        .font(JotUI.TypeScale.body())
                        .frame(height: 130)
                        .padding(4)
                        .background(RoundedRectangle(cornerRadius: JotUI.Radius.small).fill(JotUI.Colors.surfaceContainer))
                        .overlay(
                            RoundedRectangle(cornerRadius: JotUI.Radius.small)
                                .strokeBorder(JotUI.Colors.outlineVariant, lineWidth: 1)
                        )
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("Insert dynamic placeholder (evaluated locally)")
                        .font(JotUI.TypeScale.labelSmall())
                        .foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        ForEach(SnippetTemplateEngine.supportedVariables, id: \.token) { variable in
                            Button(variable.token) {
                                term += variable.token
                            }
                            .font(JotUI.TypeScale.code)
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .help("Insert \(variable.label)")
                            .accessibilityLabel("Insert \(variable.label) placeholder")
                        }
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: JotUI.Spacing.xs) {
                    Text("Correct spelling (max 60 characters)")
                        .font(JotUI.TypeScale.labelSmall())
                        .foregroundStyle(.secondary)
                    TextField("e.g., Kubernetes", text: $term)
                        .textFieldStyle(.roundedBorder)
                }

                VStack(alignment: .leading, spacing: JotUI.Spacing.xs) {
                    Text("Gemini hears it as… (optional)")
                        .font(JotUI.TypeScale.labelSmall())
                        .foregroundStyle(.secondary)
                    TextField("e.g., cooper netties", text: $misspelling)
                        .textFieldStyle(.roundedBorder)
                }
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(JotUI.TypeScale.labelSmall())
                    .foregroundStyle(JotUI.Colors.error)
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                if isSnippet {
                    Button("Save", action: commit)
                        .keyboardShortcut(.return, modifiers: .command)
                        .disabled(!canSave)
                } else {
                    Button("Save", action: commit)
                        .keyboardShortcut(.defaultAction)
                        .disabled(!canSave)
                }
            }
        }
        .padding(JotUI.Spacing.l)
        .frame(width: 480)
    }

    private func commit() {
        let cleanMisspelling = misspelling.trimmingCharacters(in: .whitespacesAndNewlines)
        let saved = onSave(
            term,
            cleanMisspelling.isEmpty ? nil : cleanMisspelling,
            isSnippet
        )
        if saved {
            dismiss()
        } else {
            errorMessage = isSnippet
                ? "That trigger phrase is already in use or empty."
                : "That word already exists or exceeds 60 characters."
        }
    }
}
