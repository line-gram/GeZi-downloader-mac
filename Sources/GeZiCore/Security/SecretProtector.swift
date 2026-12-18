import CryptoKit
import Foundation
import Security

public enum SecretProtectorError: Error, LocalizedError {
    case invalidCiphertext
    case encryptionFailed
    case decryptionFailed
    case keyGenerationFailed

    public var errorDescription: String? {
        switch self {
        case .invalidCiphertext: return "加密凭证格式无效"
        case .encryptionFailed: return "凭证加密失败"
        case .decryptionFailed: return "凭证解密失败"
        case .keyGenerationFailed: return "无法生成本机主密钥"
        }
    }
}

/// AES-256-GCM credential & resume-snapshot protector backed by macOS Keychain
/// (with a strict 0600 fallback keyfile in Application Support when Keychain is unavailable in headless/CI tests).
public final class SecretProtector: @unchecked Sendable {
    public static let shared = SecretProtector()

    private static let prefix = "gezi-gcm-v1:"
    private let service: String
    private let account: String
    private let fallbackKeyURL: URL
    private let lock = NSLock()
    private var cachedKey: SymmetricKey?

    public init(
        service: String = "com.gezi.mac.masterkey",
        account: String = "default",
        fallbackKeyURL: URL? = nil
    ) {
        self.service = service
        self.account = account
        if let fallbackKeyURL {
            self.fallbackKeyURL = fallbackKeyURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
            self.fallbackKeyURL = appSupport
                .appendingPathComponent("GeZi", isDirectory: true)
                .appendingPathComponent(".masterkey.bin")
        }
    }

    public func protect(_ plaintext: String) throws -> String {
        if plaintext.isEmpty { return "" }
        let key = try loadOrCreateKey()
        guard let data = plaintext.data(using: .utf8) else {
            throw SecretProtectorError.encryptionFailed
        }
        let sealed = try AES.GCM.seal(data, using: key)
        guard let combined = sealed.combined else {
            throw SecretProtectorError.encryptionFailed
        }
        return Self.prefix + combined.base64EncodedString()
    }

    public func unprotect(_ protectedText: String) throws -> String {
        if protectedText.isEmpty { return "" }
        guard protectedText.hasPrefix(Self.prefix) else {
            // Legacy/plaintext tolerance during migration
            return protectedText
        }
        let b64 = String(protectedText.dropFirst(Self.prefix.count))
        guard let combined = Data(base64Encoded: b64) else {
            throw SecretProtectorError.invalidCiphertext
        }
        let key = try loadOrCreateKey()
        let box = try AES.GCM.SealedBox(combined: combined)
        let decrypted = try AES.GCM.open(box, using: key)
        guard let result = String(data: decrypted, encoding: .utf8) else {
            throw SecretProtectorError.decryptionFailed
        }
        return result
    }

    public func protectData(_ data: Data) throws -> Data {
        let key = try loadOrCreateKey()
        let sealed = try AES.GCM.seal(data, using: key)
        guard let combined = sealed.combined else {
            throw SecretProtectorError.encryptionFailed
        }
        return combined
    }

    public func unprotectData(_ combined: Data) throws -> Data {
        let key = try loadOrCreateKey()
        let box = try AES.GCM.SealedBox(combined: combined)
        return try AES.GCM.open(box, using: key)
    }

    private func loadOrCreateKey() throws -> SymmetricKey {
        lock.lock()
        defer { lock.unlock() }
        if let cachedKey { return cachedKey }

        if let kcData = readKeychainKey(), kcData.count == 32 {
            let key = SymmetricKey(data: kcData)
            cachedKey = key
            return key
        }

        if let fileData = try? Data(contentsOf: fallbackKeyURL), fileData.count == 32 {
            let key = SymmetricKey(data: fileData)
            cachedKey = key
            return key
        }

        var raw = Data(count: 32)
        let status = raw.withUnsafeMutableBytes { buf -> OSStatus in
            guard let ptr = buf.baseAddress else { return errSecParam }
            return SecRandomCopyBytes(kSecRandomDefault, 32, ptr)
        }
        guard status == errSecSuccess else {
            throw SecretProtectorError.keyGenerationFailed
        }

        if !writeKeychainKey(raw) {
            let dir = fallbackKeyURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try raw.write(to: fallbackKeyURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fallbackKeyURL.path)
        }

        let key = SymmetricKey(data: raw)
        cachedKey = key
        return key
    }

    private func readKeychainKey() -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else {
            return nil
        }
        return data
    }

    private func writeKeychainKey(_ data: Data) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
        var attrs = query
        attrs[kSecValueData as String] = data
        attrs[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(attrs as CFDictionary, nil)
        return status == errSecSuccess
    }
}
