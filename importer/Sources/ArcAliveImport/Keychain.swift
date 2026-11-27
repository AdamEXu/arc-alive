import Foundation
import Security

public protocol SecretStore {
    func readSecret(service: String, account: String) throws -> Data
    /// Replaces the secret of an existing item, or creates the item with the
    /// given apps on its access list. Existing access entries are never removed.
    func replaceSecret(service: String, account: String, secret: Data, trustedApps: [String]) throws -> SecretReplacement
}

public enum SecretReplacement: String {
    case updated
    case created
}

/// Generic-password items through the Security framework. A nil keychain
/// path means the default search list, which this type never modifies; an
/// explicit path is opened directly and used for every query and write.
public final class SecurityKeychainStore: SecretStore {
    private let keychain: SecKeychain?

    public init(keychainPath: String? = nil, allowInteraction: Bool = true) throws {
        if !allowInteraction {
            SecKeychainSetUserInteractionAllowed(false)
        }
        if let keychainPath {
            var opened: SecKeychain?
            let status = SecKeychainOpen(keychainPath, &opened)
            guard status == errSecSuccess, let opened else { throw ImportError.keychain("cannot open \(keychainPath)", status) }
            keychain = opened
        } else {
            keychain = nil
        }
    }

    private func baseQuery(service: String, account: String) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        if let keychain { query[kSecMatchSearchList as String] = [keychain] }
        return query
    }

    public func readSecret(service: String, account: String) throws -> Data {
        var query = baseQuery(service: service, account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data, !data.isEmpty else { throw ImportError.keychain("\"\(service)\" is empty", status) }
            return data
        case errSecItemNotFound:
            throw ImportError.sourceMissing("no \"\(service)\" keychain item")
        case errSecAuthFailed, errSecUserCanceled, errSecInteractionNotAllowed, -128:
            throw ImportError.keychainDenied("\"\(service)\" (\(status))")
        default:
            throw ImportError.keychain("reading \"\(service)\"", status)
        }
    }

    public func replaceSecret(service: String, account: String, secret: Data, trustedApps: [String]) throws -> SecretReplacement {
        let query = baseQuery(service: service, account: account)
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: secret] as CFDictionary)
        switch status {
        case errSecSuccess:
            return .updated
        case errSecItemNotFound:
            break
        case errSecAuthFailed, errSecUserCanceled, errSecInteractionNotAllowed, -128:
            throw ImportError.keychainDenied("updating \"\(service)\" (\(status))")
        default:
            throw ImportError.keychain("updating \"\(service)\"", status)
        }

        var add: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrLabel as String: service,
            kSecValueData as String: secret
        ]
        if let keychain { add[kSecUseKeychain as String] = keychain }
        var apps: [SecTrustedApplication] = []
        var me: SecTrustedApplication?
        if SecTrustedApplicationCreateFromPath(nil, &me) == errSecSuccess, let me { apps.append(me) }
        for path in trustedApps {
            var app: SecTrustedApplication?
            if SecTrustedApplicationCreateFromPath(path, &app) == errSecSuccess, let app { apps.append(app) }
        }
        var access: SecAccess?
        if SecAccessCreate(service as CFString, apps as CFArray, &access) == errSecSuccess, let access {
            add[kSecAttrAccess as String] = access
        }
        let addStatus = SecItemAdd(add as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            if addStatus == errSecAuthFailed || addStatus == errSecInteractionNotAllowed || addStatus == -128 {
                throw ImportError.keychainDenied("creating \"\(service)\" (\(addStatus))")
            }
            throw ImportError.keychain("creating \"\(service)\"", addStatus)
        }
        return .created
    }
}
