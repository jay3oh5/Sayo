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

/// Deterministic post-model replacement layer (§3.7): the dictionary's guarantee.
/// The cleanup prompt *suggests* spellings to the model; this layer *enforces* the
/// explicit wrong→right rules afterward. Longest-match-first, word-boundary,
/// case-preserving (ALL-CAPS / Title / lower propagation).
public enum ReplacementEngine {
    public struct Rule: Codable, Equatable, Sendable {
        public var wrong: String
        public var right: String
        public var isSnippet: Bool

        public init(wrong: String, right: String, isSnippet: Bool = false) {
            self.wrong = wrong
            self.right = right
            self.isSnippet = isSnippet
        }
    }

    private static let regexCacheLock = NSLock()
    private static var regexCache: [String: NSRegularExpression] = [:]
    private static let maxCachedRegexes = 512

    private static func compiledRegex(for wrong: String) -> NSRegularExpression? {
        regexCacheLock.lock()
        if let cached = regexCache[wrong] {
            regexCacheLock.unlock()
            return cached
        }
        regexCacheLock.unlock()

        // Build the pattern with resilience for phrase-level substitutions:
        // 1. Literal spaces (single or consecutive) become \s+ to handle variable spacing
        // 2. Straight or smart single quotes become ['’‘] to handle dictation variants
        // 3. Straight or smart double quotes become ["“”] to handle dictation variants
        var basePattern = NSRegularExpression.escapedPattern(for: wrong)
        basePattern = basePattern.replacingOccurrences(of: " +", with: "\\\\s+", options: .regularExpression)
        basePattern = basePattern.replacingOccurrences(of: "['’‘]", with: "['’‘]", options: .regularExpression)
        basePattern = basePattern.replacingOccurrences(of: "[\"“”]", with: "[\"“”]", options: .regularExpression)

        // Lookarounds instead of \b: word boundaries silently never match when
        // the wrong form starts/ends with punctuation ("e.g.", "c++") (audit L21).
        let pattern = "(?<![\\w])\(basePattern)(?![\\w])"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }

        regexCacheLock.lock()
        if regexCache.count >= maxCachedRegexes {
            regexCache.removeAll(keepingCapacity: true)
        }
        regexCache[wrong] = regex
        regexCacheLock.unlock()
        return regex
    }

    public static func apply(_ rules: [Rule], to text: String) -> String {
        apply(rules, to: text, snippetContext: nil)
    }

    public static func apply(
        _ rules: [Rule],
        to text: String,
        snippetContext: SnippetTemplateEngine.Context?
    ) -> String {
        guard !rules.isEmpty, !text.isEmpty else { return text }

        struct SpanReplacement {
            let range: Range<String.Index>
            let replacement: String
        }

        // Single-pass non-overlapping matching against the original transcript:
        // longest wrong-form rules claim spans first (so "gemini api" wins over
        // "gemini"), and later rules never rewrite text emitted by an earlier
        // snippet expansion or {{clipboard}} substitution.
        var accepted: [SpanReplacement] = []
        let fullRange = NSRange(text.startIndex..., in: text)

        for rule in rules.sorted(by: { $0.wrong.count > $1.wrong.count }) {
            guard !rule.wrong.isEmpty, let regex = compiledRegex(for: rule.wrong) else { continue }
            let matches = regex.matches(in: text, range: fullRange)
            for match in matches {
                guard let range = Range(match.range, in: text) else { continue }
                if accepted.contains(where: { $0.range.overlaps(range) }) {
                    continue
                }
                let original = String(text[range])
                let replacement: String
                if rule.isSnippet {
                    if let snippetContext {
                        replacement = SnippetTemplateEngine.expand(rule.right, context: snippetContext)
                    } else {
                        replacement = rule.right
                    }
                } else {
                    replacement = propagateCase(from: original, to: rule.right, wrong: rule.wrong)
                }
                accepted.append(SpanReplacement(range: range, replacement: replacement))
            }
        }

        guard !accepted.isEmpty else { return text }
        accepted.sort { $0.range.lowerBound < $1.range.lowerBound }

        var output = ""
        output.reserveCapacity(text.count)
        var cursor = text.startIndex
        for item in accepted {
            output.append(contentsOf: text[cursor..<item.range.lowerBound])
            output.append(item.replacement)
            cursor = item.range.upperBound
        }
        output.append(contentsOf: text[cursor...])
        return output
    }

    /// "KUBERNETES"→"GRPC" stays caps; "Kubernetes"→"GRPC"… follows the rule's
    /// canonical casing unless the match was ALL-CAPS or the rule carries
    /// EXPLICIT casing. A rule is explicitly cased when its right side contains
    /// uppercase (gRPC, iPhone) — or when its WRONG side does ("NPM"→"npm" is a
    /// deliberate lowercase rule; ALL-CAPS propagation would silently undo it).
    static func propagateCase(from original: String, to replacement: String, wrong: String = "") -> String {
        let hasExplicitCasing = replacement.dropFirst().contains(where: { $0.isUppercase })
            || replacement.first?.isUppercase == true
            || wrong.contains(where: { $0.isUppercase })
            || (!wrong.isEmpty && wrong.lowercased() == replacement.lowercased())
        if hasExplicitCasing {
            return replacement // dictionary term carries its own casing (gRPC, iPhone)
        }
        if original == original.uppercased(), original.count > 1 {
            return replacement.uppercased()
        }
        if original.first?.isUppercase == true {
            return replacement.prefix(1).uppercased() + replacement.dropFirst()
        }
        return replacement
    }
}
