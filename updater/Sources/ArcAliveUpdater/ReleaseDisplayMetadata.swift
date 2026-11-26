import Foundation

struct ReleaseDisplayMetadata: Equatable, Sendable {
    var build: UInt64
    var title: String
    var notesHTML: String?
    var notesURL: String

    init(payloadData: Data, releaseID: String, engineSerial: UInt64) {
        let object = (try? JSONSerialization.jsonObject(with: payloadData)) as? [String: Any]
        let release = object?["release"] as? [String: Any]
        if let number = release?["build"] as? NSNumber {
            build = number.uint64Value
        } else {
            build = engineSerial
        }
        title = release?["title"] as? String ?? "Arc Alive \(releaseID)"
        if let html = release?["notes_html"] as? String, html.utf8.count <= 32 * 1024 {
            notesHTML = html
        } else {
            notesHTML = nil
        }
        notesURL = release?["notes_url"] as? String ?? "https://arc.axu.dev/release-notes/"
    }
}
