import Combine
import Darwin
import Foundation

@MainActor
final class ConfigurationWatcher: ObservableObject {
    private var onChange: ((Set<URL>) -> Void)?
    @Published private(set) var errorMessage: String?
    private var sources: [DispatchSourceFileSystemObject] = []
    private var pending: DispatchWorkItem?
    private var paths: [URL] = []
    private var directories: [URL: DirectoryID] = [:]
    private var stamps: [FileStamp?] = []

    private struct DirectoryID: Equatable {
        let device: dev_t
        let inode: ino_t
    }

    private struct FileStamp: Equatable {
        let inode: UInt64
        let device: Int32
        let size: Int64
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let mode: UInt16
    }

    private func fileStamps() -> [FileStamp?] {
        paths.map { path in
            var info = stat()
            guard stat(path.path, &info) == 0 else { return nil }
            return FileStamp(inode: info.st_ino, device: info.st_dev, size: info.st_size,
                             modifiedSeconds: info.st_mtimespec.tv_sec, modifiedNanoseconds: info.st_mtimespec.tv_nsec, mode: info.st_mode)
        }
    }

    private func parentDirectories() -> [URL: DirectoryID] {
        // A rename can replace the parent at the same URL while both config files are absent.
        var targets: [URL: DirectoryID] = [:]
        // Codex installations can point config.toml at a file managed by another app.
        for path in Set(paths + paths.map { $0.resolvingSymlinksInPath() }) {
            var directory = path.deletingLastPathComponent()
            var info = stat()
            while stat(directory.path, &info) != 0, directory.path != "/" {
                directory.deleteLastPathComponent()
            }
            targets[directory] = DirectoryID(device: info.st_dev, inode: info.st_ino)
        }
        return targets
    }

    func start(paths: [URL], onChange: @escaping (Set<URL>) -> Void) {
        stop()
        self.paths = paths
        self.onChange = onChange
        install()
    }

    func stop() {
        pending?.cancel()
        pending = nil
        sources.forEach { $0.cancel() }
        sources.removeAll()
        paths.removeAll()
        onChange = nil
    }

    deinit {
        sources.forEach { $0.cancel() }
    }

    private func install() {
        sources.forEach { $0.cancel() }
        sources.removeAll()
        errorMessage = nil
        directories = parentDirectories()
        stamps = fileStamps()
        let targets = Set(directories.keys).union(paths.filter { FileManager.default.fileExists(atPath: $0.path) })
        for target in targets {
            let fd = open(target.path, O_EVTONLY | O_CLOEXEC)
            guard fd >= 0 else { errorMessage = "无法监听配置：\(target.path)"; continue }
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .extend, .attrib, .rename, .delete], queue: .main)
            source.setCancelHandler { close(fd) }
            source.setEventHandler { [weak self] in self?.scheduleRefresh() }
            sources.append(source)
            source.resume()
        }
    }

    private func scheduleRefresh() {
        guard !paths.isEmpty, pending == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.paths.isEmpty else { return }
            self.pending = nil
            let before = self.stamps
            guard self.fileStamps() != before || self.parentDirectories() != self.directories else { return }
            self.install()
            let changed = Set(self.paths.indices.compactMap { before[$0] != self.stamps[$0] ? self.paths[$0] : nil })
            if !changed.isEmpty { self.onChange?(changed) }
        }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }
}
