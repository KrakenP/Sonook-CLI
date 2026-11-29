import AudioCore
import CryptoKit
import Darwin
import Foundation
import os
import StorageKit

extension SonookEngine {
    public func downloadRecommendedModel(
        _ descriptor: RecommendedModelDescriptor, source: ModelDownloadSource = .modelScope, destinationDirectory: URL? = nil,
        transport: (any ModelDownloadTransport)? = nil, onProgress: (@Sendable (ModelDownloadProgress) -> Void)? = nil
    ) async throws -> ModelRegistryEntry {
        try await ModelDownloader(engine: self).downloadRecommendedModel(descriptor, source: source,
            destinationDirectory: destinationDirectory, transport: transport, onProgress: onProgress)
    }
}

public struct ModelDownloader: Sendable {
    private let engine: SonookEngine

    public init(engine: SonookEngine) { self.engine = engine }

    public func downloadRecommendedModel(
        _ descriptor: RecommendedModelDescriptor, source: ModelDownloadSource = .modelScope, destinationDirectory: URL? = nil,
        transport: (any ModelDownloadTransport)? = nil, onProgress: (@Sendable (ModelDownloadProgress) -> Void)? = nil
    ) async throws -> ModelRegistryEntry {
        try Task.checkCancellation()
        let transport = transport ?? URLSessionModelDownloadTransport()
        let repo = descriptor.repoID(for: source)
        let start = ProcessInfo.processInfo.systemUptime
        @Sendable func report(_ phase: ModelDownloadPhase, _ name: String?, _ count: Int, _ total: Int,
                              _ bytes: Int64, _ size: Int64, transferred: Int64 = 0) {
            guard let onProgress else { return }
            let elapsed = max(ProcessInfo.processInfo.systemUptime - start, 0.001)
            onProgress(.init(modelID: descriptor.defaultModelID, source: source, phase: phase, currentFileName: name,
                             completedFiles: count, totalFiles: total, downloadedBytes: bytes, totalBytes: size,
                             bytesPerSecond: Double(transferred) / elapsed))
        }
        report(.fetchingManifest, nil, 0, 0, 0, 0)
        let files: [ModelRemoteFile]
        do {
            files = try await transport.fetchManifest(repoID: repo, source: source)
        } catch {
            try Task.checkCancellation()
            throw error
        }
        let models = SonookWorkspaceLayout.modelsDirectory(workspaceRoot: engine.workspaceRoot)
        if destinationDirectory == nil { try Self.checkDirectory(models) }
        let target = destinationDirectory ?? SonookWorkspaceLayout.modelDirectory(workspaceRoot: engine.workspaceRoot,
                                                                                  modelID: descriptor.defaultModelID)
        guard target.isFileURL else { throw EngineSDKError.invalidInput("Expected a local model directory.") }
        try Self.checkDirectory(target)
        var totalBytes = try Self.validate(files, in: target)
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        // A CLI and an SDK process must never write or verify the same partial file concurrently.
        let fd = open(target.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            throw EngineSDKError.invalidInput("The model destination is in use.")
        }

        var completedBytes: Int64 = 0
        var transferred: Int64 = 0
        for (index, file) in files.enumerated() {
            try Task.checkCancellation()
            let final = target.appendingPathComponent(file.relativePath)
            let part = final.appendingPathExtension("sonookpart")
            try Self.checkParents(of: file, in: target)
            try FileManager.default.createDirectory(at: final.deletingLastPathComponent(), withIntermediateDirectories: true)
            let parent = open(final.deletingLastPathComponent().path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard parent >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            defer { close(parent) }
            if try Self.fileSize(at: final) == file.byteSize, try Self.hashMatches(final, file, in: parent) {
                completedBytes += file.byteSize
                report(.verifying, file.relativePath, index + 1, files.count, completedBytes, totalBytes, transferred: transferred)
                continue
            }
            let partialSize = try Self.fileSize(at: part, writable: true)
            if partialSize != file.byteSize || file.byteSize == 0 {
                let offset = partialSize.flatMap { $0 < file.byteSize ? $0 : nil } ?? 0
                let base = completedBytes + offset
                let previousTransfers = transferred
                let knownTotal = totalBytes
                // A zero manifest size can also denote an unknown length. Its contribution
                // becomes known as chunks arrive.
                let limit = file.byteSize > 0 ? file.byteSize - offset : Int64.max - knownTotal
                let incremental = OSAllocatedUnfairLock(initialState: Int64(0))
                report(.downloading, file.relativePath, index, files.count, base, totalBytes, transferred: transferred)
                do {
                    _ = try await transport.downloadFile(repoID: repo, source: source, file: file,
                        destinationPartURL: part, existingBytes: offset) { delta in
                            incremental.withLock { count in
                                count += min(max(0, delta), limit - count)
                                let total = file.byteSize > 0 ? knownTotal : knownTotal + count
                                report(.downloading, file.relativePath, index, files.count, base + count, total,
                                       transferred: previousTransfers + count)
                            }
                        }
                } catch {
                    try Task.checkCancellation()
                    throw error
                }
                transferred += incremental.withLock { $0 }
            }
            try Task.checkCancellation()
            try Self.checkDirectory(target)
            try Self.checkParents(of: file, in: target)
            guard let actualSize = try Self.fileSize(at: part, writable: true),
                  file.byteSize == 0 || actualSize == file.byteSize else {
                throw EngineSDKError.invalidInput("Downloaded size differs from manifest for \(file.relativePath).")
            }
            if file.byteSize == 0 {
                let sum = totalBytes.addingReportingOverflow(actualSize)
                guard !sum.overflow else { throw EngineSDKError.invalidInput("Model exceeds the supported size.") }
                totalBytes = sum.partialValue
            }
            report(.verifying, file.relativePath, index, files.count, completedBytes + actualSize, totalBytes, transferred: transferred)
            guard try Self.hashMatches(part, file, in: parent) else {
                guard unlinkat(parent, part.lastPathComponent, 0) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                throw EngineSDKError.invalidInput("SHA-256 mismatch for \(file.relativePath).")
            }
            try Task.checkCancellation()
            // Same-directory rename atomically replaces a damaged final file after verification.
            guard renameat(parent, part.lastPathComponent, parent, final.lastPathComponent) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            completedBytes += actualSize
        }
        report(.registering, nil, files.count, files.count, completedBytes, totalBytes, transferred: transferred)
        try Task.checkCancellation()
        let entry = try await engine.registerModel(modelID: descriptor.defaultModelID, kind: descriptor.kind,
            providerID: descriptor.providerID, localPath: target.path, revision: source.rawValue, license: descriptor.license,
            quantization: descriptor.quantization, estimatedPeakMiB: descriptor.estimatedPeakMiB)
        report(.completed, nil, files.count, files.count, completedBytes, totalBytes, transferred: transferred)
        return entry
    }

    private static func validate(_ files: [ModelRemoteFile], in target: URL) throws -> Int64 {
        guard !files.isEmpty else { throw EngineSDKError.invalidInput("Empty model manifest.") }
        var paths = Set<String>()
        var directories = Set<String>()
        var total: Int64 = 0
        for file in files {
            let parts = try ModelRepositoryPath.components(file.relativePath)
            let key = file.relativePath.lowercased()
            guard !parts.contains(where: { $0.lowercased().hasSuffix(".sonookpart") || $0.lowercased().hasPrefix(".git")
                                           || $0 == "..namedfork" }),
                  paths.insert(key).inserted, !directories.contains(key) else {
                throw EngineSDKError.invalidInput("Conflicting or reserved model file path: \(file.relativePath)")
            }
            var parent = ""
            for component in parts.dropLast() {
                parent += (parent.isEmpty ? "" : "/") + component.lowercased()
                guard !paths.contains(parent) else { throw EngineSDKError.invalidInput("Manifest file used as a directory.") }
                directories.insert(parent)
            }
            let size = total.addingReportingOverflow(file.byteSize)
            guard file.byteSize >= 0, !size.overflow,
                  file.expectedSHA256.map(ModelRepositoryPath.isSHA256) != false else {
                throw EngineSDKError.invalidInput("Invalid manifest metadata for \(file.relativePath).")
            }
            total = size.partialValue
            try checkParents(of: file, in: target)
            let final = target.appendingPathComponent(file.relativePath)
            _ = try fileSize(at: final)
            _ = try fileSize(at: final.appendingPathExtension("sonookpart"), writable: true)
        }
        return total
    }

    private static func checkDirectory(_ url: URL) throws {
        if let info = try WorkspaceFileSystem.info(at: url), info.st_mode & S_IFMT != S_IFDIR {
            throw EngineSDKError.invalidInput("Model path contains a symlink or a non-directory.")
        }
    }

    private static func checkParents(of file: ModelRemoteFile, in target: URL) throws {
        var parent = target
        for component in file.relativePath.split(separator: "/").dropLast() {
            parent.appendPathComponent(String(component), isDirectory: true)
            try checkDirectory(parent)
        }
    }

    private static func fileSize(at url: URL, writable: Bool = false) throws -> Int64? {
        guard let info = try WorkspaceFileSystem.info(at: url) else { return nil }
        guard info.st_mode & S_IFMT == S_IFREG, !writable || info.st_nlink == 1 else {
            throw EngineSDKError.invalidInput("Unsafe model file: \(url.lastPathComponent)")
        }
        return info.st_size
    }

    private static func hashMatches(_ url: URL, _ file: ModelRemoteFile, in directory: Int32) throws -> Bool {
        guard let expected = file.expectedSHA256 else { return true }
        let fd = openat(directory, url.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var hash = SHA256()
        while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            hash.update(data: chunk)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined() == expected.lowercased()
    }
}
