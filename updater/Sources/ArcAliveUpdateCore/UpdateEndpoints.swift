import Foundation

public enum UpdateEndpoints {
    public static func primaryManifestURL(channel: String) -> String {
        "https://arc.axu.dev/update/v1/\(channel).json"
    }

    public static func fallbackManifestURL(channel: String) -> String {
        "https://raw.githubusercontent.com/AdamEXu/arc-keepalive/pages/update/v1/\(channel).json"
    }

    public static func compiledInManifestURLs(channel: String) -> [String] {
        [primaryManifestURL(channel: channel), fallbackManifestURL(channel: channel)]
    }

    public static let defaultReleaseNotesURL = URL(string: "https://arc.axu.dev/release-notes/")!
}
