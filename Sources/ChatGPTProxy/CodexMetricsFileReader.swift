import Darwin
import Foundation

/// Caches paths, not log content. All access is serialized by the metrics queue.
final class CodexMetricsFileReader: @unchecked Sendable {
    private struct Cursor {
        let stamp: CodexLogStamp
        let offset: UInt64
        let readAt: Date
    }
    private struct Index: Codable {
        var version = 1
        var paths: [String: Date] = [:]
        var needsDiscovery = true
    }
    let engine = CodexMetricsEngine()
    let historyIndexURL: URL?
    private let home: URL?
    private var index = Index()
    private var indexDirty = false
    private var restored = false
    private var cursors: [String: Cursor] = [:]
    private var retained = Set<String>()
    private var lastDiscovery = Date.distantPast
    private var lastSave = Date.distantPast
    private var historyDiscovery: FileManager.DirectoryEnumerator?
    private var discoveryRequested = false
    var isDiscoveringHistory: Bool { discoveryRequested || historyDiscovery != nil }
    private(set) var indexWriteFailed = false

    init(homeURL: URL? = nil) {
        home = homeURL ?? (try? codexHomeURL())
        historyIndexURL = home?.appendingPathComponent("chatgpt-proxy-history-index.json")
    }

    private func restoreIndex() {
        if let file = historyIndexURL, let data = try? readProxySettingsData(file),
           let cached = try? JSONDecoder().decode(Index.self, from: data), cached.version == 1 {
            index = cached
            if discoveryRequested { requestHistoryDiscovery() }
            else { discoveryRequested = cached.needsDiscovery }
        } else {
            indexDirty = true
            discoveryRequested = true
        }
    }

    func requestHistoryDiscovery() {
        discoveryRequested = true
        if !index.needsDiscovery { index.needsDiscovery = true; indexDirty = true }
    }

    // Removing this reconstructible path index does not remove Codex sessions or usage.
    func clearHistoryIndex() throws {
        if let file = historyIndexURL, unlink(file.path) != 0, errno != ENOENT {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        index = Index()
        indexDirty = true
        lastSave = .distantPast
        restored = true
        cursors.removeAll()
        retained.removeAll()
        requestHistoryDiscovery()
    }

    private func isHistoryPath(_ path: String) -> Bool {
        guard let home else { return false }
        let file = URL(fileURLWithPath: path).standardizedFileURL
        return file.path.hasPrefix(home.appendingPathComponent("sessions").standardizedFileURL.path + "/")
            && file.lastPathComponent.hasPrefix("rollout-") && file.pathExtension == "jsonl"
    }

    private func discover(now: Date, cutoff: Date) -> Set<String> {
        guard let home else { return [] }
        var paths = Set<String>()
        let sessions = home.appendingPathComponent("sessions")
        var local = Calendar(identifier: .gregorian)
        local.timeZone = .current
        var utc = local
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        var directories = Set<String>()
        for calendar in [local, utc] {
            for date in [now, calendar.startOfDay(for: now).addingTimeInterval(-1)] {
                let fields = calendar.dateComponents([.year, .month, .day], from: date)
                if let year = fields.year, let month = fields.month, let day = fields.day {
                    directories.insert(String(format: "%04d/%02d/%02d", year, month, day))
                }
            }
        }
        for day in directories {
            if let files = try? FileManager.default.contentsOfDirectory(at: sessions.appendingPathComponent(day), includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey]) {
                for file in files where file.lastPathComponent.hasPrefix("rollout-") && file.pathExtension == "jsonl" {
                    if let stamp = try? CodexLogStamp(path: file.path), Double(stamp.seconds) >= cutoff.timeIntervalSince1970 {
                        paths.insert(file.path)
                    }
                }
            }
        }
        if discoveryRequested {
            discoveryRequested = false
            historyDiscovery = FileManager.default.enumerator(at: sessions, includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey], options: [.skipsHiddenFiles, .skipsPackageDescendants])
        }
        // Journal loss/first install only: bounded metadata work, resumed on the next discovery tick.
        for _ in 0..<256 {
            guard let file = historyDiscovery?.nextObject() as? URL else {
                historyDiscovery = nil
                if index.needsDiscovery { index.needsDiscovery = false; indexDirty = true }
                break
            }
            guard file.lastPathComponent.hasPrefix("rollout-"), file.pathExtension == "jsonl",
                  let values = try? file.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]), values.isRegularFile == true,
                  let modified = values.contentModificationDate, modified >= cutoff else { continue }
            paths.insert(file.path)
        }
        return paths
    }

    func read(paths: [String], active: [String: Bool], now: Date) -> CodexSnapshot {
        let calendar = Calendar.current
        let day = calendar.startOfDay(for: now)
        let cutoff = CodexMetricsEngine.historyStart(now: now, startOfDay: day)
        let previous = calendar.startOfDay(for: day.addingTimeInterval(-1))
        var wanted = Set(paths)
        if !restored {
            restoreIndex()
            let trusted = index.paths.filter { isHistoryPath($0.key) }
            if trusted.count != index.paths.count { index.paths = trusted; indexDirty = true }
            wanted.formUnion(index.paths.compactMap { path, recorded in
                if recorded >= day { return path }
                guard recorded >= previous, let stamp = try? CodexLogStamp(path: path),
                      Double(stamp.seconds) >= cutoff.timeIntervalSince1970 else { return nil }
                return path
            })
            restored = true
        }
        let wasDiscovering = isDiscoveringHistory
        let discover = discoveryRequested || now.timeIntervalSince(lastDiscovery) >= 30 || !calendar.isDate(now, inSameDayAs: lastDiscovery)
        if discover {
            lastDiscovery = now
            wanted.formUnion(self.discover(now: now, cutoff: cutoff))
            let recent = index.paths.filter { $0.value >= previous }
            if recent.count != index.paths.count { index.paths = recent; indexDirty = true }
        }
        for path in wanted.sorted() {
            do {
                let stamp = try CodexLogStamp(path: path)
                if active[path] == nil, Double(stamp.seconds) < cutoff.timeIntervalSince1970 { continue }
                if let cursor = cursors[path], cursor.stamp == stamp, retained.contains(path) || active[path] == nil { continue }
                let handle = try stamp.openLog(path)
                defer { try? handle.close() }
                var offset: UInt64 = 0
                if let cursor = cursors[path], retained.contains(path), try stamp.isAppend(to: cursor.stamp, at: cursor.offset, handle: handle) {
                    offset = cursor.offset
                } else {
                    engine.reset(path: path)
                }
                let committed = try readCodexLines(handle: handle, from: offset, to: stamp.size) { data, _ in
                    if let data { engine.consume(data, path: path) }
                }
                cursors[path] = Cursor(stamp: stamp, offset: committed, readAt: now)
                retained.insert(path)
                let modifiedDay = calendar.startOfDay(for: Date(timeIntervalSince1970: Double(stamp.seconds)))
                if isHistoryPath(path), index.paths[path] != modifiedDay { index.paths[path] = modifiedDay; indexDirty = true }
            } catch { continue }
        }
        if discover {
            let keep = Set(active.keys).union(cursors.filter { now.timeIntervalSince($0.value.readAt) < 600 }.map(\.key))
            engine.retainSessions(paths: keep)
            retained.formIntersection(keep)
            cursors = cursors.filter { index.paths[$0.key] != nil || active[$0.key] != nil }
        }
        let finishedDiscovery = wasDiscovering && !isDiscoveringHistory
        if indexDirty, finishedDiscovery || now.timeIntervalSince(lastSave) >= 60, let file = historyIndexURL {
            lastSave = now
            do {
                try writePrivateConfigurationData(JSONEncoder().encode(index), to: file, previous: readProxySettingsData(file))
                indexWriteFailed = false
                indexDirty = false
            } catch {
                indexWriteFailed = true
            }
        }
        return engine.snapshot(active: active, now: now)
    }
}
