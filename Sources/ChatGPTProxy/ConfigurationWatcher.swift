import Combine
import Darwin
import Foundation

@MainActor
final class ConfigurationWatcher: ObservableObject {
    @Published private(set) var revision = 0
    @Published private(set) var errorMessage: String?
    private var sources: [DispatchSourceFileSystemObject] = []
    private var pending: DispatchWorkItem?
    private var paths: [URL] = []
    private var directories: Set<URL> = []
    private var stamps: [FileStamp?] = []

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
            guard lstat(path.path, &info) == 0 else { return nil }
            return FileStamp(inode: info.st_ino, device: info.st_dev, size: info.st_size,
                             modifiedSeconds: info.st_mtimespec.tv_sec, modifiedNanoseconds: info.st_mtimespec.tv_nsec, mode: info.st_mode)
        }
    }

    private func parentDirectories() -> Set<URL> {
        Set(paths.map { path in
            var directory = path.deletingLastPathComponent()
            while !FileManager.default.fileExists(atPath: directory.path), directory.path != "/" {
                directory.deleteLastPathComponent()
            }
            return directory
        })
    }

    func start(paths: [URL]) {
        self.paths = paths
        install()
    }

    func stop() {
        pending?.cancel()
        sources.forEach { $0.cancel() }
        sources.removeAll()
        paths.removeAll()
    }

    deinit {
        pending?.cancel()
        sources.forEach { $0.cancel() }
    }

    private func install() {
        sources.forEach { $0.cancel() }
        sources.removeAll()
        errorMessage = nil
        directories = parentDirectories()
        stamps = fileStamps()
        let targets = directories.union(paths.filter { FileManager.default.fileExists(atPath: $0.path) })
        for target in targets {
            let fd = open(target.path, O_EVTONLY)
            guard fd >= 0 else { errorMessage = "无法监听配置：\(target.path)"; continue }
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .extend, .attrib, .rename, .delete], queue: .main)
            source.setCancelHandler { close(fd) }
            source.setEventHandler { [weak self] in self?.scheduleRefresh() }
            sources.append(source)
            source.resume()
        }
    }

    private func scheduleRefresh() {
        guard !paths.isEmpty else { return }
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.paths.isEmpty else { return }
            let changed = self.fileStamps() != self.stamps
            guard changed || self.parentDirectories() != self.directories else { return }
            self.install()
            if changed { self.revision += 1 }
        }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }
}
