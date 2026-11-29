import AudioCore
import CryptoKit
@testable import EngineSDK
import Foundation
import os
import Testing

private func digest(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

private actor FakeModelDownloadTransport: ModelDownloadTransport {
    struct Request: Equatable {
        let repo: String
        let source: ModelDownloadSource
        let path: String
        let offset: Int64
    }

    let manifest: [ModelRemoteFile]
    let data: [String: Data]
    let beforeDownload: (@Sendable () async -> Void)?
    private(set) var requests: [Request] = []

    init(_ files: [(String, Data)], manifest: [ModelRemoteFile]? = nil, beforeDownload: (@Sendable () async -> Void)? = nil) {
        data = Dictionary(uniqueKeysWithValues: files)
        self.beforeDownload = beforeDownload
        self.manifest = manifest ?? files.map {
            ModelRemoteFile(relativePath: $0.0, byteSize: Int64($0.1.count), expectedSHA256: digest($0.1))
        }
    }

    func fetchManifest(repoID: String, source: ModelDownloadSource) async throws -> [ModelRemoteFile] { manifest }

    func downloadFile(repoID: String, source: ModelDownloadSource, file: ModelRemoteFile, destinationPartURL: URL,
                      existingBytes: Int64, onChunk: @Sendable (Int64) -> Void) async throws -> Int64 {
        requests.append(Request(repo: repoID, source: source, path: file.relativePath, offset: existingBytes))
        await beforeDownload?()
        let content = try #require(data[file.relativePath])
        if existingBytes == 0 { try Data().write(to: destinationPartURL) }
        let handle = try FileHandle(forWritingTo: destinationPartURL)
        defer { try? handle.close() }
        #expect(try handle.seekToEnd() == UInt64(existingBytes))
        for i in Int(existingBytes)..<content.count {
            try Task.checkCancellation()
            try handle.write(contentsOf: content[i...i])
            onChunk(1)
        }
        return Int64(content.count)
    }
}

@Suite struct ModelDownloadTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    private let descriptor = RecommendedModelCatalog.defaultModels[0]
    private let contents = Data("model weights".utf8)

    @Test(arguments: ModelDownloadSource.allCases)
    func downloadsVerifiesRegistersAndSkipsVerifiedFiles(_ source: ModelDownloadSource) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = try SonookEngine(workspaceRoot: root)
        let files = [("config.json", Data("{}".utf8)), ("nested/权重.safetensors", contents), ("empty.txt", Data())]
        let fake = FakeModelDownloadTransport(files)
        let progress = OSAllocatedUnfairLock(initialState: [ModelDownloadProgress]())
        let entry = try await engine.downloadRecommendedModel(descriptor, source: source, transport: fake) { event in
            progress.withLock { $0.append(event) }
        }
        let target = SonookWorkspaceLayout.modelDirectory(workspaceRoot: root, modelID: descriptor.defaultModelID)
        #expect(entry.localPath == target.resolvingSymlinksInPath().path && entry.modelID == descriptor.defaultModelID)
        #expect(entry.license == descriptor.license && entry.revision == source.rawValue && entry.quantization == descriptor.quantization)
        #expect(entry.estimatedPeakBytes == UInt64(descriptor.estimatedPeakMiB) * 1024 * 1024 && descriptor.matches(entry))
        #expect(try await engine.listModels() == [entry])
        let requests = await fake.requests
        #expect(requests.map(\.path) == files.map(\.0))
        #expect(requests.allSatisfy { $0.source == source && $0.repo == descriptor.repoID(for: source) && $0.offset == 0 })
        let events = progress.withLock { $0 }
        #expect(events.first?.phase == .fetchingManifest && events.last?.phase == .completed)
        #expect(events.contains { $0.phase == .verifying } && events.contains { $0.phase == .registering })
        #expect(events.map(\.downloadedBytes) == events.map(\.downloadedBytes).sorted())
        #expect(events.map(\.completedFiles) == events.map(\.completedFiles).sorted())
        #expect(events.allSatisfy { $0.downloadedBytes <= $0.totalBytes && $0.bytesPerSecond >= 0 && $0.source == source })
        let expectedBytes = files.reduce(Int64(0)) { $0 + Int64($1.1.count) }
        #expect(events.last?.completedFiles == 3 && events.last?.downloadedBytes == expectedBytes)
        for (path, data) in files { #expect(try Data(contentsOf: target.appendingPathComponent(path)) == data) }
        _ = try await engine.downloadRecommendedModel(descriptor, source: source, transport: fake)
        #expect(await fake.requests == requests)
        // An existing, same-size file with different bytes must be replaced.
        try Data("xx".utf8).write(to: target.appendingPathComponent("config.json"))
        _ = try await engine.downloadRecommendedModel(descriptor, source: source, transport: fake)
        #expect(await fake.requests.count == requests.count + 1)
        #expect(try Data(contentsOf: target.appendingPathComponent("config.json")) == files[0].1)
    }

    @Test func resumesPartialThenPreservesItAcrossCancellation() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = try SonookEngine(workspaceRoot: root)
        let target = root.appendingPathComponent("custom")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let part = target.appendingPathComponent("weights.sonookpart")
        try contents.prefix(3).write(to: part)
        let fake = FakeModelDownloadTransport([("weights", contents)])
        let task = Task {
            try await engine.downloadRecommendedModel(descriptor, destinationDirectory: target, transport: fake) { p in
                if p.phase == .downloading && p.downloadedBytes == 6 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try Data(contentsOf: part) == contents.prefix(6))
        #expect(try await engine.listModels().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: target.appendingPathComponent("weights").path))
        let entry = try await engine.downloadRecommendedModel(descriptor, destinationDirectory: target, transport: fake)
        #expect(await fake.requests.map(\.offset) == [3, 6])
        #expect(entry.localPath == target.resolvingSymlinksInPath().path)
        #expect(!FileManager.default.fileExists(atPath: part.path))
        #expect(try Data(contentsOf: target.appendingPathComponent("weights")) == contents)
    }

    @Test func rejectsBadHashAndRecoversWithoutPublishingCorruptBytes() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = try SonookEngine(workspaceRoot: root)
        let target = root.appendingPathComponent("custom")
        let file = ModelRemoteFile(relativePath: "weights", byteSize: Int64(contents.count), expectedSHA256: digest(contents))
        let fake = FakeModelDownloadTransport([("weights", Data(repeating: 0, count: contents.count))], manifest: [file])
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let final = target.appendingPathComponent("weights")
        try Data([4]).write(to: final)
        do {
            _ = try await engine.downloadRecommendedModel(descriptor, destinationDirectory: target, transport: fake)
            Issue.record("Accepted corrupt weights")
        } catch EngineSDKError.invalidInput(let message) { #expect(message.contains("SHA-256") && message.contains("weights")) }
        #expect(try await engine.listModels().isEmpty)
        #expect(try Data(contentsOf: final) == Data([4]))
        let part = final.appendingPathExtension("sonookpart")
        #expect(!FileManager.default.fileExists(atPath: part.path))
        // A fully received partial (interruption before rename) only needs verification.
        try contents.write(to: part)
        _ = try await engine.downloadRecommendedModel(descriptor, destinationDirectory: target, transport: fake)
        #expect(await fake.requests.count == 1)
        #expect(try Data(contentsOf: final) == contents)
    }

    @Test func concurrentDownloadsCannotWriteTheSamePartial() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try SonookEngine(workspaceRoot: root)
        let second = try SonookEngine(workspaceRoot: root)
        let entered = AsyncStream<Bool>.makeStream()
        let proceed = AsyncStream<Void>.makeStream()
        let fake = FakeModelDownloadTransport([("weights", contents)]) {
            entered.continuation.yield(true)
            for await _ in proceed.stream { break }
        }
        let active = Task {
            defer { entered.continuation.finish() }
            return try await first.downloadRecommendedModel(descriptor, transport: fake)
        }
        var notifications = entered.stream.makeAsyncIterator()
        defer { proceed.continuation.finish() }
        try #require(await notifications.next() == true)
        let competing = FakeModelDownloadTransport([("weights", contents)])
        await #expect(throws: EngineSDKError.self) { try await second.downloadRecommendedModel(descriptor, transport: competing) }
        #expect(await competing.requests.isEmpty)
        proceed.continuation.finish()
        let result = try await active.value
        #expect(try await second.listModels() == [result])
    }

    @Test func incompleteResponseCanResumeFromItsActualSize() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = try SonookEngine(workspaceRoot: root)
        let file = ModelRemoteFile(relativePath: "weights", byteSize: Int64(contents.count), expectedSHA256: digest(contents))
        let short = FakeModelDownloadTransport([("weights", contents.prefix(4))], manifest: [file])
        await #expect(throws: EngineSDKError.self) { try await engine.downloadRecommendedModel(descriptor, transport: short) }
        #expect(try await engine.listModels().isEmpty)
        let retry = FakeModelDownloadTransport([("weights", contents)])
        _ = try await engine.downloadRecommendedModel(descriptor, transport: retry)
        #expect(await retry.requests.map(\.offset) == [4])
    }

    @Test func unknownLengthStillRequiresTheExpectedDigest() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = try SonookEngine(workspaceRoot: root)
        let file = ModelRemoteFile(relativePath: "weights", byteSize: 0, expectedSHA256: digest(contents))
        let fake = FakeModelDownloadTransport([("weights", contents)], manifest: [file])
        let events = OSAllocatedUnfairLock(initialState: [ModelDownloadProgress]())
        let entry = try await engine.downloadRecommendedModel(descriptor, transport: fake) { p in events.withLock { $0.append(p) } }
        let progress = events.withLock { $0 }
        #expect(progress.map(\.downloadedBytes) == progress.map(\.downloadedBytes).sorted())
        #expect(progress.last?.totalBytes == Int64(contents.count))
        #expect(try Data(contentsOf: URL(fileURLWithPath: entry.localPath).appendingPathComponent("weights")) == contents)
    }

    @Test(arguments: ["../escape.bin", "/absolute", "", "bad\0name", "sub/../../outside", "./name",
                      "first.sonookpart", "FIRST", "first/nested"])
    func validatesEntireManifestBeforeCreatingTheDestination(_ unsafe: String) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = try SonookEngine(workspaceRoot: root)
        let target = root.appendingPathComponent("target")
        let fake = FakeModelDownloadTransport([], manifest: [
            .init(relativePath: "first", byteSize: 1), .init(relativePath: unsafe, byteSize: 1)
        ])
        await #expect(throws: EngineSDKError.self) {
            try await engine.downloadRecommendedModel(descriptor, destinationDirectory: target, transport: fake)
        }
        #expect(!FileManager.default.fileExists(atPath: target.path))
        #expect(await fake.requests.isEmpty)
        #expect(try await engine.listModels().isEmpty)
    }

    @Test(arguments: ["weights", "nested", "weights.sonookpart"])
    func rejectsExistingLinksBeforeWriting(_ link: String) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = try SonookEngine(workspaceRoot: root)
        let target = root.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: target.appendingPathComponent(link), withDestinationURL: root)
        let fake = FakeModelDownloadTransport([("weights", contents), ("nested/file", contents)])
        await #expect(throws: EngineSDKError.self) {
            try await engine.downloadRecommendedModel(descriptor, destinationDirectory: target, transport: fake)
        }
        #expect(await fake.requests.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("file").path))
    }
}
