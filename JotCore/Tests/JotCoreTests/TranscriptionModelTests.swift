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

import XCTest
@testable import JotCore

final class TranscriptionModelTests: XCTestCase {

    override func tearDown() {
        for key in [
            "batchTranscriptionModel",
            "liveTranscriptionModel",
            "transcribeModelOverride",
            "liveTranscribeModelOverride",
            "cleanupModelOverride",
        ] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        super.tearDown()
    }

    func testCatalogIdentifiersDefaultsAndPairing() {
        XCTAssertEqual(BatchTranscriptionModel.default, .geminiTranscribe1)
        XCTAssertEqual(BatchTranscriptionModel.geminiTranscribe1.rawValue, "gemini-transcribe-1")
        XCTAssertEqual(BatchTranscriptionModel.gemini35Transcribe.rawValue, "gemini-3.5-transcribe")

        XCTAssertEqual(LiveTranscriptionModel.default, .geminiTranscribeLive1)
        XCTAssertEqual(LiveTranscriptionModel.geminiTranscribeLive1.rawValue, "gemini-transcribe-live-1")
        XCTAssertEqual(LiveTranscriptionModel.gemini35TranscribeLive.rawValue, "gemini-3.5-transcribe-live")

        for batch in BatchTranscriptionModel.allCases {
            XCTAssertEqual(batch.pairedLiveModel.pairedBatchModel, batch)
            XCTAssertFalse(batch.displayName.isEmpty)
        }
        for live in LiveTranscriptionModel.allCases {
            XCTAssertEqual(live.pairedBatchModel.pairedLiveModel, live)
            XCTAssertFalse(live.displayName.isEmpty)
        }
    }

    func testSettingsStoreResolvesPresetsAndOverridesInOrder() {
        let store = SettingsStore()

        // Fresh defaults resolve to Gemini Transcribe 1 + Live 1.
        XCTAssertEqual(store.batchTranscriptionModel, .geminiTranscribe1)
        XCTAssertEqual(store.liveTranscriptionModel, .geminiTranscribeLive1)
        XCTAssertEqual(store.geminiConfig.transcribeModel, "gemini-transcribe-1")
        XCTAssertEqual(store.geminiConfig.liveTranscribeModel, "gemini-transcribe-live-1")
        XCTAssertFalse(store.hasEffectiveTranscribeModelOverride)
        XCTAssertFalse(store.hasEffectiveLiveTranscribeModelOverride)

        // Switching presets updates geminiConfig immediately.
        store.setBatchTranscriptionModel(.gemini35Transcribe)
        store.setLiveTranscriptionModel(.gemini35TranscribeLive)
        XCTAssertEqual(store.geminiConfig.transcribeModel, "gemini-3.5-transcribe")
        XCTAssertEqual(store.geminiConfig.liveTranscribeModel, "gemini-3.5-transcribe-live")

        // Valid Advanced overrides take precedence over presets.
        store.setTranscribeModelOverride("gemini-transcribe-2-preview")
        store.setLiveTranscribeModelOverride("gemini-transcribe-live-2-preview")
        XCTAssertTrue(store.hasEffectiveTranscribeModelOverride)
        XCTAssertTrue(store.hasEffectiveLiveTranscribeModelOverride)
        XCTAssertEqual(store.geminiConfig.transcribeModel, "gemini-transcribe-2-preview")
        XCTAssertEqual(store.geminiConfig.liveTranscribeModel, "gemini-transcribe-live-2-preview")

        // Invalid overrides are ignored and fall back to the selected preset (not the default).
        store.setTranscribeModelOverride("models/gemini-transcribe-1")
        store.setLiveTranscribeModelOverride("../bad live model")
        XCTAssertFalse(store.hasEffectiveTranscribeModelOverride)
        XCTAssertFalse(store.hasEffectiveLiveTranscribeModelOverride)
        XCTAssertEqual(store.geminiConfig.transcribeModel, "gemini-3.5-transcribe")
        XCTAssertEqual(store.geminiConfig.liveTranscribeModel, "gemini-3.5-transcribe-live")

        // Clearing overrides keeps the chosen presets.
        store.setTranscribeModelOverride(nil)
        store.setLiveTranscribeModelOverride(nil)
        XCTAssertEqual(store.geminiConfig.transcribeModel, "gemini-3.5-transcribe")
        XCTAssertEqual(store.geminiConfig.liveTranscribeModel, "gemini-3.5-transcribe-live")
    }

    func testLiveSetupFrameEncodesEveryBuiltInModelAndNeverSendsLanguageCodes() throws {
        for model in LiveTranscriptionModel.allCases {
            for smart in [true, false] {
                for vocabulary in [[], ["Sayo", "Kubernetes"]] {
                    let frameData = LiveProtocol.setupFrame(
                        LiveSetup(model: model.rawValue, smart: smart, customVocabulary: vocabulary)
                    )
                    let root = try XCTUnwrap(JSONSerialization.jsonObject(with: frameData) as? [String: Any])
                    let setup = try XCTUnwrap(root["setup"] as? [String: Any])
                    XCTAssertEqual(setup["model"] as? String, "models/\(model.rawValue)")

                    let genConfig = try XCTUnwrap(setup["generationConfig"] as? [String: Any])
                    XCTAssertEqual(genConfig["responseModalities"] as? [String], ["TEXT"])

                    let transcription = try XCTUnwrap(setup["inputAudioTranscription"] as? [String: Any])
                    XCTAssertEqual(transcription["mode"] as? String, smart ? "SMART" : "VERBATIM")
                    XCTAssertNil(transcription["languageCodes"])
                    XCTAssertNil(transcription["language_codes"])
                    if vocabulary.isEmpty {
                        XCTAssertNil(transcription["customVocabulary"])
                    } else {
                        XCTAssertEqual(transcription["customVocabulary"] as? [String], vocabulary)
                    }

                    let realtime = try XCTUnwrap(setup["realtimeInputConfig"] as? [String: Any])
                    let vad = try XCTUnwrap(realtime["automaticActivityDetection"] as? [String: Any])
                    XCTAssertEqual(vad["disabled"] as? Bool, true)
                }
            }
        }
    }

    func testInteractionsEnvelopeParsesStepsAndOutputsShapes() throws {
        let stepsJSON = """
        {"id":"i-1","model":"gemini-transcribe-1","status":"completed",
         "steps":[{"type":"model_output","content":[{"type":"text","text":"Ship on Friday."}]}]}
        """.data(using: .utf8)!
        XCTAssertEqual(try GeminiClient.extractInteractionText(from: stepsJSON), "Ship on Friday.")

        let outputsJSON = """
        {"id":"i-2","model":"gemini-transcribe-1","status":"completed",
         "outputs":[
           {"type":"thought","text":"ignore me"},
           {"type":"text","text":"Hello "},
           {"type":"text","text":"world."}
         ]}
        """.data(using: .utf8)!
        XCTAssertEqual(try GeminiClient.extractInteractionText(from: outputsJSON), "Hello world.")

        let emptyOutputsJSON = #"{"status":"completed","outputs":[]}"#.data(using: .utf8)!
        XCTAssertEqual(try GeminiClient.extractInteractionText(from: emptyOutputsJSON), "")
    }

    func testModelScopedErrorDetection() {
        XCTAssertTrue(
            GeminiClient.isModelScopedError(
                message: "Model 'gemini-transcribe-1' not found.",
                modelLabel: "gemini-transcribe-1"
            )
        )
        XCTAssertTrue(
            GeminiClient.isModelScopedError(
                message: "Permission denied for requested model.",
                modelLabel: "gemini-transcribe-1"
            )
        )
        XCTAssertFalse(
            GeminiClient.isModelScopedError(
                message: "The requested URL /v1beta/interactions was not found on this server.",
                modelLabel: "gemini-transcribe-1"
            )
        )
        XCTAssertFalse(
            GeminiClient.isModelScopedError(
                message: nil,
                modelLabel: "gemini-transcribe-1"
            )
        )
    }

    func testLiveStatsIsolatesCountersAndStreaksPerModel() {
        let defaults = UserDefaults(suiteName: "live-stats-per-model-\(UUID().uuidString)")!
        let live1 = LiveStats(defaults: defaults, model: LiveTranscriptionModel.geminiTranscribeLive1.rawValue)
        let live35 = LiveStats(defaults: defaults, model: LiveTranscriptionModel.gemini35TranscribeLive.rawValue)

        for _ in 0..<LiveStats.failureLimit {
            live1.recordFallback(.neverOpened)
        }
        XCTAssertTrue(live1.shouldStopTrying)
        XCTAssertFalse(live35.shouldStopTrying, "switching live models must not inherit another model's failure streak")
        XCTAssertEqual(live35.attempts, 0)

        live35.recordSuccess()
        XCTAssertEqual(live35.attempts, 1)
        XCTAssertEqual(live35.successes, 1)
        XCTAssertEqual(live1.attempts, LiveStats.failureLimit)
        XCTAssertTrue(live1.shouldStopTrying)

        live1.clearStreak()
        XCTAssertFalse(live1.shouldStopTrying)
        XCTAssertEqual(live1.attempts, LiveStats.failureLimit, "clearing streak preserves historical attempt count")
    }

    func testVocabularySuppressionIsScopedPerModel() {
        let suppression = GeminiTranscriptionService.Suppression()
        let vocab = ["Sayo", "Kubernetes"]

        XCTAssertFalse(suppression.isBlocked(vocab, forModel: "gemini-transcribe-1"))
        suppression.block(vocab, forModel: "gemini-transcribe-1")

        XCTAssertTrue(suppression.isBlocked(vocab, forModel: "gemini-transcribe-1"))
        XCTAssertFalse(
            suppression.isBlocked(vocab, forModel: "gemini-3.5-transcribe"),
            "switching models must give Dictionary vocabulary a clean try"
        )
        XCTAssertFalse(
            suppression.isBlocked(["Sayo"], forModel: "gemini-transcribe-1"),
            "editing the Dictionary must un-suppress vocabulary"
        )
    }

    func testHistoryStorePersistsAndExportsModelID() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sayo-model-id-history-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try HistoryStore(databaseURL: dir.appendingPathComponent("history.sqlite"))
        let id = UUID()
        let folder = dir.appendingPathComponent(id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        var meta = SessionMeta(id: id, startedAt: Date(), status: .inserted)
        meta.rawTranscript = "Ship it."
        meta.cleanedTranscript = "Ship it."
        meta.modelID = "gemini-transcribe-1/smart"
        meta.write(to: folder)
        store.upsert(meta: meta, folder: folder)

        let records = store.records()
        XCTAssertEqual(records.first?.modelID, "gemini-transcribe-1/smart")

        let json = HistoryExporter.export(records, format: .json)
        let data = try XCTUnwrap(json.data(using: .utf8))
        let parsed = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        XCTAssertEqual(parsed.first?["modelID"] as? String, "gemini-transcribe-1/smart")
    }
}
