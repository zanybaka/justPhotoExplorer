import Foundation
import CryptoKit
import Security

public protocol DeviceKeyProviding: Sendable {
    func loadKey() throws -> Data
}

public struct StaticDeviceKeyProvider: DeviceKeyProviding {
    private let key: Data?
    public init(key: Data?) {
        self.key = key
    }

    public func loadKey() throws -> Data {
        guard let key else { throw StorageError.keyUnavailable }
        return key
    }
}

public final class KeychainDeviceKeyProvider: DeviceKeyProviding, @unchecked Sendable {
    private let service: String
    private let account: String
    private let lock = NSLock()

    public init(service: String = "com.justphotoexplorer.device-key", account: String = "hmac") {
        self.service = service
        self.account = account
    }

    public func loadKey() throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        if let existing = try readKey() {
            return existing
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else { throw StorageError.keyUnavailable }
        let key = Data(bytes)
        try storeKey(key)
        return key
    }

    private func readKey() throws -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw StorageError.keyUnavailable }
        guard let data = item as? Data else { throw StorageError.keyUnavailable }
        return data
    }

    private func storeKey(_ key: Data) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: key,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
        ]
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else { throw StorageError.keyUnavailable }
    }
}

public enum DeviceKey {
    public static func derive(stableID: String, key: Data) -> String {
        let symmetricKey = SymmetricKey(data: key)
        let mac = HMAC<SHA256>.authenticationCode(for: Data(stableID.utf8), using: symmetricKey)
        return mac.map { String(format: "%02x", $0) }.joined()
    }
}
