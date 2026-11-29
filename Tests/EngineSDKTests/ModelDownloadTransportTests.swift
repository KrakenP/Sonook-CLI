import AudioCore
@testable import EngineSDK
import Foundation
import Testing

/// Intercept every request, including unexpected URLs. No sockets or external services.
private final class RepositoryStub: URLProtocol, @unchecked Sendable {
    static let filename = "权 重#?%.safetensors"
    static let bytes = Data((0..<(600 * 1024)).map { UInt8(truncatingIfNeeded: $0) })
    static let offset = 19000

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else { return }
        var status = 200
        var headers: [String: String] = [:]
        var body = Data()
        let path = url.path(percentEncoded: false)
        switch (url.host, path) {
        case ("huggingface.co", "/api/models/org/model/tree/main"):
            if url.query == "recursive=true" {
                headers["Link"] = "<https://huggingface.co/api/models/org/model/tree/main?recursive=true&cursor=2>; rel=\"next\""
                body = Data(#"[{"type":"directory","path":"nested"},{"type":"file","path":"config.json","size":2},{"type":"file","path":".gitattributes","size":1}]"#.utf8)
            } else if url.query == "recursive=true&cursor=2" {
                body = Data("""
                    [{"type":"file","path":"nested/weights","size":9,"lfs":{"oid":"\(String(repeating: "A", count: 64))","size":9}},
                     {"type":"file","path":"README.md","size":1}]
                    """.utf8)
            } else { status = 404 }
        case ("modelscope.cn", "/api/v1/models/org/model/repo/files"):
            #expect(url.query == "Revision=master&Recursive=True")
            body = Data("""
                {"Data":{"Files":[{"Type":"tree","Path":"nested"},{"Type":"blob","Path":"config.json","Size":2,"Sha256":"bad"},
                 {"Type":"blob","Path":"nested/weights","Size":9,"Sha256":"\(String(repeating: "A", count: 64))"},
                 {"Type":"blob","Path":"nested/.DS_Store","Size":1},{"Type":"blob","Path":"README.md","Size":1}]}}
                """.utf8)
        case ("huggingface.co", "/org/model/resolve/main/nested/" + Self.filename),
             ("modelscope.cn", "/models/org/model/resolve/master/nested/" + Self.filename):
            #expect(url.fragment == nil && url.query == nil)
            #expect(request.value(forHTTPHeaderField: "Range") == "bytes=\(Self.offset)-")
            if url.host == "huggingface.co" {
                status = 206
                headers["Content-Range"] = "bytes \(Self.offset)-\(Self.bytes.count - 1)/\(Self.bytes.count)"
                body = Self.bytes.suffix(from: Self.offset)
            } else {
                // Server ignores Range and sends the whole file.
                body = Self.bytes
            }
        case (_, "/org/model/resolve/main/wrong-range"):
            status = 206
            headers["Content-Range"] = "bytes 0-1/2"
            body = Data([0, 0])
        default: status = 404
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}

@Suite struct ModelDownloadTransportTests {
    private func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RepositoryStub.self]
        return URLSession(configuration: configuration)
    }

    @Test(arguments: ModelDownloadSource.allCases)
    func manifestShapesAndPagination(_ source: ModelDownloadSource) async throws {
        let session = session()
        defer { session.invalidateAndCancel() }
        let transport = URLSessionModelDownloadTransport(session: session)
        let files = try await transport.fetchManifest(repoID: "org/model", source: source)
        #expect(files == [
            .init(relativePath: "config.json", byteSize: 2),
            .init(relativePath: "nested/weights", byteSize: 9, expectedSHA256: String(repeating: "a", count: 64)),
            .init(relativePath: "README.md", byteSize: 1)
        ])
    }

    @Test(arguments: ModelDownloadSource.allCases)
    func realTransportAppends206AndRestarts200(_ source: ModelDownloadSource) async throws {
        let session = session()
        defer { session.invalidateAndCancel() }
        let target = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: target) }
        let bytes = RepositoryStub.bytes
        let offset = RepositoryStub.offset
        // A 200 must overwrite every byte of the deliberately wrong prefix.
        try (source == .modelScope ? Data(repeating: 1, count: offset) : bytes.prefix(offset)).write(to: target)
        let file = ModelRemoteFile(relativePath: "nested/" + RepositoryStub.filename, byteSize: Int64(bytes.count))
        let transport = URLSessionModelDownloadTransport(session: session)
        let chunks = AsyncStream<Int64>.makeStream()
        let written = try await transport.downloadFile(repoID: "org/model", source: source, file: file, destinationPartURL: target,
                                                       existingBytes: Int64(offset)) { chunks.continuation.yield($0) }
        chunks.continuation.finish()
        var updates: [Int64] = []
        for await delta in chunks.stream { updates.append(delta) }
        #expect(updates.count >= 2 && updates.allSatisfy { $0 > 0 && $0 <= 256 * 1024 })
        #expect(updates.reduce(0, +) == Int64(bytes.count - offset))
        #expect(written == bytes.count)
        #expect(try Data(contentsOf: target) == bytes)
    }

    @Test(arguments: ["missing", "wrong-range"])
    func responseErrorsPreserveTheExistingPartial(_ filename: String) async throws {
        let session = session()
        defer { session.invalidateAndCancel() }
        let target = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: target) }
        try Data([42]).write(to: target)
        let transport = URLSessionModelDownloadTransport(session: session)
        await #expect(throws: EngineSDKError.self) {
            try await transport.downloadFile(repoID: "org/model", source: .huggingFace, file: .init(relativePath: filename, byteSize: 2),
                                             destinationPartURL: target, existingBytes: 1) { _ in Issue.record("Unexpected progress") }
        }
        #expect(try Data(contentsOf: target) == Data([42]))
    }
}
