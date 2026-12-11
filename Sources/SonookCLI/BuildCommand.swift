import AudioCore
import EngineSDK
import Foundation

extension SonookCLI {
    static func runBuild(args: [String], jsonMode: Bool) async throws {
        try await build(args: args, jsonMode: jsonMode, useSidecar: false)
    }

    static func runQuickBuild(args: [String], jsonMode: Bool) async throws {
        try await build(args: args, jsonMode: jsonMode, useSidecar: true)
    }

    private static func build(args: [String], jsonMode: Bool, useSidecar: Bool) async throws {
        let opts = try AudioCommandOptions(args[...], options: [
            "--name", "--chapters", "--format", "--out", "--sound-library", "--sfx-helper",
            "--sfx-license", "--seed", "--max-repair-rounds",
            "--narrator-ref-audio", "--narrator-ref-text"
        ], switches: [
            "--soundscape", "--publish", "--single-file", "--merge-volume", "--strict-review"
        ], pathCount: 1)
        guard let format = ExportFormat(rawValue: opts.values["--format"]?.lowercased() ?? "m4a") else {
            throw EngineSDKError.invalidInput("--format requires m4a, m4b or wav")
        }
        guard let rounds = Int(opts.values["--max-repair-rounds"] ?? "2"), rounds >= 0 else {
            throw EngineSDKError.invalidInput("--max-repair-rounds requires a nonnegative integer")
        }
        let singleFile = opts.flags.contains("--single-file")
        let mergeVolume = opts.flags.contains("--merge-volume")
        guard !(singleFile && mergeVolume) else {
            throw EngineSDKError.invalidInput("--single-file and --merge-volume cannot be combined")
        }
        let exportMode: BuildExportMode
        let workspaceFile = !useSidecar && opts.values["--out"].flatMap {
            ExportFormat(rawValue: URL(fileURLWithPath: $0).pathExtension.lowercased())
        } != nil
        if singleFile || (workspaceFile && !mergeVolume) {
            exportMode = .singleFile
        } else if mergeVolume {
            exportMode = .mergeVolume
        } else {
            exportMode = .perChapter
        }
        let strictReview = opts.flags.contains("--strict-review") || (!useSidecar && !opts.flags.contains("--merge-volume"))
        let seed = try opts.seed
        func file(_ path: String) -> URL { URL(fileURLWithPath: (path as NSString).expandingTildeInPath) }
        let source = file(opts.paths[0])
        let name = opts.values["--name"] ?? SonookWorkspaceLayout.defaultProjectTitle(forSourceFile: source)
        let explicitOut = opts.values["--out"].map(file)
        let defaultSidecar = useSidecar ? SonookWorkspaceLayout.sidecarOutputDirectory(forSourceFile: source, title: name) : nil
        let displayOutputDir: URL? = (exportMode == .singleFile) ? defaultSidecar : (explicitOut ?? defaultSidecar)
        let renderer = BuildProgressRenderer(title: name, source: source, outputDirectory: displayOutputDir, jsonMode: jsonMode)
        defer { renderer.finishLine() }
        let engine = try SonookEngine(workspaceRoot: resolveWorkspaceURL(from: args))
        let buildOptions = AudiobookBuildOptions(
            chapterSpec: opts.values["--chapters"],
            format: format,
            exportMode: exportMode,
            resumeExistingProject: true,
            strictReview: strictReview,
            soundscapeEnabled: opts.flags.contains("--soundscape"),
            soundLibraryDirectory: opts.values["--sound-library"].map(file),
            sfxHelperExecutable: opts.values["--sfx-helper"].map(file),
            sfxLicenseTag: opts.values["--sfx-license"],
            publishPack: opts.flags.contains("--publish"),
            outputURL: explicitOut,
            seed: seed,
            maxRepairRounds: rounds,
            sidecarOutputDirectory: defaultSidecar,
            narratorReferenceAudioURL: opts.values["--narrator-ref-audio"].map(file),
            narratorReferenceText: opts.values["--narrator-ref-text"]
        )
        let report = try await engine.buildAudiobook(
            sourceFileURL: source,
            projectName: name,
            options: buildOptions,
            onEvent: renderer.render
        )
        renderer.finishLine()
        if jsonMode {
            try printJSON(report)
        } else if let exported = report.export {
            let allExports = report.exports ?? [exported]
            if let directory = report.outputDirectory {
                if report.resumedExistingProject == true {
                    print("续跑工程  \(report.projectID)")
                }
                print("输出目录  \(directory)")
                if allExports.count == 1 {
                    print("有声书    \(exported.outputPath)")
                } else {
                    print("有声书    共导出 \(allExports.count) 个音频文件")
                    for item in allExports.prefix(10) {
                        print("  - \(item.outputPath)")
                    }
                    if allExports.count > 10 {
                        print("  ... 其余 \(allExports.count - 10) 个文件见输出目录")
                    }
                }
                if let cards = report.charactersPath { print("角色声卡  \(cards)") }
                if let verify = report.verifyReportPath { print("质检报告  \(verify)") }
                if let pack = report.publication { print("发行包    \(pack.outputPath)") }
                if let soft = report.softReviewSegmentIDs, !soft.isEmpty {
                    print("抽检提示  有 \(soft.count) 个轻微 ASR 差异/归属待抽检片段已记入 verify-report.json（如需严格拦截请加 --strict-review）")
                }
                print("总用时    \(renderer.elapsed)")
            } else {
                if allExports.count == 1 {
                    print("Exported \(report.projectID) to \(exported.outputPath)")
                } else {
                    print("Exported \(report.projectID): \(allExports.count) audio files")
                    for item in allExports { print("  \(item.outputPath)") }
                }
                if let pack = report.publication { print("Published \(pack.outputPath)") }
            }
        }
        if !jsonMode && report.status != .completed {
            if useSidecar {
                let reason = report.status == .needsReview ? "有声书存在阻断项待处理" : "构建已停止"
                stderrWrite("\(reason)（\(report.status.rawValue)）  \(report.projectID) / \(report.jobID)\n")
            } else {
                stderrWrite("Build stopped for \(report.projectID) (job \(report.jobID), \(report.status.rawValue)).\n")
            }
            if !report.blockingSegmentIDs.isEmpty {
                let label = useSidecar ? "阻断片段  " : "Blocking segments: "
                stderrWrite(label + report.blockingSegmentIDs.joined(separator: ", ") + "\n")
            }
            if let verify = report.verifyReportPath { stderrWrite("质检报告  \(verify)\n") }
            if useSidecar, !report.guidance.isEmpty { stderrWrite("处理命令\n") }
            for command in report.guidance { stderrWrite("  \(command)\n") }
        }
        if report.status != .completed { exit(report.status == .needsReview ? 3 : 1) }
    }
}
