import Foundation

public struct HTTPClientOptions: Sendable {
    public var allowInsecureLocalhost: Bool
    public var allowsExpensiveNetworkAccess: Bool
    public var allowsConstrainedNetworkAccess: Bool
    public var requestTimeout: TimeInterval
    public var resourceTimeout: TimeInterval
    public var retryDelays: [TimeInterval]
    public var isCancelled: @Sendable () -> Bool

    public init(
        allowInsecureLocalhost: Bool = false,
        allowsExpensiveNetworkAccess: Bool = false,
        allowsConstrainedNetworkAccess: Bool = false,
        requestTimeout: TimeInterval = 15,
        resourceTimeout: TimeInterval = 30 * 60,
        retryDelays: [TimeInterval] = [1, 4, 10],
        isCancelled: @escaping @Sendable () -> Bool = { false }
    ) {
        self.allowInsecureLocalhost = allowInsecureLocalhost
        self.allowsExpensiveNetworkAccess = allowsExpensiveNetworkAccess
        self.allowsConstrainedNetworkAccess = allowsConstrainedNetworkAccess
        self.requestTimeout = requestTimeout
        self.resourceTimeout = resourceTimeout
        self.retryDelays = retryDelays
        self.isCancelled = isCancelled
    }
}

public struct FetchedData: Equatable, Sendable {
    public let url: URL
    public let data: Data
    public let etag: String?
    public let notModified: Bool
}

struct ManifestChannelCache: Codable, Equatable {
    var body: Data
    var etags: [String: String] = [:]
}

struct ManifestCache: Codable, Equatable {
    var channels: [String: ManifestChannelCache] = [:]
}

public struct HTTPClient: Sendable {
    public let options: HTTPClientOptions

    public init(options: HTTPClientOptions = HTTPClientOptions()) {
        self.options = options
    }

    public static func validatedURL(_ string: String, allowInsecureLocalhost: Bool) throws -> URL {
        guard let url = URL(string: string), let scheme = url.scheme?.lowercased() else {
            throw UpdaterError.invalidURL(string)
        }
        if scheme == "file" {
            if allowInsecureLocalhost { return url }
            throw UpdaterError.insecureURL(string)
        }
        guard let host = url.host?.lowercased() else {
            throw UpdaterError.invalidURL(string)
        }
        let normalizedHost = host.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        if normalizedHost == "api.github.com" {
            throw UpdaterError.forbiddenHost(normalizedHost)
        }
        let localhost = normalizedHost == "localhost" || normalizedHost == "127.0.0.1" || normalizedHost == "::1" || normalizedHost.hasSuffix(".localhost")
        if scheme == "https" {
            return url
        }
        if scheme == "http", allowInsecureLocalhost, localhost {
            return url
        }
        if scheme == "file", allowInsecureLocalhost {
            return url
        }
        throw UpdaterError.insecureURL(string)
    }

    public func cachedManifest(url string: String, cacheFile: URL?, channel: String) -> FetchedData? {
        guard let url = try? Self.validatedURL(string, allowInsecureLocalhost: options.allowInsecureLocalhost) else { return nil }
        let cache = loadManifestCache(cacheFile)
        guard let entry = cache.channels[channel] else { return nil }
        return FetchedData(url: url, data: entry.body, etag: entry.etags[url.absoluteString], notModified: true)
    }

    public func recordAcceptedManifest(_ fetched: FetchedData, cacheFile: URL?, channel: String) {
        var cache = loadManifestCache(cacheFile)
        var entry = cache.channels[channel] ?? ManifestChannelCache(body: fetched.data)
        entry.body = fetched.data
        if let etag = fetched.etag {
            entry.etags[fetched.url.absoluteString] = etag
        }
        cache.channels[channel] = entry
        saveManifestCache(cache, cacheFile)
    }

    public func fetchManifest(urls: [String], cacheFile: URL?, channel: String) async throws -> FetchedData {
        var failures: [String] = []
        var allOffline = !urls.isEmpty
        for string in urls {
            do {
                let url = try Self.validatedURL(string, allowInsecureLocalhost: options.allowInsecureLocalhost)
                return try await fetchManifestOnce(url: url, cacheFile: cacheFile, channel: channel)
            } catch UpdaterError.cancelled {
                throw UpdaterError.cancelled
            } catch {
                failures.append("\(string): \(error)")
                allOffline = allOffline && Self.isOfflineError(error)
            }
        }
        let detail = failures.joined(separator: "; ")
        throw allOffline ? UpdaterError.offline(detail) : UpdaterError.manifestUnavailable(detail)
    }

    static func isOfflineError(_ error: Error) -> Bool {
        if case UpdaterError.offline = error { return true }
        let nsError = error as NSError
        guard nsError.domain == NSURLErrorDomain else { return false }
        switch nsError.code {
        case NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost, NSURLErrorCannotFindHost,
             NSURLErrorCannotConnectToHost, NSURLErrorDNSLookupFailed, NSURLErrorTimedOut,
             NSURLErrorInternationalRoamingOff, NSURLErrorDataNotAllowed:
            return true
        default:
            return false
        }
    }

    static func isOutOfSpaceError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain, nsError.code == Int(ENOSPC) || nsError.code == Int(EDQUOT) { return true }
        if nsError.domain == NSCocoaErrorDomain, nsError.code == NSFileWriteOutOfSpaceError { return true }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error { return isOutOfSpaceError(underlying) }
        return false
    }

    private func fetchManifestOnce(url: URL, cacheFile: URL?, channel: String) async throws -> FetchedData {
        if options.isCancelled() { throw UpdaterError.cancelled }
        let cache = loadManifestCache(cacheFile)
        var request = URLRequest(url: url)
        request.timeoutInterval = options.requestTimeout
        if let etag = cache.channels[channel]?.etags[url.absoluteString] {
            request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }
        var lastError: Error?
        for attempt in 0...options.retryDelays.count {
            do {
                let (data, response) = try await dataTask(request, maximumBytes: Self.maximumManifestBytes)
                guard let http = response as? HTTPURLResponse else {
                    throw UpdaterError.unexpectedHTTPResponse("response is not HTTP")
                }
                if http.statusCode == 304, let entry = cache.channels[channel] {
                    return FetchedData(url: url, data: entry.body, etag: entry.etags[url.absoluteString], notModified: true)
                }
                guard http.statusCode == 200 else {
                    throw UpdaterError.httpStatus(url.absoluteString, http.statusCode)
                }
                let etag = http.value(forHTTPHeaderField: "ETag")
                return FetchedData(url: url, data: data, etag: etag, notModified: false)
            } catch {
                lastError = error
                if attempt < options.retryDelays.count, shouldRetry(error) {
                    try? await Task.sleep(nanoseconds: UInt64(options.retryDelays[attempt] * 1_000_000_000))
                    continue
                }
                break
            }
        }
        throw lastError ?? UpdaterError.manifestUnavailable(url.absoluteString)
    }

    static let maximumManifestBytes = 4 * 1024 * 1024

    public func downloadAsset(pin: AssetPin, partFile: URL, progress: ((UInt64) -> Void)? = nil) async throws {
        guard pin.format == AssetFormatWire.zip else {
            throw UpdaterError.unsupportedAssetFormat(pin.format)
        }
        var offset = FileManager.default.fileExists(atPath: partFile.path) ? (try FileUtilities.fileSize(at: partFile)) : 0
        if offset > pin.size {
            try FileManager.default.removeItem(at: partFile)
            offset = 0
        }
        if offset == pin.size {
            if try FileUtilities.sha256File(at: partFile) == pin.sha256 {
                progress?(offset)
                return
            }
            try FileManager.default.removeItem(at: partFile)
            offset = 0
        }

        var failures: [String] = []
        var pinnedContentFailure: Error?
        var allOffline = !pin.urls.isEmpty
        for urlString in pin.urls {
            do {
                if options.isCancelled() { throw UpdaterError.cancelled }
                let url = try Self.validatedURL(urlString, allowInsecureLocalhost: options.allowInsecureLocalhost)
                if url.isFileURL {
                    if FileManager.default.fileExists(atPath: partFile.path) {
                        try FileManager.default.removeItem(at: partFile)
                    }
                    try FileManager.default.createDirectory(at: partFile.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                    try FileManager.default.copyItem(at: url, to: partFile)
                    offset = try FileUtilities.fileSize(at: partFile)
                    progress?(offset)
                } else {
                    while offset < pin.size {
                        if options.isCancelled() { throw UpdaterError.cancelled }
                        let result = try await downloadRangeWithRetries(url: url, partFile: partFile, offset: offset, expectedSize: pin.size, progress: progress)
                        offset = result
                        if offset > pin.size {
                            throw UpdaterError.downloadSizeMismatch(expected: pin.size, actual: offset)
                        }
                    }
                }
                let hash = try FileUtilities.sha256File(at: partFile)
                guard hash == pin.sha256 else {
                    try? FileManager.default.removeItem(at: partFile)
                    offset = 0
                    throw UpdaterError.sha256Mismatch(path: partFile.path)
                }
                progress?(offset)
                return
            } catch UpdaterError.cancelled {
                throw UpdaterError.cancelled
            } catch let error as UpdaterError where error.isOutOfSpace {
                throw error
            } catch {
                failures.append("\(urlString): \(error)")
                allOffline = allOffline && Self.isOfflineError(error)
                if let updaterError = error as? UpdaterError {
                    switch updaterError {
                    case .sha256Mismatch, .downloadSizeMismatch:
                        pinnedContentFailure = error
                    default:
                        break
                    }
                }
                offset = FileManager.default.fileExists(atPath: partFile.path) ? ((try? FileUtilities.fileSize(at: partFile)) ?? 0) : 0
            }
        }
        if let pinnedContentFailure {
            throw pinnedContentFailure
        }
        let detail = failures.joined(separator: "; ")
        throw allOffline ? UpdaterError.offline(detail) : UpdaterError.downloadFailed(detail)
    }

    private func downloadRangeWithRetries(url: URL, partFile: URL, offset initialOffset: UInt64, expectedSize: UInt64, progress: ((UInt64) -> Void)?) async throws -> UInt64 {
        var offset = initialOffset
        var lastError: Error?
        for attempt in 0...options.retryDelays.count {
            do {
                return try await downloadRangeOnce(url: url, partFile: partFile, offset: offset, expectedSize: expectedSize, progress: progress)
            } catch let error as UpdaterError {
                if error.isOutOfSpace { throw error }
                if case .httpStatus(_, 416) = error, offset == expectedSize {
                    return offset
                }
                if case .httpStatus(_, 200) = error, offset > 0 {
                    try? FileManager.default.removeItem(at: partFile)
                    offset = 0
                    do {
                        return try await downloadRangeOnce(url: url, partFile: partFile, offset: 0, expectedSize: expectedSize, progress: progress)
                    } catch {
                        lastError = error
                        break
                    }
                }
                lastError = error
                if !shouldRetry(error) { break }
            } catch {
                lastError = error
                if !shouldRetry(error) { break }
            }
            if FileManager.default.fileExists(atPath: partFile.path) {
                offset = (try? FileUtilities.fileSize(at: partFile)) ?? offset
            }
            if attempt < options.retryDelays.count {
                try? await Task.sleep(nanoseconds: UInt64(options.retryDelays[attempt] * 1_000_000_000))
            }
        }
        throw lastError ?? UpdaterError.unexpectedHTTPResponse("download failed")
    }

    private func downloadRangeOnce(url: URL, partFile: URL, offset: UInt64, expectedSize: UInt64, progress: ((UInt64) -> Void)?) async throws -> UInt64 {
        try FileManager.default.createDirectory(at: partFile.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if offset == 0, FileManager.default.fileExists(atPath: partFile.path) {
            try FileManager.default.removeItem(at: partFile)
        }
        if !FileManager.default.fileExists(atPath: partFile.path) {
            FileManager.default.createFile(atPath: partFile.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        let handle = try FileHandle(forWritingTo: partFile)
        try handle.seekToEnd()

        var request = URLRequest(url: url)
        request.timeoutInterval = options.requestTimeout
        if offset > 0 {
            request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
        }
        let delegate = StreamingDownloadDelegate(
            fileHandle: handle,
            startingOffset: offset,
            expectedSize: expectedSize,
            allowInsecureLocalhost: options.allowInsecureLocalhost,
            progress: progress,
            isCancelled: options.isCancelled
        )
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = options.requestTimeout
        configuration.timeoutIntervalForResource = options.resourceTimeout
        configuration.allowsExpensiveNetworkAccess = options.allowsExpensiveNetworkAccess
        configuration.allowsConstrainedNetworkAccess = options.allowsConstrainedNetworkAccess
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: request)
        let cancellationMonitor = Task {
            while !Task.isCancelled {
                if options.isCancelled() {
                    task.cancel()
                    return
                }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        defer { cancellationMonitor.cancel() }
        return try await withCheckedThrowingContinuation { continuation in
            delegate.start(continuation: continuation)
            task.resume()
        }
    }

    private func dataTask(_ request: URLRequest, maximumBytes: Int) async throws -> (Data, URLResponse) {
        if options.isCancelled() { throw UpdaterError.cancelled }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = options.requestTimeout
        configuration.timeoutIntervalForResource = max(options.requestTimeout, 60)
        configuration.allowsExpensiveNetworkAccess = options.allowsExpensiveNetworkAccess
        configuration.allowsConstrainedNetworkAccess = options.allowsConstrainedNetworkAccess
        let delegate = RedirectValidationDelegate(allowInsecureLocalhost: options.allowInsecureLocalhost)
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        return try await withThrowingTaskGroup(of: (Data, URLResponse).self) { group in
            group.addTask {
                let (bytes, response) = try await session.bytes(for: request)
                if response.expectedContentLength > Int64(maximumBytes) {
                    throw UpdaterError.unexpectedHTTPResponse("response exceeds \(maximumBytes) bytes")
                }
                var data = Data()
                var chunk = [UInt8]()
                chunk.reserveCapacity(64 * 1024)
                for try await byte in bytes {
                    chunk.append(byte)
                    if chunk.count == 64 * 1024 {
                        data.append(contentsOf: chunk)
                        chunk.removeAll(keepingCapacity: true)
                        if data.count > maximumBytes {
                            throw UpdaterError.unexpectedHTTPResponse("response exceeds \(maximumBytes) bytes")
                        }
                    }
                }
                data.append(contentsOf: chunk)
                if data.count > maximumBytes {
                    throw UpdaterError.unexpectedHTTPResponse("response exceeds \(maximumBytes) bytes")
                }
                return (data, response)
            }
            group.addTask {
                while !Task.isCancelled {
                    if options.isCancelled() { throw UpdaterError.cancelled }
                    try await Task.sleep(nanoseconds: 50_000_000)
                }
                throw CancellationError()
            }
            let result = try await group.next()!
            group.cancelAll()
            return result
        }
    }

    private func shouldRetry(_ error: Error) -> Bool {
        if let updaterError = error as? UpdaterError {
            switch updaterError {
            case .httpStatus(_, let status):
                return status == 408 || status == 429 || status >= 500
            case .insecureURL, .forbiddenHost, .invalidURL, .downloadSizeMismatch:
                return false
            default:
                return false
            }
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            switch nsError.code {
            case NSURLErrorTimedOut, NSURLErrorNetworkConnectionLost, NSURLErrorNotConnectedToInternet,
                 NSURLErrorCannotConnectToHost, NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed,
                 NSURLErrorResourceUnavailable, NSURLErrorInternationalRoamingOff, NSURLErrorDataNotAllowed:
                return true
            default:
                return false
            }
        }
        return false
    }

    private func loadManifestCache(_ file: URL?) -> ManifestCache {
        guard let file, let data = try? Data(contentsOf: file) else { return ManifestCache() }
        return (try? JSONDecoder().decode(ManifestCache.self, from: data)) ?? ManifestCache()
    }

    private func saveManifestCache(_ cache: ManifestCache, _ file: URL?) {
        guard let file, let data = try? JSONEncoder().encode(cache) else { return }
        try? AtomicFileWriter.write(data, to: file)
    }
}

enum AssetFormatWire {
    static let zip = "zip"
}

class RedirectValidationDelegate: NSObject, URLSessionTaskDelegate {
    let allowInsecureLocalhost: Bool

    init(allowInsecureLocalhost: Bool) {
        self.allowInsecureLocalhost = allowInsecureLocalhost
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let string = request.url?.absoluteString,
              let _ = try? HTTPClient.validatedURL(string, allowInsecureLocalhost: allowInsecureLocalhost) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

final class StreamingDownloadDelegate: RedirectValidationDelegate, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let fileHandle: FileHandle
    private let startingOffset: UInt64
    private let expectedSize: UInt64
    private let progress: ((UInt64) -> Void)?
    private let isCancelled: @Sendable () -> Bool
    private var continuation: CheckedContinuation<UInt64, Error>?
    private var bytesThisResponse: UInt64 = 0
    private var failure: Error?
    private var responseAccepted = false

    init(
        fileHandle: FileHandle,
        startingOffset: UInt64,
        expectedSize: UInt64,
        allowInsecureLocalhost: Bool,
        progress: ((UInt64) -> Void)?,
        isCancelled: @escaping @Sendable () -> Bool
    ) {
        self.fileHandle = fileHandle
        self.startingOffset = startingOffset
        self.expectedSize = expectedSize
        self.progress = progress
        self.isCancelled = isCancelled
        super.init(allowInsecureLocalhost: allowInsecureLocalhost)
    }

    func start(continuation: CheckedContinuation<UInt64, Error>) {
        lock.lock()
        self.continuation = continuation
        lock.unlock()
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        lock.lock()
        defer { lock.unlock() }
        guard failure == nil else {
            completionHandler(.cancel)
            return
        }
        if isCancelled() {
            failure = UpdaterError.cancelled
            completionHandler(.cancel)
            return
        }
        guard let http = response as? HTTPURLResponse else {
            failure = UpdaterError.unexpectedHTTPResponse("response is not HTTP")
            completionHandler(.cancel)
            return
        }
        let urlString = http.url?.absoluteString ?? dataTask.originalRequest?.url?.absoluteString ?? ""
        if startingOffset == 0 {
            guard http.statusCode == 200 else {
                failure = UpdaterError.httpStatus(urlString, http.statusCode)
                completionHandler(.cancel)
                return
            }
        } else if http.statusCode == 200 {
            failure = UpdaterError.httpStatus(urlString, 200)
            completionHandler(.cancel)
            return
        } else {
            guard http.statusCode == 206 else {
                failure = UpdaterError.httpStatus(urlString, http.statusCode)
                completionHandler(.cancel)
                return
            }
            guard validContentRange(http.value(forHTTPHeaderField: "Content-Range"), offset: startingOffset) else {
                failure = UpdaterError.unexpectedHTTPResponse("Content-Range does not start at \(startingOffset)")
                completionHandler(.cancel)
                return
            }
        }
        let expectedRemaining = expectedSize - startingOffset
        if http.expectedContentLength >= 0, UInt64(http.expectedContentLength) != expectedRemaining {
            failure = UpdaterError.unexpectedHTTPResponse("content length \(http.expectedContentLength) does not match remaining pinned size \(expectedRemaining)")
            completionHandler(.cancel)
            return
        }
        responseAccepted = true
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        defer { lock.unlock() }
        guard failure == nil, responseAccepted else { return }
        if isCancelled() {
            failure = UpdaterError.cancelled
            dataTask.cancel()
            return
        }
        let total = startingOffset + bytesThisResponse + UInt64(data.count)
        guard total <= expectedSize else {
            failure = UpdaterError.downloadSizeMismatch(expected: expectedSize, actual: total)
            dataTask.cancel()
            return
        }
        do {
            try fileHandle.write(contentsOf: data)
            bytesThisResponse += UInt64(data.count)
            progress?(startingOffset + bytesThisResponse)
        } catch {
            if HTTPClient.isOutOfSpaceError(error) {
                failure = UpdaterError.notEnoughDiskSpace(required: expectedSize - startingOffset - bytesThisResponse, available: 0)
            } else {
                failure = error
            }
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        defer { lock.unlock() }
        try? fileHandle.close()
        var finalError = failure ?? error
        if isCancelled() {
            finalError = UpdaterError.cancelled
        }
        let result: Result<UInt64, Error>
        if let finalError {
            result = .failure(finalError)
        } else if !responseAccepted {
            result = .failure(UpdaterError.unexpectedHTTPResponse("download ended before response was accepted"))
        } else {
            result = .success(startingOffset + bytesThisResponse)
        }
        guard let continuation else { return }
        self.continuation = nil
        switch result {
        case .success(let value): continuation.resume(returning: value)
        case .failure(let error): continuation.resume(throwing: error)
        }
    }

    private func validContentRange(_ header: String?, offset: UInt64) -> Bool {
        guard let header, header.hasPrefix("bytes ") else { return false }
        let rest = header.dropFirst(6)
        guard let dash = rest.firstIndex(of: "-") else { return false }
        let startText = rest[..<dash]
        return UInt64(startText) == offset
    }
}
