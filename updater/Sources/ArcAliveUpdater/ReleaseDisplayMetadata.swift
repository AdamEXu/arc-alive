import Foundation
import ArcAliveUpdateCore

struct ReleaseDisplayMetadata: Equatable, Sendable {
    var build: UInt64
    var title: String
    var notesHTML: String?
    var notesURL: String

    init(release: ReleaseDescriptor) {
        build = release.build
        title = release.title
        notesHTML = release.notesHTML?.html
        notesURL = release.notesURL.absoluteString
    }
}
