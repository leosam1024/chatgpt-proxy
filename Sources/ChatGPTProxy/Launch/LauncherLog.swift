import Darwin
import Foundation

actor LauncherLog {
    let fileURL: URL

    init(fileURL: URL) { self.fileURL = fileURL }

    func append(_ message: String) throws {
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var file = try openLogFile()
        defer { try? file.close() }
        if try file.seekToEnd() > 1_048_576 {
            try file.close()
            let previous = directory.appendingPathComponent("launcher.previous.log")
            // Atomic replacement never recursively deletes a directory occupying the backup name.
            guard rename(fileURL.path, previous.path) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            file = try openLogFile()
        }
        let line = "[\(Date().ISO8601Format())] \(message)\n"
        try file.write(contentsOf: Data(line.utf8))
    }

    private func openLogFile() throws -> FileHandle {
        let fd = open(fileURL.path, O_WRONLY | O_APPEND | O_CREAT | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            close(fd)
            throw CocoaError(.fileWriteInvalidFileName)
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }
}
