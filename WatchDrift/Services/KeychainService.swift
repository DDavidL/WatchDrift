import Foundation
import Security

/// 使用 iOS Keychain 安全存储匿名设备限流标识（跨重装持久）与可选本机调试 API Key
enum KeychainService {
    private static let serviceName = "com.watchdrift.app.credentials"
    private static let geminiKeyAccount = "gemini_api_key"
    private static let deviceIDAccount = "anonymous_device_id"

    /// 获取或首次生成与本台 iPhone 绑定的匿名设备 ID（用于 VPS 服务端每日免费识别次数限流）
    static func loadOrCreateAnonymousDeviceID() -> String {
        if let existing = loadString(account: deviceIDAccount), !existing.isEmpty {
            return existing
        }
        let generated = "ios-" + UUID().uuidString.lowercased()
        saveString(generated, account: deviceIDAccount)
        return generated
    }

    static func saveGeminiAPIKey(_ apiKey: String) {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            deleteItem(account: geminiKeyAccount)
            return
        }
        saveString(trimmed, account: geminiKeyAccount)
    }

    static func loadGeminiAPIKey() -> String {
        loadString(account: geminiKeyAccount) ?? ""
    }

    static func deleteGeminiAPIKey() {
        deleteItem(account: geminiKeyAccount)
    }

    // MARK: - Keychain 通用读写

    private static func saveString(_ value: String, account: String) {
        guard let data = value.data(using: .utf8) else { return }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account
        ]

        let attributesToUpdate: [String: Any] = [
            kSecValueData as String: data
        ]

        let status = SecItemUpdate(query as CFDictionary, attributesToUpdate as CFDictionary)
        if status == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            SecItemAdd(addQuery as CFDictionary, nil)
        }
    }

    private static func loadString(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess,
              let data = item as? Data,
              let str = String(data: data, encoding: .utf8) else {
            return nil
        }
        return str
    }

    private static func deleteItem(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}
