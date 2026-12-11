import AudioCore
import EngineSDK
import Foundation
import os

/// Validate maintenance command options before performing a deletion or starting a download.
struct MaintenanceArguments {
    let id: String
    var flags: Set<String> = []
    var values: [String: String] = [:]

    init(_ args: [String], flags allowedFlags: Set<String> = [], options: Set<String> = []) throws {
        var positional: String?
        var iterator = args.makeIterator()
        while let arg = iterator.next() {
            if allowedFlags.contains(arg) || arg == "--json" {
                flags.insert(arg)
            } else if options.contains(arg) || arg == "--workspace" {
                guard let value = iterator.next(), !value.isEmpty, !value.hasPrefix("-"), values[arg] == nil else {
                    throw EngineSDKError.invalidInput("Expected one value for \(arg).")
                }
                values[arg] = value
            } else {
                guard !arg.hasPrefix("-"), !arg.isEmpty, positional == nil else {
                    throw EngineSDKError.invalidInput("Unexpected argument: \(arg)")
                }
                positional = arg
            }
        }
        guard let positional else { throw EngineSDKError.invalidInput("Missing project or model ID.") }
        id = positional
    }
}

extension SonookCLI {
    static func downloadModel(_ raw: [String], engine: SonookEngine, jsonMode: Bool) async throws {
        let args = try MaintenanceArguments(raw, options: ["--source", "--out"])
        guard let model = RecommendedModelCatalog.defaultModels.first(where: { $0.id == args.id || $0.defaultModelID == args.id }) else {
            throw EngineSDKError.invalidInput("Unknown recommended model: \(args.id). Use one of \(RecommendedModelCatalog.defaultModels.map(\.id).joined(separator: ", ")), or a recommended model ID.")
        }
        guard let source = ModelDownloadSource(rawValue: args.values["--source"] ?? ModelDownloadSource.modelScope.rawValue) else {
            throw EngineSDKError.invalidInput("Expected --source modelscope or huggingface.")
        }
        let directory = args.values["--out"].map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true) }
        let lastUpdate = OSAllocatedUnfairLock(initialState: -Double.infinity)
        let entry = try await engine.downloadRecommendedModel(model, source: source, destinationDirectory: directory) { p in
            let now = ProcessInfo.processInfo.systemUptime
            let render = lastUpdate.withLock { previous in
                guard p.phase != .downloading || now - previous >= 0.5 else { return false }
                previous = now
                return true
            }
            if render {
                let file = (p.currentFileName ?? "").components(separatedBy: .controlCharacters).joined(separator: " ")
                stderrWrite("\(p.source.displayName) \(p.phase.rawValue) \(p.completedFiles)/\(p.totalFiles) files, \(p.downloadedBytes)/\(p.totalBytes) bytes \(file)\n")
            }
        }
        if jsonMode { try printJSON(entry) }
        else { print("Registered \(entry.modelID) at \(entry.localPath).") }
    }
}
