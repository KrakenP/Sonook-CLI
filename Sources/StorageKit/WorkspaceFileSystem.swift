import Darwin
import Foundation

package enum WorkspaceFileSystem {
    /// Inspect the directory entry itself, including dangling links.
    package static func info(at url: URL) throws -> stat? {
        var info = stat()
        if lstat(url.path, &info) == 0 { return info }
        if errno == ENOENT { return nil }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    /// Logical byte size of regular files. Directory metadata and symlink targets are excluded.
    package static func byteSize(at url: URL) throws -> Int64 {
        guard let info = try info(at: url) else { return 0 }
        switch info.st_mode & S_IFMT {
        case S_IFREG: return info.st_size
        case S_IFDIR:
            var bytes: Int64 = 0
            try walk(url) { _, _, _, child in
                if child.st_mode & S_IFMT == S_IFREG { bytes += child.st_size }
                return true
            }
            return bytes
        default: return 0
        }
    }

    /// Pin each directory while traversing. The visitor can unlink a child relative to
    /// its parent descriptor, and can return false to skip a subtree.
    static func walk(_ root: URL, afterDirectory: ((Int32, String) throws -> Void)? = nil,
                     visit: (Int32, String, String, stat) throws -> Bool) throws {
        let directoryFlags = O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC
        func walkDirectory(_ fd: Int32, prefix: String) throws {
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            guard let stream = fdopendir(fd) else {
                let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                close(fd)
                throw error
            }
            defer { closedir(stream) }
            while true {
                errno = 0
                guard let entry = readdir(stream) else {
                    if errno != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                    return
                }
                let name = withUnsafeBytes(of: &entry.pointee.d_name) {
                    String(bytes: $0.prefix(while: { $0 != 0 }), encoding: .utf8)
                }
                guard let name else { throw CocoaError(.fileReadInapplicableStringEncoding) }
                if name == "." || name == ".." { continue }
                var child = stat()
                guard fstatat(fd, name, &child, AT_SYMLINK_NOFOLLOW) == 0 else {
                    if errno == ENOENT { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                let path = prefix + name
                if try visit(fd, name, path, child), child.st_mode & S_IFMT == S_IFDIR {
                    try walkDirectory(openat(fd, name, directoryFlags), prefix: path + "/")
                    try afterDirectory?(fd, name)
                }
            }
        }
        try walkDirectory(open(root.path, directoryFlags), prefix: "")
    }
}
