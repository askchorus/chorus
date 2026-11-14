import Darwin
import Foundation
import Security

/// Minimal Keychain wrapper for storing API keys as generic passwords. We never put keys in
/// UserDefaults (plaintext); the Keychain keeps them encrypted and out of the prefs plist.
enum Keychain {
    private static let service = "com.smiletalker.chorus.apikeys"

    static func set(_ value: String, account: String) {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(base as CFDictionary)   // replace any existing
        guard !value.isEmpty, let data = value.data(using: .utf8) else { return }
        var add = base
        add[kSecValueData as String] = data
        SecItemAdd(add as CFDictionary, nil)
    }

    static func get(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func delete(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

/// Local plaintext API-key store (Application Support/Chorus/apikeys.json). Used INSTEAD of the
/// Keychain so the app stops prompting for the keychain password on every launch — the app is
/// ad-hoc signed, so each rebuild looks like a "new app" to the Keychain and re-prompts.
///
/// ⚠️ DISTRIBUTION: this is plaintext on disk — fine for personal use, NOT for shipping to other
/// users. Before distributing, switch the three call sites (APIProvider.apiKey,
/// APIProviderRegistry.add/remove) back from `KeyStore` to `Keychain`, and do proper Developer-ID
/// signing so the Keychain stops re-prompting.
enum KeyStore {
    private static var defaultURL: URL? {
        let fm = FileManager.default
        guard let dir = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        let d = dir.appendingPathComponent("Chorus", isDirectory: true)
        try? fm.createDirectory(at: d, withIntermediateDirectories: true)
        return d.appendingPathComponent("apikeys.json")
    }
    /// Owner-only read/write. Default file creation is 644 (group/others READABLE) — other
    /// accounts on the same Mac could read the plaintext keys. 600 is enforced both at temp-file
    /// birth (`save`) and when reading pre-existing files (`load`).
    private static func clampPermissions(_ url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    private static func load(from targetURL: URL? = nil) -> [String: String] {
        guard let url = targetURL ?? defaultURL else { return [:] }
        clampPermissions(url)   // migrate files created before the 600 clamp existed
        guard let data = try? Data(contentsOf: url),
              let dict = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return dict
    }
    private static func save(_ dict: [String: String], to targetURL: URL? = nil) {
        let fm = FileManager.default
        guard let url = targetURL ?? defaultURL else { return }
        if dict.isEmpty && !fm.fileExists(atPath: url.path) { return }
        guard let data = try? JSONEncoder().encode(dict) else { return }
        let dir = url.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)

        let tmpURL = dir.appendingPathComponent(".apikeys.\(UUID().uuidString).tmp")
        let fd = Darwin.open(tmpURL.path, O_WRONLY | O_CREAT | O_EXCL, mode_t(S_IRUSR | S_IWUSR))
        guard fd >= 0 else { return }
        _ = Darwin.fchmod(fd, mode_t(S_IRUSR | S_IWUSR))

        let wroteAll: Bool = data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return true }
            var offset = 0
            while offset < rawBuf.count {
                let n = Darwin.write(fd, base.advanced(by: offset), rawBuf.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                offset += n
            }
            return true
        }
        _ = Darwin.fsync(fd)
        let closeOK = (Darwin.close(fd) == 0)
        guard wroteAll, closeOK else {
            _ = Darwin.unlink(tmpURL.path)
            return
        }
        if Darwin.rename(tmpURL.path, url.path) != 0 {
            _ = Darwin.unlink(tmpURL.path)
        }
    }

    static func get(account: String, fileURL: URL? = nil, migrateKeychain: Bool = true) -> String? {
        if let v = load(from: fileURL)[account], !v.isEmpty { return v }
        // One-time migration: pull an existing key out of the old Keychain store (prompts once),
        // copy it to the file, then the file is used forever after — no more prompts.
        if migrateKeychain, let v = Keychain.get(account: account), !v.isEmpty {
            set(v, account: account, fileURL: fileURL)
            return v
        }
        return nil
    }
    static func set(_ value: String, account: String, fileURL: URL? = nil) {
        var d = load(from: fileURL)
        if value.isEmpty {
            d.removeValue(forKey: account)
        } else {
            d[account] = value
        }
        save(d, to: fileURL)
    }
    static func delete(account: String, fileURL: URL? = nil, deleteFromKeychain: Bool = true) {
        var d = load(from: fileURL)
        d.removeValue(forKey: account)
        save(d, to: fileURL)
        if deleteFromKeychain {
            Keychain.delete(account: account)   // also clear any stale Keychain copy
        }
    }
}
