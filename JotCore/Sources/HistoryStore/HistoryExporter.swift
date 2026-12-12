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

public enum HistoryExportFormat: String, CaseIterable, Sendable {
    case markdown
    case plainText
    case json

    public var displayName: String {
        switch self {
        case .markdown: return "Markdown (.md)"
        case .plainText: return "Plain Text (.txt)"
        case .json: return "JSON (.json)"
        }
    }

    public var fileExtension: String {
        switch self {
        case .markdown: return "md"
        case .plainText: return "txt"
        case .json: return "json"
        }
    }

    public var defaultFileName: String {
        "sayo-history.\(fileExtension)"
    }
}

/// Formats dictation history records into portable Markdown, Plain Text, or JSON.
public enum HistoryExporter {
    private struct ExportItem: Codable {
        let id: String
        let startedAt: Date
        let status: String
        let targetAppName: String?
        let targetAppBundleID: String?
        let durationSeconds: Double?
        let transcript: String
        let rawTranscript: String?
        let cleanedTranscript: String?
        let modelID: String?
    }

    public static func export(
        _ records: [DictationRecord],
        format: HistoryExportFormat,
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) -> String {
        switch format {
        case .markdown:
            return exportMarkdown(records, locale: locale, timeZone: timeZone)
        case .plainText:
            return exportPlainText(records, locale: locale, timeZone: timeZone)
        case .json:
            return exportJSON(records)
        }
    }

    private static func exportMarkdown(
        _ records: [DictationRecord],
        locale: Locale,
        timeZone: TimeZone
    ) -> String {
        let dateFormatter = DateFormatter()
        dateFormatter.locale = locale
        dateFormatter.timeZone = timeZone
        dateFormatter.dateStyle = .medium
        dateFormatter.timeStyle = .short

        var blocks: [String] = []
        for record in records {
            let timestamp = dateFormatter.string(from: record.startedAt)
            let app = record.targetAppName ?? "Unknown App"
            let transcript = record.displayText
            blocks.append("### [\(timestamp)] — \(app)\n\n\(transcript)")
        }
        return blocks.joined(separator: "\n\n") + (blocks.isEmpty ? "" : "\n")
    }

    private static func exportPlainText(
        _ records: [DictationRecord],
        locale: Locale,
        timeZone: TimeZone
    ) -> String {
        let dateFormatter = DateFormatter()
        dateFormatter.locale = locale
        dateFormatter.timeZone = timeZone
        dateFormatter.dateStyle = .medium
        dateFormatter.timeStyle = .short

        var blocks: [String] = []
        for record in records {
            let timestamp = dateFormatter.string(from: record.startedAt)
            let app = record.targetAppName ?? "Unknown App"
            let transcript = record.displayText
            blocks.append("[\(timestamp)] (\(app))\n\(transcript)")
        }
        return blocks.joined(separator: "\n\n") + (blocks.isEmpty ? "" : "\n")
    }

    private static func exportJSON(_ records: [DictationRecord]) -> String {
        let items = records.map { record in
            ExportItem(
                id: record.id,
                startedAt: record.startedAt,
                status: record.status,
                targetAppName: record.targetAppName,
                targetAppBundleID: record.targetAppBundleID,
                durationSeconds: record.durationSeconds,
                transcript: record.displayText,
                rawTranscript: record.rawTranscript,
                cleanedTranscript: record.cleanedTranscript,
                modelID: record.modelID
            )
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(items),
              let json = String(data: data, encoding: .utf8) else {
            return "[]"
        }
        return json
    }
}
