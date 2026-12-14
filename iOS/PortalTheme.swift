import Security
import SwiftUI

enum PortalTheme: String {
    case auto, light, dark

    static let preferenceKey = "appearance"

    var colorScheme: ColorScheme? {
        switch self {
        case .auto: nil
        case .light: .light
        case .dark: .dark
        }
    }

    static var sharedPreference: Self {
        guard var query = sharedQuery else { return .auto }
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return .auto }
        return Self(rawValue: String(decoding: data, as: UTF8.self)) ?? .auto
    }

    private static var sharedQuery: [String: Any]? {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "PortalShareAccessGroup") as? String,
              group.hasSuffix(".transfer"), !group.contains("$(") else { return nil }
        return [kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: "local.portal-edge.ios.share-appearance",
                kSecAttrAccount as String: preferenceKey,
                kSecAttrAccessGroup as String: group]
    }

    #if !PORTAL_SHARE_EXTENSION
    static var settingsPreference: Self {
        guard let value = UserDefaults.standard.string(forKey: preferenceKey) else { return .auto }
        return Self(rawValue: value) ?? .auto
    }

    func syncSharedPreference() {
        guard Self.sharedPreference != self, var query = Self.sharedQuery else { return }
        let data = Data(rawValue.utf8)
        let changes = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, changes as CFDictionary)
        if status == errSecItemNotFound {
            query[kSecValueData as String] = data
            query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            SecItemAdd(query as CFDictionary, nil)
        }
    }
    #endif
}
