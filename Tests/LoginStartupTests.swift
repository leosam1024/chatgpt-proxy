import Foundation

func runLoginStartupTests() throws {
    func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        guard condition() else { throw NSError(domain: "LoginStartupTests", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
    }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("login-startup-tests-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let item = LegacyLoginItem(fileURL: root.appendingPathComponent("LaunchAgents/test.plist"), appURL: URL(fileURLWithPath: "/Applications/ChatGPT Proxy.app"))
    let initiallyEnabled = try item.isEnabled()
    try require(!initiallyEnabled, "No file means disabled; constructing an item must not register it")
    try item.setEnabled(true)
    let enabled = try item.isEnabled()
    try require(enabled, "Enabling writes a valid login item")
    let data = try Data(contentsOf: item.fileURL)
    let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as! [String: Any]
    try require(plist["ProgramArguments"] as? [String] == ["/usr/bin/open", "-g", "-a", "/Applications/ChatGPT Proxy.app", "--args", "--background"], "A path containing spaces remains one argument, with background startup")
    try require(plist["KeepAlive"] == nil, "Login startup must not relaunch after the user quits")
    let permissions = try FileManager.default.attributesOfItem(atPath: item.fileURL.path)[.posixPermissions] as? Int
    try require(permissions == 0o600, "The login item is private to its user")
    try Data("broken plist".utf8).write(to: item.fileURL)
    do {
        _ = try item.isEnabled()
        throw NSError(domain: "LoginStartupTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Malformed data must report an error"])
    } catch let error as NSError where error.domain != "LoginStartupTests" { }
    try item.setEnabled(false)
    let disabled = try item.isEnabled()
    try require(!disabled, "Disabling removes the registration")
    try FileManager.default.createDirectory(at: item.fileURL, withIntermediateDirectories: false)
    let sentinel = item.fileURL.appendingPathComponent("unrelated")
    try Data().write(to: sentinel)
    do { try item.setEnabled(false) } catch { }
    try require(FileManager.default.fileExists(atPath: sentinel.path), "Disabling a login item must never remove a directory")
    print("Login startup tests passed; no real login item was registered")
}
