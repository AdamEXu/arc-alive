import Foundation

/// Dia's database labels are keyed with a fixed 32-byte constant that Dia
/// carries as base64 text. It is not part of this project: it is located in
/// the user's installed Dia at run time, by collecting every base64 token that
/// decodes to exactly 32 bytes and keeping the one that opens the database.
public enum LabelKeyScanner {
    public static let maximumCandidates = 20_000

    /// Mach-O files of the app, Dia's own code first and the large Chromium
    /// framework last.
    public static func binaries(in app: URL) -> [URL] {
        let fm = FileManager.default
        let contents = app.appendingPathComponent("Contents")
        var primary: [URL] = []
        var engine: [URL] = []
        for directory in ["MacOS", "Frameworks"] {
            let root = contents.appendingPathComponent(directory)
            guard let walker = fm.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]) else { continue }
            for case let url as URL in walker {
                let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard values?.isRegularFile == true, values?.isSymbolicLink != true, isMachO(url) else { continue }
                if url.path.contains("/ArcCore.framework/") || url.path.contains("/Helpers/") || url.path.hasSuffix(" Helper") {
                    engine.append(url)
                } else {
                    primary.append(url)
                }
            }
        }
        func size(_ url: URL) -> Int { (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0 }
        let main = primary.filter { $0.deletingLastPathComponent().lastPathComponent == "MacOS" }
        let rest = primary.filter { $0.deletingLastPathComponent().lastPathComponent != "MacOS" }.sorted { size($0) < size($1) }
        return main + rest + engine.sorted { size($0) < size($1) }
    }

    static func isMachO(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 4), head.count == 4 else { return false }
        let magic = head.withUnsafeBytes { $0.load(as: UInt32.self) }
        return [0xfeedfacf, 0xcffaedfe, 0xcafebabe, 0xbebafeca, 0xfeedface, 0xcefaedfe].contains(magic)
    }

    public static func candidates(in file: URL) -> [Data] {
        guard let data = try? Data(contentsOf: file, options: .alwaysMapped) else { return [] }
        return candidates(in: data)
    }

    public static func candidates(in data: Data) -> [Data] {
        var found: [Data] = []
        var seen = Set<Data>()
        data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
            let bytes = buffer.bindMemory(to: UInt8.self)
            let count = bytes.count
            var runStart = 0
            var runLength = 0
            var index = 0
            while index < count {
                let byte = bytes[index]
                if isBase64Body(byte) {
                    if runLength == 0 { runStart = index }
                    runLength += 1
                } else {
                    if byte == UInt8(ascii: "="), runLength == 43, runStart == 0 || !isBase64Body(bytes[runStart - 1]) {
                        let next = index + 1 < count ? bytes[index + 1] : 0
                        if !isBase64Body(next) && next != UInt8(ascii: "=") {
                            let token = Data(UnsafeRawBufferPointer(rebasing: buffer[runStart...index]))
                            if let decoded = Data(base64Encoded: token), decoded.count == 32, seen.insert(decoded).inserted {
                                found.append(decoded)
                                if found.count >= maximumCandidates { return }
                            }
                        }
                    }
                    runLength = 0
                }
                index += 1
            }
        }
        return found
    }

    @inline(__always)
    private static func isBase64Body(_ byte: UInt8) -> Bool {
        (byte >= 0x41 && byte <= 0x5a) || (byte >= 0x61 && byte <= 0x7a) || (byte >= 0x30 && byte <= 0x39) || byte == 0x2b || byte == 0x2f
    }
}
