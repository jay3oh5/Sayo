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

import Foundation

/// The transcription pipeline.
///
///   CAF → FLAC → interactions (mode: smart, custom_vocabulary)
///       → [optional] flash-lite cleanup for per-app tone → validation gate
///       → ReplacementEngine → inserted text.
///
/// The model now does filler removal, self-correction collapse and list
/// formatting itself, so the default path is ONE call. The cleanup pass survives
/// as an opt-in because it is the only thing that carries per-app tone.
///
/// Rules unchanged: one silent retry on transient transcribe failures; cleanup
/// has a hard deadline and NEVER blocks a good transcript; every failure is a
/// typed TranscriptionError mapping to the failure matrix.
public struct GeminiTranscriptionService: TranscriptionServicing {
    private let client: GeminiClient
    private let settings: SettingsStore

    public init(client: GeminiClient, settings: SettingsStore = SettingsStore()) {
        self.client = client
        self.settings = settings
    }

    public func transcribe(audioURL: URL, durationSeconds: Double, context: DictationContext) async throws -> TranscriptionResult {
        let config = settings.geminiConfig
        let flacURL = audioURL.deletingLastPathComponent().appendingPathComponent("audio.flac")

        let encoded = try FLACEncoder.encode(cafURL: audioURL, flacURL: flacURL)
        Log.transcription.info("FLAC \(encoded.byteCount) bytes in \(Int(encoded.encodeSeconds * 1000))ms")
        let flacData = try Data(contentsOf: encoded.url)
        // The FLAC is derived data (re-encoded from the CAF on any retry) — once
        // it's in memory the file is pure duplication. Storage policy: the CAF is
        // the only audio artifact that persists.
        try? FileManager.default.removeItem(at: encoded.url)

        let activeModeID = settings.activeModeID
        let resolvedMode = ModeStore().resolveMode(activeModeID: activeModeID, bundleID: context.targetAppBundleID)
        let effectivePolicy = Self.effectiveFormattingPolicy(
            basePolicy: settings.formattingPolicy,
            activeModeID: activeModeID,
            resolvedMode: resolvedMode
        )
        // Read once per dictation: a toggle flipped mid-flight must not change
        // the rules this transcript is being produced under.
        let vocabulary = Self.vocabularyIfEnabled(forModel: config.transcribeModel)
        let deadline = TimeoutPolicy.overallDeadline(audioDuration: durationSeconds)
        var raw = try await transcribeWithRetry(
            flacData: flacData, config: config, policy: effectivePolicy,
            vocabulary: vocabulary, deadline: deadline
        )

        var trimmedRaw = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedRaw.isEmpty, durationSeconds >= 0.6 {
            // F9a second chance: an empty result on real audio is sometimes model
            // nondeterminism — one re-send before surfacing anything (audit L25).
            Log.transcription.info("empty transcript on \(String(format: "%.1f", durationSeconds))s audio — one re-send")
            // NB: goes through the same policy-aware call as the primary path.
            // Sending this one down the old endpoint would leave a rare branch
            // silently on a different pipeline.
            raw = (try? await sendTranscribe(
                flacData: flacData, config: config, policy: effectivePolicy,
                vocabulary: vocabulary, deadline: deadline
            )) ?? ""
            trimmedRaw = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !trimmedRaw.isEmpty else {
            // The coordinator classifies silence vs dropped-transcript by energy.
            throw TranscriptionError.emptyTranscript
        }

        let cleaned = await postProcess(
            raw: trimmedRaw,
            resolvedMode: resolvedMode,
            effectivePolicy: effectivePolicy,
            context: context,
            config: config
        )
        let baseModel = "\(config.transcribeModel)/\(effectivePolicy.mode.rawValue)"
        let modelID = effectivePolicy.cleanupPass ? "\(baseModel)+\(config.cleanupModel)" : baseModel
        return TranscriptionResult(
            rawTranscript: trimmedRaw,
            cleanedTranscript: cleaned,
            modelID: modelID
        )
    }

    /// Pure policy resolver shared by batch and live transcription:
    /// - Verbatim (`disablesCleanup`) forces verbatim + no rewrite pass.
    /// - An explicit active mode, OR a per-app rule targeting a custom or
    ///   transformative mode (e.g. Bullet Points), engages the cleanup pass.
    /// - Built-in per-app tone modes respect the user's opt-in `cleanupPass` toggle.
    public static func effectiveFormattingPolicy(
        basePolicy: SettingsStore.FormattingPolicy,
        activeModeID: String?,
        resolvedMode: WritingMode?
    ) -> SettingsStore.FormattingPolicy {
        if resolvedMode?.disablesCleanup == true {
            return SettingsStore.FormattingPolicy(nativeSmart: false, cleanupPass: false)
        }
        if let resolvedMode, !resolvedMode.instruction.isEmpty,
           (activeModeID != nil || !resolvedMode.isBuiltIn || resolvedMode.allowsTransformativeRewrite) {
            return SettingsStore.FormattingPolicy(nativeSmart: basePolicy.nativeSmart, cleanupPass: true)
        }
        return basePolicy
    }

    /// Runs the exact same Writing Mode cleanup, validation gate, snippet expansion,
    /// and dictionary replacement pass for a completed Live transcription stream.
    public func postProcessLiveTranscript(
        raw: String,
        context: DictationContext,
        baseModelID: String
    ) async -> TranscriptionResult {
        let config = settings.geminiConfig
        let activeModeID = settings.activeModeID
        let resolvedMode = ModeStore().resolveMode(activeModeID: activeModeID, bundleID: context.targetAppBundleID)
        let effectivePolicy = Self.effectiveFormattingPolicy(
            basePolicy: settings.formattingPolicy,
            activeModeID: activeModeID,
            resolvedMode: resolvedMode
        )
        let cleaned = await postProcess(
            raw: raw,
            resolvedMode: resolvedMode,
            effectivePolicy: effectivePolicy,
            context: context,
            config: config
        )
        let modelID = effectivePolicy.cleanupPass ? "\(baseModelID)+\(config.cleanupModel)" : baseModelID
        return TranscriptionResult(rawTranscript: raw, cleanedTranscript: cleaned, modelID: modelID)
    }

    private func postProcess(
        raw: String,
        resolvedMode: WritingMode?,
        effectivePolicy: SettingsStore.FormattingPolicy,
        context: DictationContext,
        config: GeminiConfig
    ) async -> String {
        guard effectivePolicy.cleanupPass else {
            // Dictionary rules are a HARD guarantee — they apply on every path
            // (audit L9). The gate is deliberately NOT run here: with no second
            // model there is no independent reference, and validate(raw:X, cleaned:X)
            // passes trivially, so running it would be theatre rather than safety.
            let rules = DictionaryStore().replacementRules()
            let snippetContext = SnippetTemplateEngine.Context.live(
                appName: context.targetAppName,
                allowClipboardRead: context.allowLiveClipboard
            )
            return ReplacementEngine.apply(rules, to: raw, snippetContext: snippetContext)
        }
        return await cleanupOrFallback(raw: raw, mode: resolvedMode, context: context, config: config)
    }

    // MARK: - Stages

    /// Vocabulary is suppressed once it has PROVABLY broken a request for a model.
    ///
    /// Keyed on `(model, vocabulary)` rather than a bare flag: editing the
    /// Dictionary or switching transcription models changes the key and we try
    /// again, so one bad entry or model quirk cannot disable the feature until
    /// relaunch with nothing telling the user why.
    private static let vocabularySuppressed = Suppression()
    final class Suppression: @unchecked Sendable {
        private struct Key: Equatable {
            let model: String
            let vocabulary: [String]
        }

        private let lock = NSLock()
        private var blocked: Key?

        func isBlocked(_ vocabulary: [String], forModel model: String) -> Bool {
            lock.lock(); defer { lock.unlock() }
            return blocked == Key(model: model, vocabulary: vocabulary)
        }

        func block(_ vocabulary: [String], forModel model: String) {
            lock.lock()
            blocked = Key(model: model, vocabulary: vocabulary)
            lock.unlock()
        }
    }

    private static func vocabularyIfEnabled(forModel model: String) -> [String] {
        let vocabulary = DictionaryStore().sanitizedVocabulary()
        return vocabularySuppressed.isBlocked(vocabulary, forModel: model) ? [] : vocabulary
    }

    /// The ONE place a transcription request is sent. Every caller — primary,
    /// silent retry, and the empty-transcript second chance — goes through here.
    private func sendTranscribe(
        flacData: Data, config: GeminiConfig, policy: SettingsStore.FormattingPolicy,
        vocabulary: [String], deadline: TimeInterval
    ) async throws -> String {
        // The transport decision lives in ONE place so the fail-open retry below
        // cannot silently switch endpoints half way through a recovery.
        func send(_ terms: [String]) async throws -> String {
            if settings.usesLegacyTranscribeEndpoint {
                // Verbatim only — `mode` returns an empty transcript on this
                // endpoint. The tone pass, if enabled, still runs on top.
                return try await client.transcribe(
                    flacData: flacData, model: config.transcribeModel,
                    endpoint: config.endpoint, deadline: deadline, customVocabulary: terms
                )
            }
            return try await client.transcribeInteraction(
                audio: flacData, model: config.transcribeModel, endpoint: config.endpoint,
                mode: policy.mode, customVocabulary: terms, deadline: deadline
            )
        }

        do {
            return try await send(vocabulary)
        } catch TranscriptionError.badRequest(let message) where !vocabulary.isEmpty {
            // Fail open. badRequest is deliberately terminal everywhere else, but
            // one strange dictionary entry must never be able to break a user's
            // own dictation. Covers BOTH transports — the legacy endpoint carries
            // vocabulary too.
            Log.transcription.error("transcribe rejected with vocabulary (\(message, privacy: .private)) — retrying without it")
            let text = try await send([])
            // Only latch once the vocabulary-free retry SUCCEEDS. If it also
            // fails, the vocabulary was innocent — and a bad API key returns 400
            // here, not 401, so latching eagerly would disable the Dictionary for
            // the rest of the launch over an auth problem.
            Self.vocabularySuppressed.block(vocabulary, forModel: config.transcribeModel)
            return text
        }
    }

    private func transcribeWithRetry(
        flacData: Data, config: GeminiConfig, policy: SettingsStore.FormattingPolicy,
        vocabulary: [String], deadline: TimeInterval
    ) async throws -> String {
        do {
            return try await sendTranscribe(
                flacData: flacData, config: config, policy: policy,
                vocabulary: vocabulary, deadline: deadline
            )
        } catch let error as TranscriptionError {
            switch error {
            case .network, .timeout:
                // One silent retry for transient classes (audio is safe on disk).
                Log.transcription.info("transcribe retrying after \(String(describing: error), privacy: .public)")
                try await Task.sleep(nanoseconds: 500_000_000)
                return try await sendTranscribe(
                    flacData: flacData, config: config, policy: policy,
                    vocabulary: vocabulary, deadline: deadline
                )
            default:
                throw error
            }
        }
    }

    private func cleanupOrFallback(raw: String, mode: WritingMode?, context: DictationContext, config: GeminiConfig) async -> String {
        let dictionary = DictionaryStore()
        let prompt = PromptV1.cleanupPrompt(
            raw: raw,
            mode: mode,
            vocabulary: dictionary.sanitizedVocabulary(),
            spellings: dictionary.spellings()
        )
        let transformative = mode?.allowsTransformativeRewrite ?? false
        let deadline = transformative ? TimeoutPolicy.cleanupTransformative : TimeoutPolicy.cleanupStandard
        let snippetContext = SnippetTemplateEngine.Context.live(
            appName: context.targetAppName,
            allowClipboardRead: context.allowLiveClipboard
        )
        do {
            let response = try await client.cleanup(
                prompt: prompt, model: config.cleanupModel,
                endpoint: config.endpoint, deadline: deadline
            )
            let cleaned = ValidationGate.stripArtifacts(response)
            let verdict = ValidationGate.validate(
                raw: raw,
                cleaned: cleaned,
                allowsTransformativeRewrite: transformative
            )
            guard verdict.accepted else {
                if transformative {
                    Log.transcription.warning("transformative mode gate REJECTED (\(verdict.reason ?? "?", privacy: .public)) — inserting raw")
                } else {
                    let trips = settings.recordGateTrip()
                    Log.transcription.warning("cleanup gate REJECTED (\(verdict.reason ?? "?", privacy: .public), trip #\(trips) in 24h) — inserting raw")
                    autoDegradeIfNeeded(trips: trips)
                }
                return ReplacementEngine.apply(dictionary.replacementRules(), to: raw, snippetContext: snippetContext)
            }
            // The dictionary's hard guarantee: explicit wrong→right rules always win.
            return ReplacementEngine.apply(dictionary.replacementRules(), to: cleaned, snippetContext: snippetContext)
        } catch {
            // Deadline miss / network hiccup on cleanup never costs the dictation —
            // and the dictionary guarantee still holds (audit L9).
            Log.transcription.info("cleanup unavailable (\(String(describing: error), privacy: .public)) — inserting raw")
            return ReplacementEngine.apply(dictionary.replacementRules(), to: raw, snippetContext: snippetContext)
        }
    }

    /// F11 auto-degrade (audit L10): three gate trips in 24h means cleanup can't
    /// be trusted right now — switch to exact transcription until re-enabled.
    private func autoDegradeIfNeeded(trips: Int) {
        guard trips >= 3, settings.smartCleanupPassEnabled else { return }
        settings.setSmartCleanupPass(false)
        NotificationCenter.default.post(name: .gtSmartFormattingAutoDegraded, object: nil)
        Log.transcription.warning("cleanup unreliable (3 gate trips in 24h) — tone pass auto-disabled; smart transcription unaffected")
    }
}
