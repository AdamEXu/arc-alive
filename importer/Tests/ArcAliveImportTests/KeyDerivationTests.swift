@testable import ArcAliveImport
import Foundation
import Testing

/// Expected values were computed independently with Python's hashlib and
/// hmac from the fake secret and the fake label key in TestSupport.
struct KeyDerivationTests {
    func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

    @Test func oscryptKeyMatchesPBKDF2Vector() throws {
        #expect(Fake.safeStorageSecret.count == 24)
        #expect(hex(try KeyDerivation.oscryptKey(safeStorageSecret: Fake.safeStorageSecret)) == "d1ad7f08be9b828009471d60e2549a8e")
    }

    @Test func labelsDropTheDatabaseExtension() {
        #expect(KeyDerivation.databaseLabel(scope: .profile("Default"), fileName: "tabs.db") == "profile/Default/tabs")
        #expect(KeyDerivation.databaseLabel(scope: .global, fileName: "global_key_value_store.db") == "global/global_key_value_store")
        #expect(KeyDerivation.databaseLabel(scope: .profile("Profile 3"), fileName: "tabs") == "profile/Profile 3/tabs")
    }

    @Test(arguments: [
        ("profile/Default/tabs", "845841063b33bf6d51ab47f8c9d2b02ffcb5dbc121fafc0d78037186896a9cb9"),
        ("global/global_key_value_store", "0644c53b33419eb6ec1ee542ef48d9f906d01217df970e26f3f806fc13add5e7"),
        ("profile/Profile 3/tabs", "c57a1bf672c4ae5cb0a97c0a94b11c9c2145195dc2523b54f84b716718ca8953")
    ])
    func databaseKeyMatchesHKDFVector(label: String, expected: String) throws {
        let root = try KeyDerivation.oscryptKey(safeStorageSecret: Fake.safeStorageSecret)
        #expect(hex(try KeyDerivation.databaseKey(rootKey: root, label: label, labelKey: Fake.labelKey)) == expected)
    }

    @Test func rawKeyIsSQLCipherHexLiteral() throws {
        let root = try KeyDerivation.oscryptKey(safeStorageSecret: Fake.safeStorageSecret)
        let key = try KeyDerivation.databaseKey(rootKey: root, label: "profile/Default/tabs", labelKey: Fake.labelKey)
        let raw = KeyDerivation.sqlcipherRawKey(key)
        #expect(raw.count == 67)
        #expect(String(decoding: raw, as: UTF8.self) == "x'845841063b33bf6d51ab47f8c9d2b02ffcb5dbc121fafc0d78037186896a9cb9'")
    }

    @Test func labelKeyMustBe32Bytes() throws {
        #expect(throws: ImportError.self) {
            try KeyDerivation.databaseKey(rootKey: Data(count: 16), label: "x", labelKey: Data(count: 31))
        }
    }

    @Test func derivedKeyOpensOnlyItsDatabase() throws {
        let dir = try TempDirectory()
        let path = dir.url.appendingPathComponent("tabs.db")
        try SyntheticDia.makeTabsDB(at: path, key: try SyntheticDia.rawKey())
        let header = try Data(contentsOf: path).prefix(16)
        #expect(header != Data("SQLite format 3\0".utf8))
        _ = try SQLCipherDatabase(path: path.path, rawKey: try SyntheticDia.rawKey())
        #expect(throws: ImportError.self) {
            _ = try SQLCipherDatabase(path: path.path, rawKey: try SyntheticDia.rawKey(profile: "Profile 3"))
        }
    }

    @Test func wipeZeroesBytes() {
        var secret = Data("secret".utf8)
        KeyDerivation.wipe(&secret)
        #expect(secret == Data(count: 6))
    }
}

struct LabelKeyScannerTests {
    @Test func findsOnlyIsolated32ByteTokens() {
        let key = Data((0..<32).map { UInt8($0 * 3) })
        let token = key.base64EncodedString()
        var data = Data("prefix\0".utf8)
        data.append(Data((token + "\0").utf8))
        data.append(Data(("A" + token + "\0").utf8))
        data.append(Data((Data(count: 16).base64EncodedString() + "\0").utf8))
        data.append(Data((Data(count: 33).base64EncodedString() + "\0").utf8))
        data.append(Data((token + "\0").utf8))
        #expect(LabelKeyScanner.candidates(in: data) == [key])
    }

    @Test func scansMainExecutableFirst() throws {
        let dir = try TempDirectory()
        let app = dir.url.appendingPathComponent("Dia.app")
        try SyntheticDia.makeApp(at: app)
        let binaries = LabelKeyScanner.binaries(in: app)
        #expect(binaries.first?.lastPathComponent == "Dia")
        #expect(binaries.count == 2)
        #expect(LabelKeyScanner.candidates(in: binaries[0]).contains(Fake.labelKey))
    }
}
