import Foundation

func runCommandTests() async throws {
    var failures: [String] = []
    func check(_ condition: Bool, _ name: String) { if !condition { failures.append(name) } }
    let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    do {
        _ = try await runCommand(executableURL: missing, arguments: [])
        failures.append("A missing executable must report a launch error")
    } catch { }
    let startedAt = ProcessInfo.processInfo.systemUptime
    do {
        _ = try await runCheckedCommand(executableURL: URL(fileURLWithPath: "/bin/sleep"), arguments: ["5"], timeout: 0.1)
        failures.append("A timeout must stop the process")
    } catch CommandError.timeout { }
    catch { failures.append("Unexpected timeout error: \(error.localizedDescription)") }
    check(ProcessInfo.processInfo.systemUptime - startedAt < 3, "Timeout completes promptly")

    let task = Task { try await runCheckedCommand(executableURL: URL(fileURLWithPath: "/bin/sleep"), arguments: ["5"], timeout: 10) }
    try? await Task.sleep(nanoseconds: 100_000_000)
    task.cancel()
    do { _ = try await task.value; failures.append("User cancellation must stop the process") }
    catch is CancellationError { }
    catch { failures.append("Unexpected cancellation error: \(error.localizedDescription)") }

    let inheritedPipeStart = ProcessInfo.processInfo.systemUptime
    do {
        // The shell exits immediately; its descendant keeps both output pipes open.
        _ = try await runCheckedCommand(executableURL: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "/bin/sleep 3 & exit 0"], timeout: 0.2)
        failures.append("A descendant holding a pipe must respect the full-operation timeout")
    } catch CommandError.timeout { }
    catch { failures.append("Unexpected inherited-pipe error: \(error.localizedDescription)") }
    check(ProcessInfo.processInfo.systemUptime - inheritedPipeStart < 1.5, "Inherited output pipes cannot block past the operation deadline")

    let drainGraceStart = ProcessInfo.processInfo.systemUptime
    do {
        _ = try await runCheckedCommand(executableURL: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "/bin/sleep 4 & exit 0"], timeout: 10)
        failures.append("Post-exit output drain must have its own bound")
    } catch CommandError.timeout { }
    catch { failures.append("Unexpected output-drain grace error: \(error.localizedDescription)") }
    check(ProcessInfo.processInfo.systemUptime - drainGraceStart < 2.5, "Output drain ends within its grace period instead of waiting for inherited EOF")

    let shell = URL(fileURLWithPath: "/bin/sh")
    let large = [ "-c", "dd if=/dev/zero bs=1048576 count=2 >&2 2>/dev/null; dd if=/dev/zero bs=1048576 count=2 2>/dev/null; exit 7" ]
    let failed = try await runCommand(executableURL: shell, arguments: large, timeout: 3)
    check(failed.stdoutTruncated && failed.stdout.count == 1_048_576 && failed.stderr.count == 1_048_576 && failed.exitCode == 7,
          "Both pipes must be drained independently even beyond the capture limit, without hiding exit codes")
    do {
        _ = try await runCheckedCommand(executableURL: shell, arguments: ["-c", "dd if=/dev/zero bs=1048576 count=2 2>/dev/null"], timeout: 3)
        failures.append("Truncated stdout must not be parsed as complete data")
    } catch CommandError.incomplete { }
    guard failures.isEmpty else {
        throw NSError(domain: "CommandTests", code: 1, userInfo: [NSLocalizedDescriptionKey: failures.joined(separator: "\n")])
    }
    print("Command tests passed")
}
