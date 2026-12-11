import AudioCore
import Foundation

/// Uses oMLX's installed Qwen4 kernels in a private process. No server or network endpoint is involved.
actor Qwen4TextProvider: LLMProvider {
    static let identifier = "omlx-qwen4-text"
    let entry: ModelRegistryEntry
    let directory: URL
    nonisolated let capabilities = LLMCapabilities(parameters: [
        "system_prompt": .anyValue, "max_tokens": .anyValue, "temperature": .anyValue,
        "top_p": .anyValue, "seed": .anyValue, "repetition_penalty": .anyValue,
        "enable_thinking": .oneOf(["false"])
    ])

    private var process: Process?
    private var writer: FileHandle?
    private var reader: FileHandle?

    init(entry: ModelRegistryEntry, directory: URL) {
        self.entry = entry
        self.directory = directory
    }

    var isLoaded: Bool { process?.isRunning == true }

    func load() async throws {
        if isLoaded { return }
        try Task.checkCancellation()
        let python = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".omlx/bin/omlx-cluster-python")
        guard FileManager.default.isExecutableFile(atPath: python.path),
              let worker = Bundle.module.url(forResource: "qwen4_text", withExtension: "py") else {
            throw ProviderCapabilityError.invalidInput("Qwen4 需要本机已安装的 oMLX Python 运行环境。")
        }
        let child = Process()
        let input = Pipe()
        let output = Pipe()
        child.executableURL = python
        child.arguments = ["-I", worker.path, directory.path]
        child.standardInput = input
        child.standardOutput = output
        child.standardError = FileHandle.nullDevice
        try child.run()
        try input.fileHandleForReading.close()
        try output.fileHandleForWriting.close()
        self.process = child
        self.writer = input.fileHandleForWriting
        self.reader = output.fileHandleForReading
        do {
            guard try await reply().ready == true else {
                throw ProviderCapabilityError.invalidInput("Qwen4 未能加载，请检查权重和 oMLX 版本。")
            }
        } catch {
            await unload()
            throw error
        }
    }

    func unload() async {
        try? writer?.close()
        if let process, process.isRunning {
            process.terminate()
            process.waitUntilExit()
        }
        try? reader?.close()
        reader = nil
        writer = nil
        process = nil
    }

    private struct Reply: Decodable {
        let ready: Bool?
        let text: String?
        let promptTokens: Int?
        let outputTokens: Int?
        let error: String?
    }

    private func reply() async throws -> Reply {
        guard let reader, let process else { throw ProviderCapabilityError.modelNotLoaded }
        return try await withTaskCancellationHandler {
            var data = Data()
            while data.last != 10 {
                let chunk = reader.availableData
                guard !chunk.isEmpty else {
                    try Task.checkCancellation()
                    throw ProviderCapabilityError.invalidInput("本机 Qwen4 进程已退出，请检查可用内存和 oMLX 运行环境。")
                }
                data.append(chunk)
            }
            let reply = try JSONDecoder().decode(Reply.self, from: data)
            if let issue = reply.error { throw ProviderCapabilityError.invalidInput("Qwen4 本地推理失败（\(issue)）") }
            return reply
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
    }

    func generateAccepted(prompt: String, parameters: AcceptedParameters) async throws -> LLMResponse {
        guard isLoaded, let writer else { throw ProviderCapabilityError.modelNotLoaded }
        let start = Date()
        var input = try JSONSerialization.data(withJSONObject: ["prompt": prompt, "parameters": parameters.values])
        input.append(10)
        try writer.write(contentsOf: input)
        let response = try await reply()
        guard let text = response.text else { throw ProviderCapabilityError.invalidInput("Qwen4 未返回文本") }
        return LLMResponse(text: text, metrics: .init(providerID: Self.identifier, modelID: entry.modelID,
            modelRevision: entry.revision, inferenceDurationMs: Date().timeIntervalSince(start) * 1000,
            promptTokens: response.promptTokens, outputTokens: response.outputTokens))
    }
}
