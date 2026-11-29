import AudioCore
import EngineSDK
import Foundation
@testable import StorageKit
import Testing

@Suite struct WorkspaceMaintenanceTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)

    private struct Fixture {
        let id: String
        let job: JobSnapshot
        let book: BookImportReport
        let output: URL
    }
    private func makeProject(_ title: String, engine: SonookEngine, db: SQLiteDatabase, manuscript: URL) async throws -> Fixture {
        let id = try await engine.createProject(name: title).projectID
        let book = try await engine.importBook(projectID: id, fileURL: manuscript)
        let chapter = try #require(book.chapters.first)
        try await engine.store.saveScript(.init(chapterID: chapter.chapterID, sourceDocumentRevision: chapter.sourceDocumentRevision,
                                                scriptRevision: 1, segments: []), projectID: id)
        try await engine.store.saveCatalog(.init(projectID: id))
        let job = try await engine.submitFakeDemoJob(projectID: id, config: .init(segmentCount: 1, stepDelayMs: 0))
        _ = try await engine.runJob(jobID: job.job.jobID)
        _ = try await engine.store.commitBytes(Data(title.utf8), projectID: id, kind: .qualityReport, fileExtension: "txt",
                                               sampleRate: nil, frameCount: nil, provenance: .init())
        let output = try await engine.projectOutputDirectory(projectID: id)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try Data(title.utf8).write(to: output.appendingPathComponent("chapter.wav"))
        // Populate the project-scoped editorial, knowledge, FTS and sync tables too.
        for sql in [
            "INSERT INTO segment_approvals VALUES (?1,'c','s','a','{}')",
            "INSERT INTO chapter_memories VALUES (?1,'c',1,'{}')",
            "INSERT INTO soundscape_plans VALUES (?1,'c','{}')",
            "INSERT INTO knowledge_sources VALUES (?1,'src','{}')",
            "INSERT INTO knowledge_chunks VALUES (?1,'src','chunk',1,'book','{}')",
            "INSERT INTO knowledge_chunks_fts VALUES ('chunk',?1,'src','book')",
            "INSERT INTO podcast_plans VALUES (?1,'ep','{}')",
            "INSERT INTO published_releases VALUES (?1,?1,1,'today','{}')",
            "INSERT INTO playback_events VALUES ('device',?1,?1,'today',1,'{}')",
            "INSERT INTO playback_cursors VALUES (?1,'today','{}')",
            "INSERT INTO interactions VALUES (?1,?1,'today','{}')"
        ] { try db.execute(sql, [id]) }
        return Fixture(id: id, job: job, book: book, output: output)
    }


    @Test func deleteRemovesEveryProjectRowAndOnlyUnreferencedBlobs() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = root.appendingPathComponent("workspace")
        let engine = try SonookEngine(workspaceRoot: workspace)
        let db = try SQLiteDatabase(file: workspace.appendingPathComponent("sonook.sqlite"))
        let manuscript = root.appendingPathComponent("manuscript.txt")
        let original = Data("第一章\n渡口的钟响了。".utf8)
        try original.write(to: manuscript)

        let a = try await makeProject("A", engine: engine, db: db, manuscript: manuscript)
        let b = try await makeProject("B", engine: engine, db: db, manuscript: manuscript)
        let sharedA = try await engine.store.resolveFileURL(for: a.book.sourceDocument.rawAssetID)
        let sharedB = try await engine.store.resolveFileURL(for: b.book.sourceDocument.rawAssetID)
        #expect(sharedA == sharedB)
        let tables = try db.query("""
            SELECT DISTINCT m.name FROM sqlite_master m JOIN pragma_table_info(m.name) col
            WHERE m.type='table' AND col.name='project_id' ORDER BY m.name
            """) { $0.text(0) }
        func rowCounts(_ fixture: Fixture) throws -> [Int] {
            try (tables + ["job_nodes", "job_edges"]).map { table in
                let jobTable = table == "job_nodes" || table == "job_edges"
                let key = jobTable ? "job_id" : "project_id"
                return try db.query("SELECT COUNT(*) FROM \(table) WHERE \(key)=?", [jobTable ? fixture.job.job.jobID : fixture.id]) {
                    $0.integer(0)
                }[0]
            }
        }
        let beforeA = try rowCounts(a)
        let beforeB = try rowCounts(b)
        #expect(beforeA.allSatisfy { $0 > 0 } && beforeB.allSatisfy { $0 > 0 })
        let bAssets = try await engine.store.listAssets(projectID: b.id, kind: nil)
        let aFiles = try await engine.store.listAssets(projectID: a.id, kind: nil)
        let sharedPaths = Set(bAssets.map(\.relativePath))
        let unshared = Dictionary(grouping: aFiles.filter { !sharedPaths.contains($0.relativePath) }, by: \.relativePath)
        let unowned = workspace.appendingPathComponent("assets/keep.txt")
        try original.write(to: unowned)
        let temp = workspace.appendingPathComponent(".tmp/unrelated")
        try original.write(to: temp)
        try FileManager.default.createSymbolicLink(at: a.output.appendingPathComponent("original"), withDestinationURL: manuscript)

        // Force a late SQL failure and verify that the whole delete, including FTS, rolls back.
        try db.execute("CREATE TRIGGER fail_delete BEFORE DELETE ON projects BEGIN SELECT RAISE(ABORT,'injected'); END")
        await #expect(throws: WorkflowStoreError.self) { try await engine.deleteProject(projectID: a.id) }
        #expect(try rowCounts(a) == beforeA)
        #expect(FileManager.default.fileExists(atPath: a.output.path))
        try db.execute("DROP TRIGGER fail_delete")

        let report = try await engine.deleteProject(projectID: a.id)
        #expect(report.projectID == a.id && report.projectName == "A" && report.deletedOutputDirectory)
        #expect(report.removedOrphanAssetFiles == unshared.count)
        #expect(report.reclaimedBytes == 1 + unshared.values.compactMap { $0.first?.byteSize }.reduce(0, +))
        #expect(try rowCounts(a).allSatisfy { $0 == 0 })
        #expect(try rowCounts(b) == beforeB)
        #expect(!FileManager.default.fileExists(atPath: a.output.path))
        #expect(try Data(contentsOf: unowned) == original)
        #expect(try Data(contentsOf: temp) == original)
        #expect(try Data(contentsOf: sharedB) == original)
        #expect(try Data(contentsOf: manuscript) == original)
        #expect(try Data(contentsOf: b.output.appendingPathComponent("chapter.wav")) == Data("B".utf8))
        #expect(try await engine.store.listAssets(projectID: b.id, kind: nil) == bAssets)
        let health = try await engine.doctor()
        #expect(health.projectCount == 1 && health.jobCount == 1)
        #expect(health.reconciliation.missingReferencedAssetIDs.isEmpty && health.reconciliation.corruptedAssetIDs.isEmpty)
        do {
            _ = try await engine.deleteProject(projectID: a.id)
            Issue.record("Deleted a missing project")
        } catch EngineSDKError.projectNotFound(let id) { #expect(id == a.id) }
        await #expect(throws: WorkflowStoreError.notFound(a.id)) { try await engine.store.deleteProject(projectID: a.id) }
    }

    @Test func deletionGuardsRunningJobsAndOutputLinks() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = try SonookEngine(workspaceRoot: root)
        let id = try await engine.createProject(name: "Active").projectID
        try await engine.store.createJob(.init(jobID: "busy", projectID: id, workflowKind: "fake", status: .running,
                                               createdAtISO8601: "today"), nodes: [], edges: [])
        do {
            _ = try await engine.deleteProject(projectID: id, deleteOutputs: false)
            Issue.record("Deleted a running project")
        } catch EngineSDKError.invalidInput(let message) {
            #expect(message == "Project has an active running job; cancel it before deleting.")
        }
        #expect(try await engine.store.jobSnapshot(jobID: "busy")?.job.status == .running)
        let second = try await engine.createProject(name: "Other")
        let out = try await engine.projectOutputDirectory(projectID: second.projectID)
        let external = root.appendingPathComponent("originals")
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: true)
        let original = external.appendingPathComponent("manuscript")
        try Data([42]).write(to: original)
        try FileManager.default.createSymbolicLink(at: out, withDestinationURL: external)
        await #expect(throws: EngineSDKError.self) { try await engine.deleteProject(projectID: second.projectID) }
        #expect(try await engine.store.project(id: second.projectID) == second)
        let kept = try await engine.deleteProject(projectID: second.projectID, deleteOutputs: false)
        #expect(!kept.deletedOutputDirectory && kept.reclaimedBytes == 0)
        #expect(FileManager.default.fileExists(atPath: out.path))
        #expect(try Data(contentsOf: original) == Data([42]))

        let third = try await engine.createProject(name: "Output root")
        let outputs = SonookWorkspaceLayout.outputsRoot(workspaceRoot: root)
        try FileManager.default.moveItem(at: outputs, to: root.appendingPathComponent("previous-outputs"))
        try FileManager.default.createSymbolicLink(at: outputs, withDestinationURL: external)
        await #expect(throws: EngineSDKError.self) { try await engine.deleteProject(projectID: third.projectID) }
        #expect(try await engine.store.project(id: third.projectID) == third)
        #expect(try Data(contentsOf: original) == Data([42]))
    }

    @Test func storageAndTempCleanupMeasureRegularFilesAndPreserveOtherDirectories() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = try SonookEngine(workspaceRoot: root)
        let project = try await engine.createProject(name: "Storage")
        let asset = try await engine.store.commitBytes(Data([1, 2, 3]), projectID: project.projectID, kind: .qualityReport,
            fileExtension: "bin", sampleRate: nil, frameCount: nil, provenance: .init())
        for (name, count) in [("outputs/file", 4), ("models/nested/model", 5), (".tmp/nested/partial", 6), (".tmp/.hidden", 7)] {
            let url = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 1, count: count).write(to: url)
        }
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent(".tmp/link"),
                                                  withDestinationURL: root.appendingPathComponent("models"))
        let summary = try await engine.storageSummary()
        let dbBytes = try ["sonook.sqlite", "sonook.sqlite-wal", "sonook.sqlite-shm"].reduce(Int64(0)) { total, name in
            let attrs = try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent(name).path)
            return try total + #require(attrs[.size] as? NSNumber).int64Value
        }
        #expect(summary.projectCount == 1 && summary.workspacePath == root.path && summary.databaseBytes == dbBytes && dbBytes > 0)
        #expect(summary.assetsBytes == 3 && summary.outputsBytes == 4 && summary.modelsBytes == 5 && summary.tempBytes == 13)
        #expect(summary.totalBytes == dbBytes + 25)
        let json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(summary)) as? [String: Any])
        #expect(json["total_bytes"] as? Int64 == summary.totalBytes && json["schema_version"] as? Int == 1)
        let cleaned = try await engine.cleanupTemporaryFiles()
        #expect(cleaned == TempCleanupReport(removedFiles: 3, reclaimedBytes: 13))
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent(".tmp").path).isEmpty)
        #expect(try await engine.cleanupTemporaryFiles().removedFiles == 0)
        #expect(try await engine.store.verifyAssetIntegrity(assetID: asset.assetID))
        let model = root.appendingPathComponent("models/nested")
        _ = try await engine.registerModel(modelID: "external", kind: .llm, providerID: "test", localPath: model.path, estimatedPeakMiB: 1)
        #expect(try await engine.unregisterModel(modelID: "external"))
        #expect(try await !engine.unregisterModel(modelID: "external"))
        #expect(try await engine.listModels().isEmpty)
        let after = try await engine.storageSummary()
        #expect(after.projectCount == 1 && after.tempBytes == 0 && after.modelsBytes == 5 && after.outputsBytes == 4)
        let temp = root.appendingPathComponent(".tmp")
        try FileManager.default.removeItem(at: temp)
        try FileManager.default.createSymbolicLink(at: temp, withDestinationURL: model)
        await #expect(throws: WorkflowStoreError.self) { try await engine.cleanupTemporaryFiles() }
        #expect(try Data(contentsOf: model.appendingPathComponent("model")).count == 5)
    }
}
