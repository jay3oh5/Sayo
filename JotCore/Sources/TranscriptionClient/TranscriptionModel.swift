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

/// Built-in Gemini batch transcription models selectable in Settings.
///
/// Users can still pin any future or preview model ID via Settings → Advanced;
/// this catalog covers the supported presets with human-readable labels and
/// paired live models.
public enum BatchTranscriptionModel: String, CaseIterable, Identifiable, Codable, Sendable {
    case geminiTranscribe1 = "gemini-transcribe-1"
    case gemini35Transcribe = "gemini-3.5-transcribe"

    public static let `default`: BatchTranscriptionModel = .geminiTranscribe1

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .geminiTranscribe1: return "Gemini Transcribe 1"
        case .gemini35Transcribe: return "Gemini 3.5 Transcribe"
        }
    }

    public var subtitle: String {
        switch self {
        case .geminiTranscribe1: return "Latest generation"
        case .gemini35Transcribe: return "Previous generation"
        }
    }

    /// Matching live streaming model from the same generation.
    public var pairedLiveModel: LiveTranscriptionModel {
        switch self {
        case .geminiTranscribe1: return .geminiTranscribeLive1
        case .gemini35Transcribe: return .gemini35TranscribeLive
        }
    }
}

/// Built-in Gemini live streaming transcription models selectable in Settings.
public enum LiveTranscriptionModel: String, CaseIterable, Identifiable, Codable, Sendable {
    case geminiTranscribeLive1 = "gemini-transcribe-live-1"
    case gemini35TranscribeLive = "gemini-3.5-transcribe-live"

    public static let `default`: LiveTranscriptionModel = .geminiTranscribeLive1

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .geminiTranscribeLive1: return "Gemini Transcribe Live 1"
        case .gemini35TranscribeLive: return "Gemini 3.5 Transcribe Live"
        }
    }

    public var subtitle: String {
        switch self {
        case .geminiTranscribeLive1: return "Latest generation"
        case .gemini35TranscribeLive: return "Previous generation"
        }
    }

    /// Matching batch model from the same generation.
    public var pairedBatchModel: BatchTranscriptionModel {
        switch self {
        case .geminiTranscribeLive1: return .geminiTranscribe1
        case .gemini35TranscribeLive: return .gemini35Transcribe
        }
    }
}
