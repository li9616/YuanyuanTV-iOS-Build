import Foundation

#if canImport(Security)
    import Security
#endif

/// Only an opaque connection ID and the user's selected station keys belong in the library.
actor SpiderGatewayVault {
    static let shared = SpiderGatewayVault()

    #if canImport(Security)
        private var item: [String: Any] {
            [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "com.yuanyuan.tv.ios") + ".spider-gateway",
                kSecAttrAccount as String: "connection",
            ]
        }
    #endif

    func read() throws -> SpiderGateway? {
        #if canImport(Security)
            var query = item
            query[kSecReturnData as String] = true
            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            if status == errSecItemNotFound { return nil }
            guard status == errSecSuccess, let data = result as? Data,
                let saved = try? JSONDecoder().decode(SpiderGateway.self, from: data)
            else { throw MediaError("无法读取钥匙串内的网关配置。") }
            return try SpiderGateway(address: saved.base.absoluteString, token: saved.token, id: saved.id)
        #else
            return nil
        #endif
    }

    func save(_ gateway: SpiderGateway?) throws {
        #if canImport(Security)
            guard let gateway else {
                let status = SecItemDelete(item as CFDictionary)
                guard status == errSecSuccess || status == errSecItemNotFound else {
                    throw MediaError("无法从钥匙串删除网关配置。")
                }
                return
            }
            let fields: [String: Any] = [
                kSecValueData as String: try JSONEncoder().encode(gateway),
                kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            ]
            var status = SecItemUpdate(item as CFDictionary, fields as CFDictionary)
            if status == errSecItemNotFound {
                status = SecItemAdd(item.merging(fields) { _, new in new } as CFDictionary, nil)
            }
            guard status == errSecSuccess else { throw MediaError("无法保存到钥匙串，请检查应用签名。") }
        #else
            throw MediaError("当前系统没有可用的钥匙串。")
        #endif
    }
}
