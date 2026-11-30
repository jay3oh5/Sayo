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
import UniformTypeIdentifiers
import JotCore

/// Manages custom writing modes and editable per-app tone rules.
struct ModesView: View {
    private let modeStore = ModeStore()
    private let settings = SettingsStore()

    @State private var modes: [WritingMode] = []
    @State private var appRules: [AppModeRule] = []
    @State private var activeModeID: String = WritingMode.autoID
    @State private var editingMode: ModeEditorItem?
    @State private var confirmingResetRules = false
    @Environment(\.colorScheme) private var scheme
    private var grad: CGFloat { scheme == .dark ? 25 : 0 }

    private struct ModeEditorItem: Identifiable {
        let id = UUID()
        let existing: WritingMode?
    }

    var body: some View {
        Form {
            activeModeSection
            writingModesSection
            perAppRulesSection
        }
        .formStyle(.grouped)
        .onAppear(perform: reload)
        .onReceive(NotificationCenter.default.publisher(for: .gtSettingDidChange).receive(on: RunLoop.main)) { note in
            let changed = note.object as? String
            if changed == ModeStore.modesKey || changed == ModeStore.appRulesKey || changed == "activeModeID" {
                reload()
            }
        }
        .sheet(item: $editingMode) { item in
            ModeEditorSheet(existing: item.existing) { saved in
                if item.existing != nil {
                    modeStore.updateMode(saved)
                } else {
                    modeStore.addCustomMode(
                        name: saved.name,
                        icon: saved.icon,
                        instruction: saved.instruction,
                        allowsTransformativeRewrite: saved.allowsTransformativeRewrite,
                        pinned: saved.pinned
                    )
                }
                reload()
            }
        }
    }

    // MARK: - Sections

    private var activeModeSection: some View {
        Section {
            Picker("Active mode", selection: $activeModeID) {
                Text("Auto (Match active app)").tag(WritingMode.autoID)
                Divider()
                ForEach(modes) { mode in
                    Label(mode.name, systemImage: mode.icon).tag(mode.id)
                }
            }
            .onChange(of: activeModeID) { _, newValue in
                let target: String? = (newValue == WritingMode.autoID) ? nil : newValue
                if settings.activeModeID != target {
                    settings.setActiveModeID(target)
                }
            }
        } header: {
            Text("Current Override")
        } footer: {
            Text("In Auto mode, Sayo uses the per-app rule below when tone matching is on. Choosing a specific mode overrides every app until switched back to Auto.")
        }
    }

    private var writingModesSection: some View {
        Section {
            ForEach(modes) { mode in
                HStack(spacing: JotUI.Spacing.s) {
                    Button {
                        modeStore.togglePinned(id: mode.id)
                        reload()
                    } label: {
                        Image(systemName: mode.pinned ? "pin.fill" : "pin")
                            .font(.system(size: 11))
                            .foregroundStyle(mode.pinned ? JotUI.Colors.primary : JotUI.Colors.onSurfaceVariant.opacity(0.45))
                    }
                    .buttonStyle(.plain)
                    .help(mode.pinned ? "Remove from Cycle Mode rotation" : "Include in Cycle Mode rotation")
                    .accessibilityLabel(mode.pinned ? "Unpin \(mode.name)" : "Pin \(mode.name)")

                    Image(systemName: mode.icon)
                        .font(.system(size: 13))
                        .foregroundStyle(JotUI.Colors.primary)
                        .frame(width: 22)
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: JotUI.Spacing.xs) {
                            Text(mode.name)
                                .font(JotUI.TypeScale.body(grad: grad))
                                .foregroundStyle(JotUI.Colors.onSurface)
                            if activeModeID == mode.id {
                                Text("Active")
                                    .font(JotUI.TypeScale.labelSmall(grad: grad))
                                    .foregroundStyle(JotUI.Colors.primary)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1)
                                    .background(Capsule().fill(JotUI.Colors.primary.opacity(0.12)))
                            }
                            if mode.allowsTransformativeRewrite {
                                Text("Rewrite")
                                    .font(JotUI.TypeScale.labelSmall(grad: grad))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1)
                                    .background(Capsule().fill(Color.secondary.opacity(0.12)))
                            }
                        }
                        Text(modeSubtitle(for: mode))
                            .font(JotUI.TypeScale.labelSmall(grad: grad))
                            .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                            .lineLimit(2)
                    }

                    Spacer()

                    if mode.id != WritingMode.verbatimID && mode.id != WritingMode.neutralID {
                        Button("Edit") {
                            editingMode = ModeEditorItem(existing: mode)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .accessibilityLabel("Edit \(mode.name)")
                    }

                    if !mode.isBuiltIn {
                        Button {
                            modeStore.deleteMode(id: mode.id)
                            reload()
                        } label: {
                            Image(systemName: "trash")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Delete mode")
                        .accessibilityLabel("Delete \(mode.name)")
                    }
                }
                .padding(.vertical, 2)
            }
        } header: {
            HStack {
                Text("Writing Modes")
                Spacer()
                Button {
                    editingMode = ModeEditorItem(existing: nil)
                } label: {
                    Label("New Mode", systemImage: "plus")
                        .font(JotUI.TypeScale.labelSmall(grad: grad))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        } footer: {
            Text("Pinned modes appear in your Cycle Mode shortcut rotation alongside Auto.")
        }
    }

    private var perAppRulesSection: some View {
        Section {
            if appRules.isEmpty {
                Text("No app-specific rules yet. Add an app to automatically switch tone when dictating into it.")
                    .font(JotUI.TypeScale.body(grad: grad))
                    .foregroundStyle(.secondary)
            } else {
                ForEach(appRules) { rule in
                    HStack(spacing: JotUI.Spacing.s) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(rule.appName)
                                .font(JotUI.TypeScale.body(grad: grad))
                            Text(rule.bundleID)
                                .font(JotUI.TypeScale.code)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        Picker("Tone for \(rule.appName)", selection: bindingForRule(rule)) {
                            ForEach(modes) { mode in
                                Text(mode.name).tag(mode.id)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 160)

                        Button {
                            modeStore.removeAppRule(bundleID: rule.bundleID)
                            reload()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Remove rule for \(rule.appName)")
                        .accessibilityLabel("Remove rule for \(rule.appName)")
                    }
                    .padding(.vertical, 2)
                }
            }
        } header: {
            HStack {
                Text("Per-App Rules")
                Spacer()
                Menu {
                    let running = runningRegularApps()
                    if !running.isEmpty {
                        Section("Running Apps") {
                            ForEach(running, id: \.bundleID) { app in
                                Button(app.name) {
                                    modeStore.setAppRule(
                                        bundleID: app.bundleID,
                                        appName: app.name,
                                        modeID: WritingMode.workChatID
                                    )
                                    reload()
                                }
                            }
                        }
                        Divider()
                    }
                    Button("Choose Application…") {
                        chooseApplicationFromDisk()
                    }
                } label: {
                    Label("Add App", systemImage: "plus")
                        .font(JotUI.TypeScale.labelSmall(grad: grad))
                }
                .menuStyle(.borderedButton)
                .controlSize(.small)

                Button("Reset Defaults") {
                    confirmingResetRules = true
                }
                .buttonStyle(.link)
                .font(JotUI.TypeScale.labelSmall(grad: grad))
                .confirmationDialog(
                    "Reset per-app rules back to Sayo's defaults?",
                    isPresented: $confirmingResetRules
                ) {
                    Button("Reset Rules", role: .destructive) {
                        modeStore.resetAppRulesToDefaults()
                        reload()
                    }
                }
            }
        } footer: {
            Text("Applied automatically whenever Active mode is set to Auto and tone matching is enabled in Settings → Dictation.")
        }
    }

    // MARK: - Helpers

    private func reload() {
        modes = modeStore.modes()
        appRules = modeStore.appRules()
        activeModeID = settings.activeModeID ?? WritingMode.autoID
    }

    private func modeSubtitle(for mode: WritingMode) -> String {
        if mode.disablesCleanup {
            return "Word-for-word transcription with no cleanup pass."
        }
        if mode.instruction.isEmpty {
            return "Standard balanced cleanup with no special tone bias."
        }
        return mode.instruction
    }

    private func bindingForRule(_ rule: AppModeRule) -> Binding<String> {
        Binding(
            get: { rule.modeID },
            set: { newModeID in
                modeStore.setAppRule(bundleID: rule.bundleID, appName: rule.appName, modeID: newModeID)
                reload()
            }
        )
    }

    private func runningRegularApps() -> [(bundleID: String, name: String)] {
        var seen = Set(appRules.map { $0.bundleID.lowercased() })
        return NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }
            .compactMap { app -> (bundleID: String, name: String)? in
                guard let bid = app.bundleIdentifier,
                      let name = app.localizedName,
                      bid != Bundle.main.bundleIdentifier else {
                    return nil
                }
                let lowered = bid.lowercased()
                guard seen.insert(lowered).inserted else { return nil }
                return (bundleID: bid, name: name)
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private func chooseApplicationFromDisk() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.applicationBundle]
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        guard panel.runModal() == .OK, let url = panel.url,
              let bundle = Bundle(url: url),
              let bundleID = bundle.bundleIdentifier else {
            return
        }
        // Preserve an existing rule's chosen mode instead of silently overwriting it.
        if appRules.contains(where: { $0.bundleID.caseInsensitiveCompare(bundleID) == .orderedSame }) {
            return
        }
        let appName = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? url.deletingPathExtension().lastPathComponent
        modeStore.setAppRule(bundleID: bundleID, appName: appName, modeID: WritingMode.workChatID)
        reload()
    }
}

// MARK: - Mode Editor Sheet

private struct ModeEditorSheet: View {
    let existing: WritingMode?
    let onSave: (WritingMode) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var icon: String
    @State private var instruction: String
    @State private var allowsTransformative: Bool
    @State private var pinned: Bool

    private static let iconChoices: [(symbol: String, label: String)] = [
        ("sparkles", "Sparkles"),
        ("envelope.fill", "Email"),
        ("bubble.left.and.bubble.right.fill", "Work chat"),
        ("message.fill", "Message"),
        ("chevron.left.forwardslash.chevron.right", "Code"),
        ("list.bullet", "Bullet list"),
        ("doc.text.fill", "Document"),
        ("globe", "Globe"),
        ("pencil.and.outline", "Writing"),
        ("terminal.fill", "Terminal"),
        ("checklist", "Checklist"),
        ("bolt.fill", "Quick action"),
    ]

    init(existing: WritingMode?, onSave: @escaping (WritingMode) -> Void) {
        self.existing = existing
        self.onSave = onSave
        _name = State(initialValue: existing?.name ?? "")
        _icon = State(initialValue: existing?.icon ?? "sparkles")
        _instruction = State(initialValue: existing?.instruction ?? "")
        _allowsTransformative = State(initialValue: existing?.allowsTransformativeRewrite ?? true)
        _pinned = State(initialValue: existing?.pinned ?? true)
    }

    private var canSave: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: JotUI.Spacing.m) {
            Text(existing == nil ? "New Writing Mode" : "Edit Writing Mode")
                .font(JotUI.TypeScale.title())

            VStack(alignment: .leading, spacing: JotUI.Spacing.xs) {
                Text("Name")
                    .font(JotUI.TypeScale.labelSmall())
                    .foregroundStyle(.secondary)
                TextField("e.g., Concise Summary, Translate to English", text: $name)
                    .textFieldStyle(.roundedBorder)
            }

            VStack(alignment: .leading, spacing: JotUI.Spacing.xs) {
                Text("Icon")
                    .font(JotUI.TypeScale.labelSmall())
                    .foregroundStyle(.secondary)
                LazyVGrid(columns: Array(repeating: GridItem(.fixed(32), spacing: 8), count: 6), alignment: .leading, spacing: 8) {
                    ForEach(Self.iconChoices, id: \.symbol) { choice in
                        Button {
                            icon = choice.symbol
                        } label: {
                            Image(systemName: choice.symbol)
                                .font(.system(size: 13))
                                .frame(width: 28, height: 28)
                                .background(
                                    RoundedRectangle(cornerRadius: 6)
                                        .fill(icon == choice.symbol ? JotUI.Colors.primary : JotUI.Colors.surfaceContainer)
                                )
                                .foregroundStyle(icon == choice.symbol ? JotUI.Colors.onPrimary : JotUI.Colors.onSurface)
                        }
                        .buttonStyle(.plain)
                        .help(choice.label)
                        .accessibilityLabel("\(choice.label) icon")
                        .accessibilityAddTraits(icon == choice.symbol ? .isSelected : [])
                    }
                }
            }

            VStack(alignment: .leading, spacing: JotUI.Spacing.xs) {
                Text("Formatting Instruction")
                    .font(JotUI.TypeScale.labelSmall())
                    .foregroundStyle(.secondary)
                TextEditor(text: $instruction)
                    .font(JotUI.TypeScale.body())
                    .frame(height: 110)
                    .padding(4)
                    .background(RoundedRectangle(cornerRadius: JotUI.Radius.small).fill(JotUI.Colors.surfaceContainer))
                    .overlay(
                        RoundedRectangle(cornerRadius: JotUI.Radius.small)
                            .strokeBorder(JotUI.Colors.outlineVariant, lineWidth: 1)
                    )
            }

            Toggle("Allow transformative rewrites (e.g., bullets, translation, summary)", isOn: $allowsTransformative)
                .font(JotUI.TypeScale.body())

            Toggle("Include in Cycle Mode shortcut rotation", isOn: $pinned)
                .font(JotUI.TypeScale.body())

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") {
                    let result = WritingMode(
                        id: existing?.id ?? UUID().uuidString,
                        name: name,
                        icon: icon,
                        instruction: instruction,
                        isBuiltIn: existing?.isBuiltIn ?? false,
                        allowsTransformativeRewrite: allowsTransformative,
                        pinned: pinned,
                        disablesCleanup: existing?.disablesCleanup ?? false
                    )
                    onSave(result)
                    dismiss()
                }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!canSave)
            }
        }
        .padding(JotUI.Spacing.l)
        .frame(width: 460)
    }
}
