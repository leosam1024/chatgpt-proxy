import Foundation

func runCodexCLIUpdaterTests() async throws {
    typealias Installation = CodexCLIInstallation
    func check(_ value: Bool, _ message: String) throws {
        if !value { throw NSError(domain: "CLIUpdaterTests", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
    }
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("CLI fixture \(UUID().uuidString)")
    defer { try? fm.removeItem(at: root) }
    func script(_ path: URL, _ body: String) throws {
        try fm.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        try ("#!/bin/sh\nset -eu\n" + body + "\n").write(to: path, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path)
    }

    let app = root.appendingPathComponent("ChatGPT.app/Contents/MacOS")
    try script(app.appendingPathComponent("codex"), "exit 1")
    try check(Installation.discover(in: [app.path])?.source == .bundled, "Never select the app's bundled CLI")
    let bin = root.appendingPathComponent("bin")
    let entry = bin.appendingPathComponent("codex")
    let npm = bin.appendingPathComponent("npm")
    let launcher = root.appendingPathComponent("lib/node_modules/@openai/codex/bin/codex.js")
    try script(npm, "exit 0")
    try script(launcher, "echo codex-cli 0.9.0")
    try fm.createSymbolicLink(at: entry, withDestinationURL: launcher)
    guard let cli = Installation.discover(in: [bin.path]), cli.source == .npm else {
        throw NSError(domain: "CLIUpdaterTests", code: 2)
    }
    let rc = #"""
    set -e
    echo 'startup noise'
    export PATH="$ZDOTDIR/bin:/usr/bin:/bin"
    codex() { exit 42; }
    """#
    try rc.write(to: root.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
    let output = try await runCheckedCommand(executableURL: URL(fileURLWithPath: "/usr/bin/env"),
        arguments: ["ZDOTDIR=\(root.path)", "/bin/zsh", "-lic", Installation.zshScript], timeout: 3)
    let parsed = Installation.parseZshOutput(String(decoding: output, as: UTF8.self))
    try check(parsed.path == entry.path && parsed.wrapped, "Resolve a zsh path with spaces and startup noise without invoking the wrapper")
    let missing = Installation.parseZshOutput("noise\n__CHATGPT_PROXY_CODEX__\nplain\n\n")
    try check(missing.path == nil && !missing.wrapped, "Handle missing zsh command")
    let preferred = Installation.discoverAll(in: [bin.path, app.path])
    try check(Installation.matchingPath(entry.path, in: preferred) == preferred.first?.executable.path, "Match preferred zsh installation")
    try check(Installation.matchingPath("/missing/codex", in: preferred) == nil, "Ignore unavailable zsh path")
    let all = Installation.discoverAll(in: [app.path, bin.path, bin.path])
    try check(all.count == 2, "List all installations and deduplicate search directories")
    try check(all.first?.source == .bundled && all.last?.source == .npm, "Keep distinct installation sources")
    let directory = root.appendingPathComponent("directory")
    let alias = root.appendingPathComponent("alias")
    try fm.createDirectory(at: directory.appendingPathComponent("codex"), withIntermediateDirectories: true)
    try fm.createDirectory(at: alias, withIntermediateDirectories: true)
    let aliasPath = alias.appendingPathComponent("codex")
    try fm.createSymbolicLink(at: aliasPath, withDestinationURL: entry)
    let resolved = Installation.discoverAll(in: [directory.path, alias.path, app.path, bin.path])
    try check(resolved.count == 2 && resolved.first == cli, "Ignore searchable directories and prefer the real npm source over a PATH alias")
    try check(Installation.matchingPath(aliasPath.path, in: resolved) == entry.path, "Keep the zsh PATH indication on the managed installation")
    let versions = await Installation.readVersions(resolved)
    try check(versions[entry.path] == "0.9.0" && versions[app.appendingPathComponent("codex").path] == "无法读取", "One failed CLI must not hide the other version")
    var rejected = false
    do { _ = try await cli.update(to: "0.10.0") } catch { rejected = true }
    try check(rejected, "A successful exit with unchanged version is not an update")
    try script(npm, #"""
    test "$1 $2 $3" = "install --global --prefix"
    test "$4/bin/npm" = "$0"
    test "$5" = "--include=optional"
    test "$8" = "@openai/codex@0.10.0"
    /bin/dd if=/dev/zero bs=65536 count=17 2>/dev/null
    printf '#!/bin/sh\necho codex-cli 0.10.0\n' > "$4/lib/node_modules/@openai/codex/bin/codex.js"
    """#)
    let updated = try await cli.update(to: "0.10.0")
    try check(updated.version == "0.10.0" && updated.installation == cli, "Verify the original npm prefix even if update progress exceeds the capture limit")
    try check(Installation.stableVersion("0.11.0-beta.1") == nil, "Stay on stable releases")
    try fm.removeItem(at: entry)
    let brew = root.appendingPathComponent("Caskroom/codex/0.10.0/bin/codex")
    try script(brew, "echo codex-cli 0.10.0")
    try fm.createSymbolicLink(at: entry, withDestinationURL: brew)
    guard let cask = Installation.discover(in: [bin.path]) else { throw NSError(domain: "CLIUpdaterTests", code: 3) }
    try check(cask.source == .brew, "Detect Homebrew cask")
    rejected = false
    do { _ = try await cli.update(to: "0.11.0") } catch { rejected = true }
    try check(rejected, "Do not update after the CLI symlink changes source")
    let newTarget = root.appendingPathComponent("Caskroom/codex/0.11.0/bin/codex")
    try script(newTarget, "echo codex-cli 0.11.0")
    try script(bin.appendingPathComponent("brew"), #"""
    test "$*" = "upgrade --cask codex"
    /bin/ln -sf ../Caskroom/codex/0.11.0/bin/codex "${0%/*}/codex"
    """#)
    let upgraded = try await cask.update(to: "0.11.0")
    try check(upgraded.version == "0.11.0" && upgraded.installation.target == newTarget.resolvingSymlinksInPath(), "Report the verified target after Homebrew retargets its symlink")
    print("CLI updater tests passed with an isolated prefix")
}
