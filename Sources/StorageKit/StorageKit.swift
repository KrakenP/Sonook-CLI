import AudioCore
import Foundation

public enum StorageKitInfo: Sendable {
    public static let schemaVersion = 5
}

public actor SQLiteWorkspaceStore: WorkspaceStoreProtocol {
    public nonisolated let rootDirectory: URL
    let db: SQLiteDatabase

    public init(rootDirectory: URL) throws {
        self.rootDirectory = rootDirectory
        try FileManager.default.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
        for name in [SonookWorkspaceLayout.outputsFolderName, SonookWorkspaceLayout.assetsFolderName, SonookWorkspaceLayout.tempFolderName] {
            try Self.ensureDirectory(rootDirectory.appendingPathComponent(name))
        }
        db = try SQLiteDatabase(file: rootDirectory.appendingPathComponent("sonook.sqlite"))
    }

    public func saveProject(_ project: ProjectRecord) async throws {
        try db.transaction {
            try db.execute("""
                INSERT INTO projects(project_id, document) VALUES (?,?)
                ON CONFLICT(project_id) DO UPDATE SET document=excluded.document
                """, [project.projectID, try encodedDocument(project)])
        }
    }

    public func project(id: String) async throws -> ProjectRecord? {
        try readProject(id: id)
    }

    private func readProject(id: String) throws -> ProjectRecord? {
        try db.query("SELECT document FROM projects WHERE project_id=?", [id]) { try $0.document(ProjectRecord.self) }.first
    }

    public func deleteProject(projectID: String) async throws -> ProjectRecord {
        try deleteProject(projectID: projectID, preparing: { _ in () }).project
    }

    /// Prepare the output cleanup against the same project revision and job state that will be deleted.
    package func deleteProject<T: Sendable>(projectID: String, preparing: @Sendable (ProjectRecord) throws -> T)
        throws -> (project: ProjectRecord, preparation: T) {
        try db.transaction {
            guard let project = try readProject(id: projectID) else { throw WorkflowStoreError.notFound(projectID) }
            let running = try db.query("SELECT 1 FROM jobs WHERE project_id=? AND status=? LIMIT 1",
                                       [projectID, JobStatus.running.rawValue]) { $0.integer(0) }
            guard running.isEmpty else {
                throw WorkflowStoreError.invalidStateTransition("Project has an active running job; cancel it before deleting.")
            }
            let preparation = try preparing(project)
            for table in ["job_edges", "job_nodes"] {
                try db.execute("DELETE FROM \(table) WHERE job_id IN (SELECT job_id FROM jobs WHERE project_id=?)", [projectID])
            }
            for table in ["jobs", "segment_approvals", "chapters", "source_documents", "chapter_memories",
                          "scripts", "voice_catalogs", "assets", "soundscape_plans", "knowledge_chunks_fts",
                          "knowledge_chunks", "knowledge_sources", "podcast_plans", "published_releases",
                          "playback_events", "playback_cursors", "interactions", "projects"] {
                try db.execute("DELETE FROM \(table) WHERE project_id=?", [projectID])
            }
            return (project, preparation)
        }
    }

    public func listProjects() async throws -> [ProjectRecord] {
        try db.query("SELECT document FROM projects ORDER BY project_id") { try $0.document(ProjectRecord.self) }
    }

    package func projectCount() throws -> Int {
        try db.query("SELECT COUNT(*) FROM projects") { $0.integer(0) }.first ?? 0
    }

    public func upsertModel(_ entry: ModelRegistryEntry) async throws {
        try db.transaction { try writeModel(entry) }
    }

    private func writeModel(_ entry: ModelRegistryEntry) throws {
        try db.execute("""
            INSERT INTO models(model_id, kind, document) VALUES (?,?,?)
            ON CONFLICT(model_id) DO UPDATE SET kind=excluded.kind, document=excluded.document
            """, [entry.modelID, entry.kind.rawValue, try encodedDocument(entry)])
    }

    private func readModel(_ id: String) throws -> ModelRegistryEntry? {
        try db.query("SELECT document FROM models WHERE model_id=?", [id]) { try $0.document(ModelRegistryEntry.self) }.first
    }

    public func model(id: String) async throws -> ModelRegistryEntry? { try readModel(id) }

    public func removeModel(id: String) async throws -> Bool {
        try db.execute("DELETE FROM models WHERE model_id=?", [id]) != 0
    }

    public func listModels(kind: ModelKind?) async throws -> [ModelRegistryEntry] {
        try db.query("SELECT document FROM models WHERE (?1 IS NULL OR kind=?1) ORDER BY model_id", [kind?.rawValue]) {
            try $0.document(ModelRegistryEntry.self)
        }
    }

    public func updateMeasuredPeakBytes(modelID: String, peakBytes: UInt64) async throws {
        try db.transaction {
            guard var entry = try readModel(modelID) else { throw WorkflowStoreError.notFound(modelID) }
            entry.measuredPeakBytes = peakBytes
            try writeModel(entry)
        }
    }

    public func saveCatalog(_ catalog: CharacterVoiceCatalog) async throws {
        try db.transaction {
            try db.execute("""
                INSERT INTO voice_catalogs(project_id, document) VALUES (?,?)
                ON CONFLICT(project_id) DO UPDATE SET document=excluded.document
                """, [catalog.projectID, try encodedDocument(catalog)])
        }
    }

    public func loadCatalog(projectID: String) async throws -> CharacterVoiceCatalog? {
        try db.query("SELECT document FROM voice_catalogs WHERE project_id=?", [projectID]) {
            try $0.document(CharacterVoiceCatalog.self)
        }.first
    }

    /// Returns the conflicting revision if another editor committed first.
    package func saveCatalog(_ catalog: CharacterVoiceCatalog, replacingRevision expected: Int) throws -> Int? {
        try db.transaction {
            guard let revision = try db.query(
                "SELECT json_extract(document, '$.revision') FROM voice_catalogs WHERE project_id=?", [catalog.projectID],
                { $0.integer(0) }
            ).first else { throw WorkflowStoreError.notFound(catalog.projectID) }
            guard revision == expected else { return revision }
            if catalog.revision != expected {
                try db.execute("UPDATE voice_catalogs SET document=? WHERE project_id=?",
                               [try encodedDocument(catalog), catalog.projectID])
            }
            return nil
        }
    }

    public func saveScript(_ script: ScriptDocument, projectID: String) async throws {
        try db.transaction { try writeScript(script, projectID: projectID) }
    }

    private func writeScript(_ script: ScriptDocument, projectID: String) throws {
        try db.execute("""
            INSERT INTO scripts(project_id, chapter_id, document) VALUES (?,?,?)
            ON CONFLICT(project_id, chapter_id) DO UPDATE SET document=excluded.document
            """, [projectID, script.chapterID, try encodedDocument(script)])
    }

    public func replaceSegment(_ original: ScriptSegment, with replacement: ScriptSegment, projectID: String) async throws {
        try db.transaction {
            guard var script = try readScript(projectID: projectID, chapterID: original.chapterID) else {
                throw WorkflowStoreError.notFound(original.chapterID)
            }
            try script.replaceSegment(original, with: replacement)
            try writeScript(script, projectID: projectID)
        }
    }

    public func loadScript(projectID: String, chapterID: String) async throws -> ScriptDocument? {
        try readScript(projectID: projectID, chapterID: chapterID)
    }

    private func readScript(projectID: String, chapterID: String) throws -> ScriptDocument? {
        try db.query("SELECT document FROM scripts WHERE project_id=? AND chapter_id=?", [projectID, chapterID]) {
            try $0.document(ScriptDocument.self)
        }.first
    }

    public func listScripts(projectID: String) async throws -> [ScriptDocument] {
        try db.query("SELECT document FROM scripts WHERE project_id=? ORDER BY chapter_id", [projectID]) {
            try $0.document(ScriptDocument.self)
        }
    }

    public func locateSegment(projectID: String, segmentID: String) async throws -> LocatedSegment? {
        for script in try await listScripts(projectID: projectID) {
            if let seg = script.segments.first(where: { $0.segmentID == segmentID }) {
                return LocatedSegment(chapterID: script.chapterID, segment: seg)
            }
        }
        return nil
    }

}
