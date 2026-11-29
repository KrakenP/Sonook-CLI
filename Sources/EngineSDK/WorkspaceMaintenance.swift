import AudioCore
import Darwin
import Foundation
import StorageKit

extension SonookEngine {
    public func deleteProject(projectID: String, deleteOutputs: Bool = true) async throws -> ProjectDeletionReport {
        let project: ProjectRecord
        let removal: ProjectOutputRemoval?
        do {
            (project, removal) = try await store.deleteProject(projectID: projectID) { [workspaceRoot] record in
                guard deleteOutputs else { return nil }
                let output = SonookWorkspaceLayout.projectOutputDirectory(workspaceRoot: workspaceRoot, project: record)
                return try ProjectOutputRemoval(output, workspace: workspaceRoot)
            }
        } catch WorkflowStoreError.notFound {
            throw EngineSDKError.projectNotFound(projectID)
        } catch WorkflowStoreError.invalidStateTransition(let message) {
            throw EngineSDKError.invalidInput(message)
        }
        let deleted = try removal?.remove() ?? false
        let outputBytes = deleted ? (removal?.bytes ?? 0) : 0
        let gc = try await store.runStartupReconciliation(contentAddressedOnly: true)
        return ProjectDeletionReport(projectID: project.projectID, projectName: project.name, deletedOutputDirectory: deleted,
            removedOrphanAssetFiles: gc.report.removedOrphanAssets, reclaimedBytes: gc.assetBytes + outputBytes)
    }

    public func unregisterModel(modelID: String) async throws -> Bool {
        try await store.removeModel(id: modelID)
    }

    public func storageSummary() async throws -> WorkspaceStorageSummary {
        func bytes(_ name: String) throws -> Int64 {
            try WorkspaceFileSystem.byteSize(at: workspaceRoot.appendingPathComponent(name))
        }
        return try await WorkspaceStorageSummary(workspacePath: workspaceRoot.path, projectCount: store.projectCount(),
            databaseBytes: bytes("sonook.sqlite") + bytes("sonook.sqlite-wal") + bytes("sonook.sqlite-shm"),
            assetsBytes: bytes(SonookWorkspaceLayout.assetsFolderName), outputsBytes: bytes(SonookWorkspaceLayout.outputsFolderName),
            modelsBytes: bytes(SonookWorkspaceLayout.modelsFolderName), tempBytes: bytes(SonookWorkspaceLayout.tempFolderName))
    }

    public func cleanupTemporaryFiles() async throws -> TempCleanupReport {
        try await store.cleanupTemporaryFiles()
    }
}

private struct ProjectOutputRemoval {
    let root: FileHandle
    let name: String
    let bytes: Int64

    init?(_ output: URL, workspace: URL) throws {
        let outputs = SonookWorkspaceLayout.outputsRoot(workspaceRoot: workspace.resolvingSymlinksInPath())
        let fd = open(outputs.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw EngineSDKError.invalidInput("Unsafe or inaccessible workspace outputs directory.") }
        root = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard let info = try WorkspaceFileSystem.info(at: output) else { return nil }
        let resolved = output.resolvingSymlinksInPath()
        guard info.st_mode & S_IFMT == S_IFDIR, resolved.deletingLastPathComponent().path == outputs.path else {
            throw EngineSDKError.invalidInput("Unsafe project output directory.")
        }
        name = output.lastPathComponent
        bytes = try WorkspaceFileSystem.byteSize(at: output)
    }

    func remove() throws -> Bool {
        if removefileat(root.fileDescriptor, name, nil, UInt32(REMOVEFILE_RECURSIVE)) == 0 { return true }
        if errno == ENOENT { return false }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
