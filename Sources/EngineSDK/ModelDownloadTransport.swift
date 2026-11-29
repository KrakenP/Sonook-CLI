import AudioCore
import Darwin
import Foundation

public protocol ModelDownloadTransport: Sendable {
    func fetchManifest(repoID: String, source: ModelDownloadSource) async throws -> [ModelRemoteFile]
    /// Report incremental bytes beyond the supplied offset. Return the resulting full file length.
    func downloadFile(repoID: String, source: ModelDownloadSource, file: ModelRemoteFile, destinationPartURL: URL,
                      existingBytes: Int64, onChunk: @Sendable (Int64) -> Void) async throws -> Int64
}

enum ModelRepositoryPath {
    static func components(_ path: String) throws -> [String] {
        let parts = path.components(separatedBy: "/")
        guard !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }),
              !path.contains("\\"), !path.utf8.contains(0) else {
            throw EngineSDKError.invalidInput("Invalid relative model file path: \(path.debugDescription)")
        }
        return parts
    }

    static func isSHA256(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }
    }
}

public struct URLSessionModelDownloadTransport: ModelDownloadTransport {
    private let session: URLSession

    public init(session: URLSession = .shared) { self.session = session }

    private func url(repoID: String, source: ModelDownloadSource, file: String? = nil) throws -> URL {
        let repo = try ModelRepositoryPath.components(repoID)
        guard repo.count == 2 else { throw EngineSDKError.invalidInput("Expected a repository owner and name.") }
        let base: String
        let path: String
        var query: [URLQueryItem] = []
        switch (source, file) {
        case (.huggingFace, nil):
            base = "https://huggingface.co"
            path = "api/models/\(repoID)/tree/main"
            query = [.init(name: "recursive", value: "true")]
        case (.modelScope, nil):
            base = "https://modelscope.cn"
            path = "api/v1/models/\(repoID)/repo/files"
            query = [.init(name: "Revision", value: "master"), .init(name: "Recursive", value: "True")]
        case (.huggingFace, let file?):
            base = "https://huggingface.co"
            path = "\(repoID)/resolve/main/\(file)"
        case (.modelScope, let file?):
            base = "https://modelscope.cn"
            path = "models/\(repoID)/resolve/master/\(file)"
        }
        var parts = URLComponents(string: base)!
        parts.path = "/" + path
        parts.queryItems = query.isEmpty ? nil : query
        guard let result = parts.url else { throw EngineSDKError.invalidInput("Invalid model repository URL.") }
        return result
    }

    public func fetchManifest(repoID: String, source: ModelDownloadSource) async throws -> [ModelRemoteFile] {
        let first = try url(repoID: repoID, source: source)
        var page: URL? = first
        var visited = Set<URL>()
        var files: [ModelRemoteFile] = []
        while let current = page {
            try Task.checkCancellation()
            guard visited.insert(current).inserted else { throw EngineSDKError.invalidInput("Repeated manifest page.") }
            let (data, response) = try await session.data(from: current)
            let http = try checkedResponse(response)
            files += try Self.parseManifest(data, source: source)
            page = nil
            if source == .huggingFace, let links = http.value(forHTTPHeaderField: "Link") {
                for link in links.components(separatedBy: ",") where link.contains("rel=\"next\"") {
                    guard let start = link.firstIndex(of: "<"), let end = link[start...].firstIndex(of: ">"),
                          let next = URL(string: String(link[link.index(after: start)..<end]), relativeTo: current)?.absoluteURL,
                          next.scheme == first.scheme, next.host == first.host, next.port == first.port, next.path == first.path
                    else { throw EngineSDKError.invalidInput("Invalid manifest pagination link.") }
                    page = next
                }
            }
        }
        return files
    }

    static func parseManifest(_ data: Data, source: ModelDownloadSource) throws -> [ModelRemoteFile] {
        struct HFEntry: Decodable {
            struct LFS: Decodable {
                let oid: String?
                let size: Int64?
            }
            let type: String
            let path: String
            let size: Int64?
            let lfs: LFS?
        }
        struct MSManifest: Decodable {
            struct Payload: Decodable {
                struct Entry: Decodable {
                    let type: String
                    let path: String
                    let size: Int64?
                    let sha256: String?

                    enum CodingKeys: String, CodingKey {
                        case type = "Type", path = "Path", size = "Size", sha256 = "Sha256"
                    }
                }
                let Files: [Entry]
            }
            let Data: Payload
        }
        func file(_ path: String, _ size: Int64?, _ hash: String?) throws -> ModelRemoteFile? {
            let parts = try ModelRepositoryPath.components(path)
            guard !parts.contains(where: { $0.lowercased().hasPrefix(".git") || $0 == ".DS_Store" }) else { return nil }
            guard let size, size >= 0 else { throw EngineSDKError.invalidInput("Missing or invalid size for \(path).") }
            return ModelRemoteFile(relativePath: path, byteSize: size,
                                   expectedSHA256: hash.flatMap { ModelRepositoryPath.isSHA256($0) ? $0.lowercased() : nil })
        }
        switch source {
        case .huggingFace:
            return try JSONDecoder().decode([HFEntry].self, from: data).compactMap {
                try $0.type == "file" ? file($0.path, $0.lfs?.size ?? $0.size, $0.lfs?.oid) : nil
            }
        case .modelScope:
            return try JSONDecoder().decode(MSManifest.self, from: data).Data.Files.compactMap {
                try $0.type == "blob" ? file($0.path, $0.size, $0.sha256) : nil
            }
        }
    }

    private func checkedResponse(_ response: URLResponse) throws -> HTTPURLResponse {
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard (200..<300).contains(http.statusCode) else {
            throw EngineSDKError.invalidInput("Model repository returned HTTP \(http.statusCode).")
        }
        return http
    }

    public func downloadFile(repoID: String, source: ModelDownloadSource, file: ModelRemoteFile, destinationPartURL: URL,
                             existingBytes: Int64, onChunk: @Sendable (Int64) -> Void) async throws -> Int64 {
        _ = try ModelRepositoryPath.components(file.relativePath)
        guard existingBytes >= 0, existingBytes <= file.byteSize else {
            throw EngineSDKError.invalidInput("Invalid resume offset for \(file.relativePath).")
        }
        // Pin the destination parent before awaiting headers. A directory replaced by a
        // symlink while the server is responding cannot redirect the write.
        let parent = open(destinationPartURL.deletingLastPathComponent().path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(parent) }
        var request = URLRequest(url: try url(repoID: repoID, source: source, file: file.relativePath))
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if existingBytes > 0 { request.setValue("bytes=\(existingBytes)-", forHTTPHeaderField: "Range") }
        let (stream, response) = try await session.bytes(for: request)
        let http = try checkedResponse(response)
        let offset: Int64
        switch http.statusCode {
        case 206:
            guard file.byteSize > existingBytes,
                  http.value(forHTTPHeaderField: "Content-Range") == "bytes \(existingBytes)-\(file.byteSize - 1)/\(file.byteSize)" else {
                throw EngineSDKError.invalidInput("Unexpected Content-Range for \(file.relativePath).")
            }
            offset = existingBytes
        case 200: offset = 0
        default: throw URLError(.badServerResponse)
        }

        let fd = openat(parent, destinationPartURL.lastPathComponent, O_CREAT | O_WRONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              offset == 0 || info.st_size == offset else { throw EngineSDKError.invalidInput("Invalid partial model file.") }
        try handle.truncate(atOffset: UInt64(offset))
        try handle.seek(toOffset: UInt64(offset))
        var written = offset
        let blockSize = 256 * 1024
        var buffer = Data()
        buffer.reserveCapacity(blockSize)
        func flush() throws {
            guard !buffer.isEmpty else { return }
            guard file.byteSize == 0 || Int64(buffer.count) <= file.byteSize - written else {
                throw EngineSDKError.invalidInput("Response exceeds manifest size for \(file.relativePath).")
            }
            try handle.write(contentsOf: buffer)
            let previous = written
            written += Int64(buffer.count)
            // If the server ignored Range, re-writing the old prefix adds no new progress.
            let newBytes = written - max(previous, existingBytes)
            if newBytes > 0 { onChunk(newBytes) }
            buffer.removeAll(keepingCapacity: true)
        }
        for try await byte in stream {
            buffer.append(byte)
            if buffer.count == blockSize {
                try flush()
                try Task.checkCancellation()
            }
        }
        try flush()
        try Task.checkCancellation()
        return written
    }
}
