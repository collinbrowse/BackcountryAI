import Foundation

/// Downloads a model from Hugging Face into Application Support, writing each file to disk as it arrives, so an
/// interrupted download picks up where it stopped instead of starting over.
///
/// Only Xcode builds use it, until the `answers` pack is on App Store Connect: App Store builds get the model as an
/// Apple-hosted asset pack, which iOS resumes on its own. The Hugging Face library this replaces downloaded each file
/// into a temporary file that was dropped when the transfer stopped, so every interruption started the 3 GB of
/// weights over and left the partial file behind in tmp/.
actor HubModelDownload {
    struct RemoteFile: Decodable, Equatable, Sendable {
        let type: String
        let path: String
        let size: Int64
    }

    enum DownloadError: LocalizedError, Equatable {
        case badResponse(status: Int)
        case wrongSize(path: String, expected: Int64, got: Int64)

        var errorDescription: String? {
            switch self {
            case .badResponse(let status): "the server answered \(status)"
            case let .wrongSize(path, expected, got): "\(path) is \(got) bytes, expected \(expected)"
            }
        }
    }

    let repo: String
    let revision: String
    /// Where the finished model is: the folder MLX loads it from.
    nonisolated let folder: URL
    private let endpoint: URL
    private let configuration: URLSessionConfiguration
    /// Tries per file before giving up. Each try starts where the last one stopped.
    private let attempts: Int
    private let retryDelay: Duration

    init(repo: String, revision: String,
         root: URL = .applicationSupportDirectory.appending(path: "Models", directoryHint: .isDirectory),
         endpoint: URL = URL(string: "https://huggingface.co")!,
         configuration: URLSessionConfiguration = .default,
         attempts: Int = 4, retryDelay: Duration = .seconds(2)) {
        self.repo = repo
        self.revision = revision
        self.folder = root.appending(path: repo.replacing("/", with: "--"), directoryHint: .isDirectory)
            .appending(path: revision, directoryHint: .isDirectory)
        self.endpoint = endpoint
        self.configuration = configuration
        self.attempts = attempts
        self.retryDelay = retryDelay
    }

    /// Written last, so a folder without it is never loaded half-downloaded.
    private nonisolated var marker: URL { folder.appending(path: ".complete") }
    nonisolated var isComplete: Bool { FileManager.default.fileExists(atPath: marker.path) }

    /// The files the model loader reads.
    static func wanted(_ files: [RemoteFile]) -> [RemoteFile] {
        files.filter { file in file.type == "file" && [".safetensors", ".json", ".jinja"].contains { file.path.hasSuffix($0) } }
    }

    /// Downloads whatever isn't on the phone yet and returns the model's folder.
    /// - Parameter progress: the fraction done, counting bytes kept from earlier tries.
    func run(progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> URL {
        if isComplete { return folder }
        var folder = folder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Not worth backing up: it downloads again.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)

        let files = Self.wanted(try await list())
        let total = max(1, files.reduce(0) { $0 + $1.size })
        var kept = files.reduce(Int64(0)) { $0 + Self.bytesOnDisk($1, in: folder) }
        let free = (try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage) ?? 0
        let needed = total - kept + 200_000_000
        if free > 0 && free < needed { throw LibraryStore.StoreError.noSpace(needed: needed, free: free) }
        progress(Double(kept) / Double(total))

        for file in files {
            let final = folder.appending(path: file.path)
            if Self.size(of: final) == file.size { continue }
            let before = kept - Self.bytesOnDisk(file, in: folder)
            try await fetch(file, to: final) { onDisk in progress(Double(before + onDisk) / Double(total)) }
            kept = before + file.size
        }
        FileManager.default.createFile(atPath: marker.path, contents: nil)
        progress(1)
        return folder
    }

    /// Deletes the model and anything half-downloaded.
    func delete() {
        try? FileManager.default.removeItem(at: folder)
    }

    // MARK: - Files

    private func list() async throws -> [RemoteFile] {
        let url = endpoint.appending(path: "api/models/\(repo)/tree/\(revision)")
            .appending(queryItems: [URLQueryItem(name: "recursive", value: "1")])
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(from: url)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw DownloadError.badResponse(status: status) }
        return try JSONDecoder().decode([RemoteFile].self, from: data)
    }

    /// Downloads one file into `<name>.part`, retrying from where it stopped, then renames it.
    private func fetch(_ file: RemoteFile, to final: URL, onDisk: @escaping @Sendable (Int64) -> Void) async throws {
        let part = Self.partURL(final)
        try FileManager.default.createDirectory(at: final.deletingLastPathComponent(), withIntermediateDirectories: true)
        let url = endpoint.appending(path: "\(repo)/resolve/\(revision)/\(file.path)")
        // Each try keeps what it received, so the next starts there. A try can also end early without an error,
        // when the server closes the connection; that counts as a try too.
        for attempt in 1...attempts {
            let offset = Self.size(of: part) ?? 0
            if offset >= file.size { break }
            do {
                try await PartWriter.download(url, to: part, from: offset, configuration: configuration, onDisk: onDisk)
            } catch let error as URLError where error.code == .cancelled {
                throw CancellationError()  // what's on disk stays for next time
            } catch is URLError where attempt < attempts && !Task.isCancelled {
                // A dropped connection, or the app coming back from the background: try again from here.
                try await Task.sleep(for: retryDelay)
            }
        }
        let got = Self.size(of: part) ?? 0
        guard got == file.size else {
            // Longer than the file can only mean a bad append: start this file over next time.
            if got > file.size { try? FileManager.default.removeItem(at: part) }
            throw DownloadError.wrongSize(path: file.path, expected: file.size, got: got)
        }
        try? FileManager.default.removeItem(at: final)
        try FileManager.default.moveItem(at: part, to: final)
    }

    private static func partURL(_ final: URL) -> URL {
        final.deletingLastPathComponent().appending(path: final.lastPathComponent + ".part")
    }

    private static func size(of url: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
    }

    private static func bytesOnDisk(_ file: RemoteFile, in folder: URL) -> Int64 {
        let final = folder.appending(path: file.path)
        if let size = size(of: final) { return min(size, file.size) }
        return min(size(of: partURL(final)) ?? 0, file.size)
    }
}

/// Streams one HTTP response onto the end of a file, so the bytes are kept however the transfer ends.
private final class PartWriter: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    // Touched only on the session's serial delegate queue, after `continuation` is set.
    private let handle: FileHandle
    private let offset: Int64
    private let onDisk: @Sendable (Int64) -> Void
    private var written: Int64 = 0
    private var failure: Error?
    private var continuation: CheckedContinuation<Void, Error>?

    private init(handle: FileHandle, offset: Int64, onDisk: @escaping @Sendable (Int64) -> Void) {
        self.handle = handle
        self.offset = offset
        self.onDisk = onDisk
    }

    static func download(_ url: URL, to part: URL, from offset: Int64, configuration: URLSessionConfiguration,
                         onDisk: @escaping @Sendable (Int64) -> Void) async throws {
        if !FileManager.default.fileExists(atPath: part.path) {
            FileManager.default.createFile(atPath: part.path, contents: nil)
        }
        let handle = try FileHandle(forWritingTo: part)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(offset))
        try handle.truncate(atOffset: UInt64(offset))

        var request = URLRequest(url: url)
        if offset > 0 { request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range") }
        let writer = PartWriter(handle: handle, offset: offset, onDisk: onDisk)
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: configuration, delegate: writer, delegateQueue: queue)
        defer { session.finishTasksAndInvalidate() }
        let task = session.dataTask(with: request)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.addOperation {
                    writer.continuation = continuation
                    task.resume()
                }
            }
        } onCancel: {
            task.cancel()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        switch status {
        case 206 where offset > 0:
            completionHandler(.allow)
        case 200:
            // The whole file, whatever was asked for: drop what was kept and write it from the start.
            if offset > 0 {
                do {
                    try handle.truncate(atOffset: 0)
                } catch {
                    failure = error
                    return completionHandler(.cancel)
                }
            }
            written = -offset
            completionHandler(.allow)
        default:
            failure = HubModelDownload.DownloadError.badResponse(status: status)
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        do {
            try handle.write(contentsOf: data)
            written += Int64(data.count)
            onDisk(offset + written)
        } catch {
            failure = error  // most likely the disk is full
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        try? handle.synchronize()
        if let failure {
            continuation?.resume(throwing: failure)
        } else if let error {
            continuation?.resume(throwing: error)
        } else {
            continuation?.resume()
        }
        continuation = nil
    }
}
