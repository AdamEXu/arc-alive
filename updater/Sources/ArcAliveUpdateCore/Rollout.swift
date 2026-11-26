import CryptoKit
import Foundation

public enum Rollout {
    public static func bucket(installID: String, releaseID: String) -> Int {
        var input = Data(installID.utf8)
        input.append(Data(releaseID.utf8))
        let digest = SHA256.hash(data: input)
        var value = 0
        for byte in digest {
            value = (value * 256 + Int(byte)) % 100
        }
        return value
    }
}
