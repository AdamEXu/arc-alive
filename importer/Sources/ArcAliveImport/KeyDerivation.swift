import CommonCrypto
import CryptoKit
import Foundation

/// Chromium's macOS OSCrypt key and Dia's per-database SQLCipher keys,
/// derived in memory from a "<Browser> Safe Storage" secret.
public enum KeyDerivation {
    public static let oscryptSalt = Data("saltysalt".utf8)
    public static let oscryptIterations: UInt32 = 1003
    public static let oscryptKeyLength = 16
    public static let databaseKeyLength = 32
    public static let labelKeyLength = 32

    public static func oscryptKey(safeStorageSecret secret: Data) throws -> Data {
        var derived = Data(count: oscryptKeyLength)
        let status = derived.withUnsafeMutableBytes { out in
            secret.withUnsafeBytes { password in
                oscryptSalt.withUnsafeBytes { salt in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        password.baseAddress?.assumingMemoryBound(to: CChar.self), password.count,
                        salt.baseAddress?.assumingMemoryBound(to: UInt8.self), salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1), oscryptIterations,
                        out.baseAddress?.assumingMemoryBound(to: UInt8.self), oscryptKeyLength)
                }
            }
        }
        guard status == kCCSuccess else { throw ImportError.keyDerivation("PBKDF2 failed (\(status))") }
        return derived
    }

    public enum DatabaseScope: Equatable {
        case global
        case profile(String)
    }

    /// `global/<name>` or `profile/<profile directory>/<name>`, where name is
    /// the database file name without `.db`.
    public static func databaseLabel(scope: DatabaseScope, fileName: String) -> String {
        let name = fileName.hasSuffix(".db") ? String(fileName.dropLast(3)) : fileName
        switch scope {
        case .global: return "global/\(name)"
        case .profile(let profile): return "profile/\(profile)/\(name)"
        }
    }

    public static func databaseKey(rootKey: Data, label: String, labelKey: Data) throws -> Data {
        guard labelKey.count == labelKeyLength else { throw ImportError.keyDerivation("label key has \(labelKey.count) bytes") }
        let labelData = Data(label.utf8)
        let salt = Data(HMAC<SHA256>.authenticationCode(for: labelData, using: SymmetricKey(data: labelKey)))
        let key = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: rootKey),
            salt: salt,
            info: labelData,
            outputByteCount: databaseKeyLength)
        return key.withUnsafeBytes { Data($0) }
    }

    /// SQLCipher raw-key syntax: `x'<64 lowercase hex>'`.
    public static func sqlcipherRawKey(_ key: Data) -> Data {
        var text = Data("x'".utf8)
        let digits = Array("0123456789abcdef".utf8)
        for byte in key {
            text.append(digits[Int(byte >> 4)])
            text.append(digits[Int(byte & 0x0f)])
        }
        text.append(UInt8(ascii: "'"))
        return text
    }

    public static func wipe(_ data: inout Data) {
        data.resetBytes(in: 0..<data.count)
    }
}
