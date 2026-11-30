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
import Foundation

/// Deterministically expands dynamic snippet placeholders locally on-device right
/// before insertion so clipboard contents and metadata never leave the Mac.
public enum SnippetTemplateEngine {
    public struct Context: Sendable {
        public var now: Date
        public var clipboard: String?
        public var appName: String?
        public var locale: Locale
        public var timeZone: TimeZone
        private let clipboardProvider: (@Sendable () -> String?)?

        public init(
            now: Date = Date(),
            clipboard: String? = nil,
            appName: String? = nil,
            locale: Locale = .current,
            timeZone: TimeZone = .current
        ) {
            self.now = now
            self.clipboard = clipboard
            self.appName = appName
            self.locale = locale
            self.timeZone = timeZone
            self.clipboardProvider = nil
        }

        private init(
            now: Date,
            appName: String?,
            locale: Locale,
            timeZone: TimeZone,
            clipboardProvider: (@Sendable () -> String?)?
        ) {
            self.now = now
            self.clipboard = nil
            self.appName = appName
            self.locale = locale
            self.timeZone = timeZone
            self.clipboardProvider = clipboardProvider
        }

        /// Builds live system context. The pasteboard is read lazily ONLY when a
        /// snippet actually contains `{{clipboard}}`, avoiding unnecessary clipboard
        /// access on every dictation and during background retries.
        public static func live(appName: String? = nil, allowClipboardRead: Bool = true) -> Context {
            let provider: (@Sendable () -> String?)?
            if allowClipboardRead {
                provider = { NSPasteboard.general.string(forType: NSPasteboard.PasteboardType.string) }
            } else {
                provider = nil
            }
            return Context(
                now: Date(),
                appName: appName,
                locale: .current,
                timeZone: .current,
                clipboardProvider: provider
            )
        }

        fileprivate func resolveClipboard() -> String {
            if let clipboard { return clipboard }
            return clipboardProvider?() ?? ""
        }
    }

    /// Supported tokens exposed in the Dictionary snippet composer.
    public static let supportedVariables: [(token: String, label: String)] = [
        ("{{date}}", "Date"),
        ("{{time}}", "Time"),
        ("{{datetime}}", "Date & Time"),
        ("{{clipboard}}", "Clipboard"),
        ("{{app}}", "Active App"),
    ]

    private static let tokenRegex = try! NSRegularExpression(
        pattern: #"\{\{(datetime|date|time|clipboard|app)\}\}"#,
        options: [.caseInsensitive]
    )

    public static func expand(_ template: String, context: Context) -> String {
        guard template.contains("{{") else { return template }
        let matches = tokenRegex.matches(in: template, range: NSRange(template.startIndex..., in: template))
        guard !matches.isEmpty else { return template }

        var cachedDate: String?
        var cachedTime: String?
        var cachedDateTime: String?
        var cachedClipboard: String?

        func formattedDate() -> String {
            if let cachedDate { return cachedDate }
            let formatter = DateFormatter()
            formatter.locale = context.locale
            formatter.timeZone = context.timeZone
            formatter.dateStyle = .medium
            formatter.timeStyle = .none
            let value = formatter.string(from: context.now)
            cachedDate = value
            return value
        }

        func formattedTime() -> String {
            if let cachedTime { return cachedTime }
            let formatter = DateFormatter()
            formatter.locale = context.locale
            formatter.timeZone = context.timeZone
            formatter.dateStyle = .none
            formatter.timeStyle = .short
            let value = formatter.string(from: context.now)
            cachedTime = value
            return value
        }

        func formattedDateTime() -> String {
            if let cachedDateTime { return cachedDateTime }
            let formatter = DateFormatter()
            formatter.locale = context.locale
            formatter.timeZone = context.timeZone
            formatter.dateStyle = .medium
            formatter.timeStyle = .short
            let value = formatter.string(from: context.now)
            cachedDateTime = value
            return value
        }

        func resolvedClipboard() -> String {
            if let cachedClipboard { return cachedClipboard }
            let value = context.resolveClipboard()
            cachedClipboard = value
            return value
        }

        // Single-pass assembly: prevents clipboard text containing tokens like
        // `{{app}}` from being re-expanded into live metadata.
        var output = ""
        output.reserveCapacity(template.count)
        var cursor = template.startIndex
        for match in matches {
            guard let fullRange = Range(match.range, in: template),
                  let keyRange = Range(match.range(at: 1), in: template) else { continue }
            output.append(contentsOf: template[cursor..<fullRange.lowerBound])
            switch template[keyRange].lowercased() {
            case "datetime":
                output.append(formattedDateTime())
            case "date":
                output.append(formattedDate())
            case "time":
                output.append(formattedTime())
            case "clipboard":
                output.append(resolvedClipboard())
            case "app":
                output.append(context.appName ?? "")
            default:
                output.append(contentsOf: template[fullRange])
            }
            cursor = fullRange.upperBound
        }
        output.append(contentsOf: template[cursor...])
        return output
    }
}
