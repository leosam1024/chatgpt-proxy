import Darwin
import Foundation
import SQLite3

private func withLogStatement<Result>(in file: URL, sql: String, read: (OpaquePointer) -> Result?) -> Result? {
    guard file.isFileURL else { return nil }
    guard let directory = realpath(file.deletingLastPathComponent().path, nil) else { return nil }
    defer { free(directory) }
    let path = String(cString: directory) + "/" + file.lastPathComponent
    var existing: [Bool] = []
    for suffix in ["", "-wal", "-shm"] {
        var info = stat()
        let found = lstat(path + suffix, &info) == 0
        guard found ? info.st_mode & S_IFMT == S_IFREG : suffix != "" && errno == ENOENT else { return nil }
        existing.append(found)
    }
    guard !existing[1] || existing[2] else { return nil }
    var database: OpaquePointer?
    guard sqlite3_open_v2(path, &database, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK else {
        if let database { sqlite3_close(database) }
        return nil
    }
    defer { sqlite3_close(database) }
    sqlite3_limit(database, SQLITE_LIMIT_LENGTH, 1_048_576)
    sqlite3_progress_handler(database, 100_000, { _ in 1 }, nil)
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return nil }
    defer { sqlite3_finalize(statement) }
    return read(statement)
}

enum CodexTransport: String {
    case webSocket = "WS"
    case http = "HTTP"

    // 101 升级也可能只是预热。只有同一会话、同一轮的非预热采样记录才说明实际协议。
    static func latest(in file: URL, tasks: [CodexTaskMetric]) -> [CodexTaskMetric.TurnKey: CodexTransport] {
        let sql = """
        SELECT CASE
          WHEN target != 'feedback_tags' OR length(feedback_log_body) > 262144 THEN NULL
          WHEN instr(feedback_log_body, ?2) = 0 OR substr(feedback_log_body, instr(feedback_log_body, ?2) + length(?2), 1) GLOB '[A-Za-z0-9_-]' THEN NULL
          WHEN instr(feedback_log_body, 'sampling_request') = 0 OR instr(feedback_log_body, 'endpoint="/responses"') = 0 THEN NULL
          WHEN instr(feedback_log_body, 'websocket.warmup=false') AND instr(feedback_log_body, 'responses_websocket.stream_request{transport="responses_websocket"') THEN 'WS'
          WHEN instr(feedback_log_body, 'responses.stream_request{transport="responses_http"') THEN 'HTTP'
        END
        FROM logs INDEXED BY idx_logs_thread_id_ts
        WHERE thread_id = ?1 AND ts BETWEEN ?3 AND ?4
        ORDER BY ts DESC, ts_nanos DESC LIMIT 512
        """
        return withLogStatement(in: file, sql: sql) { statement in
            var results = [CodexTaskMetric.TurnKey: CodexTransport]()
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            for task in tasks {
                guard let turn = task.turnID, UUID(uuidString: turn) != nil, let start = task.turn?.startedAt else { continue }
                sqlite3_reset(statement)
                guard sqlite3_bind_text(statement, 1, task.id, -1, transient) == SQLITE_OK,
                      sqlite3_bind_text(statement, 2, "turn.id=" + turn, -1, transient) == SQLITE_OK,
                      sqlite3_bind_double(statement, 3, floor(start.timeIntervalSince1970)) == SQLITE_OK,
                      sqlite3_bind_double(statement, 4, (task.completedAt ?? .distantFuture).timeIntervalSince1970) == SQLITE_OK else { continue }
                while sqlite3_step(statement) == SQLITE_ROW {
                    if let text = sqlite3_column_text(statement, 0), let transport = Self(rawValue: String(cString: text)) {
                        results[task.turnKey] = transport
                        break
                    }
                }
            }
            return results
        } ?? [:]
    }
}

struct CodexRequestTrace: Equatable, Sendable {
    let date: Date
    let status: Int?
    var succeeded: Bool { (200..<300).contains(status ?? 0) }

    static func latest(in file: URL, threadID: String, turnID: String, from: Date, through: Date) -> CodexRequestTrace? {
        guard from <= through, UUID(uuidString: turnID) != nil else { return nil }
        func parts(_ date: Date) -> (Int64, Int64)? {
            let time = date.timeIntervalSince1970
            guard let seconds = Int64(exactly: floor(time)) else { return nil }
            return (seconds, Int64(((time - floor(time)) * 1_000_000_000).rounded()))
        }
        guard let start = parts(from), let end = parts(through) else { return nil }
        let sql = """
        WITH recent AS (
          SELECT ts, ts_nanos, target, feedback_log_body AS body FROM logs INDEXED BY idx_logs_thread_id_ts
          WHERE thread_id = ?1 AND (ts, ts_nanos) >= (?2, ?3) AND (ts, ts_nanos) <= (?4, ?5)
          ORDER BY ts DESC, ts_nanos DESC LIMIT 512
        ), messages AS (
          SELECT ts, ts_nanos, substr(body, instr(body, 'Request ')) AS message FROM recent
          WHERE target = 'codex_http_client::client' AND length(body) <= 262144
            AND instr(body, 'sampling_request') BETWEEN 1 AND instr(body, 'Request ') - 1
            AND instr(body, ?6) BETWEEN 1 AND instr(body, 'Request ') - 1
            AND substr(body, instr(body, ?6) + length(?6), 1) NOT GLOB '[A-Za-z0-9_-]'
        ), requests AS (
          SELECT ts, ts_nanos, message,
            substr(message, instr(message, 'url=') + 4, instr(substr(message, instr(message, 'url=') + 4), ' ') - 1) AS url
          FROM messages WHERE message GLOB 'Request completed method=POST url=*'
            OR message GLOB 'Request failed method=POST url=*'
        ), responses AS (
          SELECT ts, ts_nanos, message, substr(message, instr(message, 'url=') + 5 + length(url)) AS result
          FROM requests WHERE url GLOB 'https://?*/responses' OR url GLOB 'http://?*/responses'
        )
        SELECT ts, ts_nanos, CASE WHEN result GLOB 'status=[1-5][0-9][0-9] *' THEN CAST(substr(result, 8, 3) AS INTEGER) END
        FROM responses WHERE (message GLOB 'Request completed *' AND result GLOB 'status=[1-5][0-9][0-9] *')
          OR (message GLOB 'Request failed *' AND result GLOB 'error=?*')
        ORDER BY ts DESC, ts_nanos DESC LIMIT 1
        """
        return withLogStatement(in: file, sql: sql) { statement in
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            guard sqlite3_bind_text(statement, 1, threadID, -1, transient) == SQLITE_OK,
                  sqlite3_bind_int64(statement, 2, start.0) == SQLITE_OK, sqlite3_bind_int64(statement, 3, start.1) == SQLITE_OK,
                  sqlite3_bind_int64(statement, 4, end.0) == SQLITE_OK, sqlite3_bind_int64(statement, 5, end.1) == SQLITE_OK,
                  sqlite3_bind_text(statement, 6, "turn.id=" + turnID, -1, transient) == SQLITE_OK,
                  sqlite3_step(statement) == SQLITE_ROW,
                  sqlite3_column_type(statement, 0) == SQLITE_INTEGER, sqlite3_column_type(statement, 1) == SQLITE_INTEGER else { return nil }
            return Self(date: Date(timeIntervalSince1970: Double(sqlite3_column_int64(statement, 0)) + Double(sqlite3_column_int64(statement, 1)) / 1_000_000_000),
                        status: sqlite3_column_type(statement, 2) == SQLITE_NULL ? nil : Int(sqlite3_column_int(statement, 2)))
        }
    }
}
