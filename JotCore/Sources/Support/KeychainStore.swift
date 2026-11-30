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
import Security

/// API-key storage per TN3137: SecItem + data-protection keychain when the build
/// carries the keychain-access-groups entitlement (provisioned/notarized builds),
/// with a graceful fallback to the login keychain for dev and fork builds that
/// lack it (errSecMissingEntitlement, -34018). Never UserDefaults/JSON
/// (Superwhisper's documented failure).
public enum KeychainStore {
    private static let service = "com.ammaar.jot"
    private static let account = "gemini-api-key"

    private static func baseQuery(dataProtection: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        if dataProtection {
            query[kSecUseDataProtectionKeychain as String] = true
        }
        return query
    }

    public static func loadAPIKey() -> String? {
        for dataProtection in [true, false] {
            var query = baseQuery(dataProtection: dataProtection)
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var item: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &item)
            if status == errSecSuccess, let data = item as? Data {
                return String(data: data, encoding: .utf8)
            }
        }
        return nil
    }

    @discardableResult
    public static func saveAPIKey(_ key: String) -> Bool {
        let data = Data(key.utf8)
        let label = "Sayo — Gemini API key"
        for dataProtection in [true, false] {
            let query = baseQuery(dataProtection: dataProtection)
            var updateAttributes: [String: Any] = [
                kSecValueData as String: data,
                kSecAttrLabel as String: label,
            ]
            if dataProtection {
                updateAttributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            }
            let updateStatus = SecItemUpdate(query as CFDictionary, updateAttributes as CFDictionary)
            if updateStatus == errSecSuccess {
                // Remove any stale copy in the alternate keychain so loadAPIKey()
                // never reads an older credential with higher priority.
                _ = SecItemDelete(baseQuery(dataProtection: !dataProtection) as CFDictionary)
                Log.permissions.info("KeychainStore: key updated (\(dataProtection ? "data-protection" : "login", privacy: .public) keychain)")
                NotificationCenter.default.post(name: .gtSettingDidChange, object: "apiKey")
                return true
            }
            if updateStatus == errSecItemNotFound {
                var attributes = query
                attributes[kSecAttrLabel as String] = label
                attributes[kSecValueData as String] = data
                if dataProtection {
                    attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
                } else {
                    // In login keychain (dev and ad-hoc builds): create an open access control list
                    // so that updated builds with a new cdhash can access the stored API key
                    // without triggering the macOS Security password authorization dialog on every upgrade.
                    var access: SecAccess?
                    if SecAccessCreate(label as CFString, nil, &access) == errSecSuccess, let access {
                        attributes[kSecAttrAccess as String] = access
                    }
                }
                let addStatus = SecItemAdd(attributes as CFDictionary, nil)
                if addStatus == errSecSuccess {
                    _ = SecItemDelete(baseQuery(dataProtection: !dataProtection) as CFDictionary)
                    Log.permissions.info("KeychainStore: key saved (\(dataProtection ? "data-protection" : "login", privacy: .public) keychain)")
                    NotificationCenter.default.post(name: .gtSettingDidChange, object: "apiKey")
                    return true
                }
                if addStatus != errSecMissingEntitlement {
                    Log.permissions.error("KeychainStore: save failed (\(addStatus))")
                    return false
                }
                // -34018: unprovisioned build — fall through to the login keychain.
                continue
            }
            if updateStatus != errSecMissingEntitlement {
                Log.permissions.error("KeychainStore: update failed (\(updateStatus))")
                return false
            }
            // -34018: unprovisioned build — fall through to the login keychain.
        }
        return false
    }

    @discardableResult
    public static func deleteAPIKey(notify: Bool = false) -> Bool {
        var deleted = false
        for dataProtection in [true, false] {
            let status = SecItemDelete(baseQuery(dataProtection: dataProtection) as CFDictionary)
            deleted = deleted || status == errSecSuccess
        }
        if deleted, notify {
            NotificationCenter.default.post(name: .gtSettingDidChange, object: "apiKey")
        }
        return deleted
    }

    /// Dev-only bootstrap: in DEBUG builds, if ~/.config/jot/apikey.dev exists
    /// as a regular, user-owned, private (0600) file, migrate its contents into
    /// the Keychain and DELETE the file. Disabled in Release builds so no local
    /// process can silently overwrite the user's API key via a file drop.
    public static func migrateDevKeyFileIfPresent() {
        #if DEBUG
        let fileURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/jot/apikey.dev")
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              (attrs[.type] as? FileAttributeType) == .typeRegular,
              let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue,
              (perms & 0o077) == 0,
              let owner = (attrs[.ownerAccountID] as? NSNumber)?.uint32Value,
              owner == getuid() else {
            return
        }
        guard let raw = try? String(contentsOf: fileURL, encoding: .utf8) else { return }
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        if saveAPIKey(key) {
            try? FileManager.default.removeItem(at: fileURL)
            Log.permissions.info("KeychainStore: migrated dev key file into Keychain (file deleted)")
        }
        #endif
    }
}
