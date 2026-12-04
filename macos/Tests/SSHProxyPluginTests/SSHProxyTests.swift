import AppKit
import Darwin
import Foundation
@testable import SSHProxyPlugin
import StudioKernel
import TerminalPlugin

final class SSHProxyTests {
    private func sample() -> SSHProxyConfiguration {
        var config = SSHProxyConfiguration()
        config.sshHost = "bastion.example"
        config.sshUser = "ubuntu"
        config.sshPort = 2222
        config.remoteHost = "2001:db8::5"
        config.remotePort = 5432
        config.localPort = 15432
        return config
    }

    func testValidationAndForwarding() throws {
        var config = sample()
        config.identityFile = "~/.ssh/Database ' key"
        config.keepOnline = true
        try expectEqual(try SSHProxyConfiguration.decode(config.encoded()), config)
        try expectTrue(config.arguments.contains("127.0.0.1:15432:[2001:db8::5]:5432"))
        try expectTrue(config.arguments.contains(config.identityPath))
        try expectTrue(config.arguments.contains("ExitOnForwardFailure=yes"))
        try expectTrue(config.arguments.contains("ServerAliveInterval=15"))

        for host in ["-F", "ssh://example", "example:22", "user@example", "example\n"] {
            var invalid = config
            invalid.sshHost = host
            try expectThrows(try invalid.encoded())
        }
        config.localPort = 65536
        try expectThrows(try config.encoded())
    }

    @MainActor func testStartupAndReconnectThroughPTY() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SSH Proxy ' \(UUID())")
        let fs = FileManager.default
        try fs.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fs.removeItem(at: root) }
        let executable = root.appendingPathComponent("ssh stub")
        let attempts = root.appendingPathComponent("attempts")
        let arguments = root.appendingPathComponent("arguments")
        let child = root.appendingPathComponent("child")
        let script = """
        #!/bin/sh
        /usr/bin/printf '%s\\n' started >> \(quote(attempts.path))
        /usr/bin/printf '%s\\n' "$@" > \(quote(arguments.path))
        if [ "$(/usr/bin/wc -l < \(quote(attempts.path)))" -eq 1 ]; then exit 255; fi
        /usr/bin/printf '%s\\n' "$$" > \(quote(child.path))
        exec /bin/sleep 120
        """
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try fs.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

        var config = sample()
        config.keepOnline = true
        config.identityFile = root.appendingPathComponent("key ' name").path
        let id = SSHProxyPlugin.id
        let active = AppInstance(appTypeID: id, name: "Online", configuration: try config.encoded())
        let archived = AppInstance(appTypeID: id, name: "Archived", configuration: try config.encoded())
        config.keepOnline = false
        let manual = AppInstance(appTypeID: id, name: "Manual", configuration: try config.encoded())
        let runtime = TerminalRuntime(plugins: [SSHProxyPlugin(executable: executable.path, initialRetrySeconds: 1)])
        defer { runtime.stopAll() }
        let failures = SSHProxyPlugin.startSaved(in: [
            Project(name: "Active", instances: [active, manual]),
            Project(name: "Archive", instances: [archived], isArchived: true)
        ], runtime: runtime)
        try expectEqual(failures, [])
        try expectEqual(Set(runtime.controllers.keys), [active.id])
        let session = runtime.controllers[active.id]!.session
        let supervisor = session.processID
        try expectNotNil(supervisor)
        try await waitFor { fs.fileExists(atPath: child.path) }
        try expectEqual(session.processID, supervisor)
        let actual = try String(contentsOf: arguments, encoding: .utf8).split(separator: "\n").map(String.init)
        try expectEqual(actual, config.arguments)
        let childPID = try String(contentsOf: child, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let pid = Int32(childPID) else { throw NSError(domain: "SSHProxyPID", code: 1) }
        session.stop()
        try await waitFor { session.processID == nil }
        try await waitFor { kill(pid, 0) == -1 && errno == ESRCH }
        try expectEqual(try String(contentsOf: attempts, encoding: .utf8).split(separator: "\n").count, 2)
    }

    private func quote(_ path: String) -> String { "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    @MainActor
    private func waitFor(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !condition() {
            guard Date() < deadline else { throw NSError(domain: "SSHProxyTestTimeout", code: 1) }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }
}
