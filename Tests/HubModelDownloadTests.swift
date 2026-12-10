import Foundation
import Testing
@testable import BackcountryAI

/// A fake Hugging Face: lists two model files and a README, and serves them with range requests. The weights
/// transfer can end partway, like a dropped connection or the app being suspended.
private final class FakeHub: URLProtocol, @unchecked Sendable {
    static let config = Data("{\"a\": 1}".utf8)
    static let weights = Data((0..<1000).map { UInt8($0 % 251) })

    private static let lock = NSLock()
    nonisolated(unsafe) private static var _cutAfter: Int?
    nonisolated(unsafe) private static var _ranges: [String?] = []

    /// The next weights transfer ends after this many bytes.
    static var cutAfter: Int? {
        get { lock.withLock { _cutAfter } }
        set { lock.withLock { _cutAfter = newValue } }
    }
    /// The Range header of each weights request, in order.
    static var ranges: [String?] { lock.withLock { _ranges } }
    static func reset() { lock.withLock { _cutAfter = nil; _ranges = [] } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        if url.path.contains("/api/models/") {
            let list = """
            [{"type":"file","path":"README.md","size":5},
             {"type":"file","path":"config.json","size":\(Self.config.count)},
             {"type":"file","path":"model.safetensors","size":\(Self.weights.count)}]
            """
            return send(200, Data(list.utf8))
        }
        if url.lastPathComponent == "config.json" { return send(200, Self.config) }
        let range = request.value(forHTTPHeaderField: "Range")
        Self.lock.withLock { Self._ranges.append(range) }
        let start = range.flatMap { Int($0.dropFirst("bytes=".count).dropLast()) } ?? 0
        let body = Self.weights[start...]
        let cut = Self.lock.withLock { () -> Int? in
            defer { Self._cutAfter = nil }
            return Self._cutAfter
        }
        let response = HTTPURLResponse(url: url, statusCode: range == nil ? 200 : 206, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Length": "\(body.count)"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if let cut {
            // The connection closes early. (Failing the request instead would test URLSession, not the app: with
            // a URLProtocol it discards the response and data of a failed request, which a real network doesn't.)
            client?.urlProtocol(self, didLoad: Data(body.prefix(cut)))
            client?.urlProtocolDidFinishLoading(self)
        } else {
            client?.urlProtocol(self, didLoad: Data(body))
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    private func send(_ status: Int, _ data: Data) {
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}

@Suite(.serialized)
struct HubModelDownloadTests {
    private func download(attempts: Int) -> HubModelDownload {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeHub.self]
        let root = FileManager.default.temporaryDirectory.appending(path: "hub-test-\(UUID().uuidString)")
        return HubModelDownload(repo: "test/model", revision: "abc", root: root,
                                endpoint: URL(string: "https://hub.test")!, configuration: configuration,
                                attempts: attempts, retryDelay: .zero)
    }

    @Test func keepsOnlyTheFilesTheLoaderReads() {
        let files = [("README.md", "file"), ("config.json", "file"), ("model.safetensors", "file"),
                     ("chat_template.jinja", "file"), ("images", "directory"), (".gitattributes", "file")]
            .map { HubModelDownload.RemoteFile(type: $0.1, path: $0.0, size: 1) }
        #expect(HubModelDownload.wanted(files).map(\.path) == ["config.json", "model.safetensors", "chat_template.jinja"])
    }

    @Test func picksUpAnInterruptedDownloadWhereItStopped() async throws {
        FakeHub.reset()
        let hub = download(attempts: 1)
        defer { try? FileManager.default.removeItem(at: hub.folder) }
        FakeHub.cutAfter = 400
        await #expect(throws: HubModelDownload.DownloadError.self) { try await hub.run() }
        #expect(!hub.isComplete)
        let part = hub.folder.appending(path: "model.safetensors.part")
        #expect((try? Data(contentsOf: part)) == FakeHub.weights.prefix(400))  // what arrived was kept

        let folder = try await hub.run()
        #expect(FakeHub.ranges == [nil, "bytes=400-"])  // the second try asked only for the rest
        #expect(try Data(contentsOf: folder.appending(path: "model.safetensors")) == FakeHub.weights)
        #expect(try Data(contentsOf: folder.appending(path: "config.json")) == FakeHub.config)
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "README.md").path))
        #expect(hub.isComplete)
    }

    @Test func retriesADroppedConnectionOnItsOwn() async throws {
        FakeHub.reset()
        let hub = download(attempts: 3)
        defer { try? FileManager.default.removeItem(at: hub.folder) }
        FakeHub.cutAfter = 250
        let seen = Progressions()
        let folder = try await hub.run { seen.append($0) }
        #expect(FakeHub.ranges == [nil, "bytes=250-"])
        #expect(try Data(contentsOf: folder.appending(path: "model.safetensors")) == FakeHub.weights)
        #expect(seen.values.last == 1)
        #expect(zip(seen.values, seen.values.dropFirst()).allSatisfy { $0 <= $1 })  // never goes backwards
    }

    @Test func aFinishedDownloadDoesNothing() async throws {
        FakeHub.reset()
        let hub = download(attempts: 1)
        defer { try? FileManager.default.removeItem(at: hub.folder) }
        _ = try await hub.run()
        _ = try await hub.run()
        #expect(FakeHub.ranges.count == 1)
    }
}

private final class Progressions: @unchecked Sendable {
    private let lock = NSLock()
    private var _values: [Double] = []
    var values: [Double] { lock.withLock { _values } }
    func append(_ value: Double) { lock.withLock { _values.append(value) } }
}
