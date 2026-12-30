import CoreServices
import Darwin
import Foundation

/// The volume journal finds closed logs changed while the proxy was stopped.
final class CodexDirectoryWatcher {
    // FSEvents can still be draining callbacks when the observer is released.
    private final class Callback: Sendable {
        let volume: URL
        let watchedPath: String
        let sourcePath: String
        let changed: @Sendable ([String]) -> Void

        init(volume: URL, watchedPath: String, sourcePath: String, changed: @escaping @Sendable ([String]) -> Void) {
            self.volume = volume
            self.watchedPath = watchedPath
            self.sourcePath = sourcePath
            self.changed = changed
        }
    }
    private var stream: FSEventStreamRef?
    private let queue = DispatchQueue(label: "ChatGPTProxy.codex-events", qos: .utility)

    init(path: String, changed: @escaping @Sendable ([String]) -> Void) {
        guard let resolvedParent = realpath((path as NSString).deletingLastPathComponent, nil) else { changed([]); return }
        var directory = URL(fileURLWithPath: String(cString: resolvedParent)).appendingPathComponent((path as NSString).lastPathComponent)
        free(resolvedParent)
        if let resolved = realpath(path, nil) {
            directory = URL(fileURLWithPath: String(cString: resolved))
            free(resolved)
        }
        let parent = directory.deletingLastPathComponent()
        var info = stat()
        guard stat(parent.path, &info) == 0,
              let root = try? parent.resourceValues(forKeys: [.volumeURLKey]).volume else { changed([]); return }
        let relative = String(directory.path.dropFirst(root.path == "/" ? 1 : root.path.count + 1))
        let midnight = Calendar.current.startOfDay(for: Date())
        let eventID = FSEventsGetLastEventIdForDeviceBeforeTime(info.st_dev, midnight.timeIntervalSince1970)
        let callback = Callback(volume: root, watchedPath: directory.path, sourcePath: URL(fileURLWithPath: path).path, changed: changed)
        defer { withExtendedLifetime(callback) {} }
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(callback).toOpaque(), retain: { pointer in
            if let pointer { _ = Unmanaged<Callback>.fromOpaque(pointer).retain() }
            return pointer
        }, release: { pointer in
            if let pointer { Unmanaged<Callback>.fromOpaque(pointer).release() }
        }, copyDescription: nil)
        stream = FSEventStreamCreateRelativeToDevice(nil, { _, context, count, paths, flags, _ in
            guard let context else { return }
            let watcher = Unmanaged<Callback>.fromOpaque(context).takeUnretainedValue()
            let items = Unmanaged<NSArray>.fromOpaque(paths).takeUnretainedValue()
            var logs = Set<String>()
            var scan = false
            for index in 0..<count {
                let flag = flags[index]
                if flag & UInt32(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagEventIdsWrapped) != 0 { scan = true }
                guard let path = items[index] as? String, path.hasSuffix(".jsonl"),
                      (path as NSString).lastPathComponent.hasPrefix("rollout-") else { continue }
                let absolute = watcher.volume.appendingPathComponent(path).path
                if absolute.hasPrefix(watcher.watchedPath + "/") {
                    logs.insert(watcher.sourcePath + absolute.dropFirst(watcher.watchedPath.count))
                }
            }
            if scan { watcher.changed([]) }
            if !logs.isEmpty { watcher.changed(logs.sorted()) }
        }, &context, info.st_dev, [relative] as CFArray,
        eventID == 0 ? FSEventStreamEventId(kFSEventStreamEventIdSinceNow) : eventID, 0.2,
        FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagWatchRoot))
        guard let stream else { changed([]); return }
        FSEventStreamSetDispatchQueue(stream, queue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.stream = nil
            changed([])
            return
        }
        if eventID == 0 { changed([]) }
    }

    deinit {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }
}
