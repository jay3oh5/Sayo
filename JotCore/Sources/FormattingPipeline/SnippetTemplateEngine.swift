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
        }

        /// Reads live system context (date, current pasteboard text, frontmost app name).
        public static func live(appName: String? = nil) -> Context {
            let clipboard = NSPasteboard.general.string(forType: .string)
            return Context(
                now: Date(),
                clipboard: clipboard,
                appName: appName,
                locale: .current,
                timeZone: .current
            )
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

    public static func expand(_ template: String, context: Context) -> String {
        guard template.contains("{{") else { return template }

        let dateFormatter = DateFormatter()
        dateFormatter.locale = context.locale
        dateFormatter.timeZone = context.timeZone
        dateFormatter.dateStyle = .medium
        dateFormatter.timeStyle = .none

        let timeFormatter = DateFormatter()
        timeFormatter.locale = context.locale
        timeFormatter.timeZone = context.timeZone
        timeFormatter.dateStyle = .none
        timeFormatter.timeStyle = .short

        let dateTimeFormatter = DateFormatter()
        dateTimeFormatter.locale = context.locale
        dateTimeFormatter.timeZone = context.timeZone
        dateTimeFormatter.dateStyle = .medium
        dateTimeFormatter.timeStyle = .short

        let replacements: [(String, String)] = [
            ("{{datetime}}", dateTimeFormatter.string(from: context.now)),
            ("{{date}}", dateFormatter.string(from: context.now)),
            ("{{time}}", timeFormatter.string(from: context.now)),
            ("{{clipboard}}", context.clipboard ?? ""),
            ("{{app}}", context.appName ?? ""),
        ]

        var result = template
        for (token, value) in replacements {
            result = result.replacingOccurrences(
                of: token,
                with: value,
                options: [.caseInsensitive]
            )
        }
        return result
    }
}
