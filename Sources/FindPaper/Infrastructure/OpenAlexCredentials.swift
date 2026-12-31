import Foundation
import Security

enum OpenAlexCredentials {
    private static let openAlexKeychain: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "local.research.paper-inbox.OpenAlex",
        kSecAttrAccount as String: "api",
    ]

    static func openAlexKey() -> String {
        var query = openAlexKeychain
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    static func saveOpenAlexKey(_ value: String) -> Bool {
        let key = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let query = openAlexKeychain as CFDictionary
        if key.isEmpty {
            let status = SecItemDelete(query)
            return status == errSecSuccess || status == errSecItemNotFound
        }
        guard key.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else { return false }
        let value = Data(key.utf8)
        let status = SecItemUpdate(query, [kSecValueData as String: value] as CFDictionary)
        if status != errSecItemNotFound { return status == errSecSuccess }
        var item = openAlexKeychain
        item[kSecValueData as String] = value
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }
}
