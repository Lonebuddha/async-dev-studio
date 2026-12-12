import AppKit
import Foundation
import StudioKernel
import TerminalPlugin
@testable import CodexPlugin

final class CodexTests {
    func testConfigurationAndValidation() throws {
        let plugin = CodexPlugin()
        try expectEqual(plugin.descriptor.id, "codex")
        try expectFalse(plugin.supportsStartupCommands)
        let data = try plugin.configurationData(shell: "/bin/sh", workingDirectory: "/tmp", startupCommands: ["never run"])
        let object = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        try expectNil(object["startupCommands"])
        try expectTrue(try plugin.decodeConfiguration(data).startupCommands.isEmpty)
        try expectThrows(try plugin.validate(configuration: CodexConfiguration(shell: "/missing").encoded()))
        var future = CodexConfiguration(); future.version = 99
        try expectThrows(try plugin.validate(configuration: future.encoded()))
        let registry = PluginRegistry()
        try registry.register(TerminalPlugin()); try registry.register(plugin)
        try expectEqual(registry.descriptors.map(\.id), ["codex", "terminal"])
    }

    func testExecutableFollowsLoginShellPATH() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Codex launch \(UUID())")
        let bin = root.appendingPathComponent("shell bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let installed = bin.appendingPathComponent("codex")
        let bundled = root.appendingPathComponent("bundled codex")
        let profile = root.appendingPathComponent(".zshrc")
        try "export PATH=\(CodexSessionStore.quote(bin.path))\n".write(to: profile, atomically: true, encoding: .utf8)

        func writeCLI(_ path: URL, version: String) throws {
            try "#!/bin/sh\nprintf '%s\\n' '\(version)'\n".write(to: path, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path)
        }
        try writeCLI(installed, version: "installed")
        try writeCLI(bundled, version: "bundled")
        let plugin = CodexPlugin(sessions: CodexSessionStore(directory: root.appendingPathComponent("records")),
                                 executable: nil, bundledExecutable: bundled.path)
        let instance = AppInstance(appTypeID: "codex", name: "Default launcher",
            configuration: try CodexConfiguration(workingDirectory: root.path).encoded())
        let launch = try plugin.launchConfiguration(for: instance)
        func run() throws -> String {
            let process = Process()
            let output = Pipe()
            process.executableURL = URL(fileURLWithPath: launch.shell)
            process.arguments = launch.arguments + ["-c", launch.startupCommands[0]]
            process.currentDirectoryURL = root
            process.environment = ["ZDOTDIR": root.path, "PATH": "/usr/bin:/bin"]
            process.standardOutput = output
            process.standardInput = FileHandle.nullDevice
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            try expectEqual(process.terminationStatus, 0)
            return String(decoding: data, as: UTF8.self)
        }
        try expectEqual(try run(), "installed\n")
        try writeCLI(installed, version: "updated")
        try expectEqual(try run(), "updated\n")
        try FileManager.default.removeItem(at: installed)
        try expectEqual(try run(), "bundled\n")
    }

    @MainActor func testSessionIsolationAndRestart(nativeRuntime: Bool = false) async throws {
        if nativeRuntime { _ = NSApplication.shared }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Codex ' sessions \(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let wrapper = root.appendingPathComponent("fake codex")
        let binary = URL(fileURLWithPath: CommandLine.arguments[0], relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)).standardizedFileURL.path
        try ("#!/bin/sh\nexport STUDIO_FAKE_CODEX_DIR=" + CodexSessionStore.quote(root.path)
            + "\nif [ \"$1\" = resume ] && [ -f \"$STUDIO_FAKE_CODEX_DIR/reject-resume\" ]; then exit 1; fi"
            + "\nexec " + CodexSessionStore.quote(binary) + " --fake-codex \"$@\"\n")
            .write(to: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)
        let store = CodexSessionStore(directory: root.appendingPathComponent("records"))
        let plugin = CodexPlugin(sessions: store, executable: wrapper.path)
        let config = try CodexConfiguration(shell: "/bin/sh", workingDirectory: root.path).encoded()
        let first = AppInstance(appTypeID: "codex", name: "First", configuration: config)
        let second = AppInstance(appTypeID: "codex", name: "Second", configuration: config)
        @MainActor func run(_ instance: AppInstance, using plugin: CodexPlugin) async throws {
            let runtime = TerminalRuntime(plugins: [plugin])
            let session: TerminalSession
            if nativeRuntime {
                try runtime.open(instance)
                session = runtime.controllers[instance.id]!.session
            } else {
                session = TerminalSession(configuration: try plugin.launchConfiguration(for: instance))
            }
            var output = Data()
            session.onOutput = { output.append($0) }
            defer { runtime.close(instance.id); session.stop() }
            try session.start()
            let deadline = Date().addingTimeInterval(10)
            while session.processID != nil {
                if Date() > deadline { throw NSError(domain: "CodexTimeout", code: 1) }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            if session.state != .exited(0) { print(String(decoding: output, as: UTF8.self)) }
            try expectEqual(session.state, .exited(0))
        }
        try await run(first, using: plugin)
        let id = try store.sessionID(for: first.id, workingDirectory: root.path)
        try expectNotNil(id)
        let restarted = CodexPlugin(sessions: CodexSessionStore(directory: store.directory), executable: wrapper.path)
        let resumed = try restarted.launchConfiguration(for: first)
        try expectTrue(resumed.startupCommands[0].contains(" resume '" + id!.uuidString.lowercased() + "'"))
        try expectFalse(resumed.startupCommands[0].contains("--last"))
        try await run(first, using: restarted)
        try expectEqual(try store.sessionID(for: first.id, workingDirectory: root.path), id)
        try await run(second, using: restarted)
        try expectNotEqual(try store.sessionID(for: second.id, workingDirectory: root.path), id)
        let record = try JSONSerialization.jsonObject(with: Data(contentsOf: store.recordURL(for: first.id))) as! [String: Any]
        try expectEqual(Set(record.keys), Set(["session_id", "cwd"]))
        let attrs = try FileManager.default.attributesOfItem(atPath: store.recordURL(for: first.id).path)
        try expectEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let other = root.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let changed = AppInstance(id: first.id, appTypeID: "codex", name: "Changed",
            configuration: try CodexConfiguration(shell: "/bin/sh", workingDirectory: other.path).encoded())
        try expectFalse(try restarted.launchConfiguration(for: changed).startupCommands[0].contains(" resume "))
        try await run(changed, using: restarted)
        try expectNotEqual(try store.sessionID(for: first.id, workingDirectory: other.path), id)
        try Data("broken".utf8).write(to: store.recordURL(for: first.id))
        try expectFalse(try restarted.launchConfiguration(for: changed).startupCommands[0].contains(" resume "))
        try expectEqual(String(decoding: try Data(contentsOf: store.recordURL(for: first.id)), as: UTF8.self), "broken")
        try await run(changed, using: restarted)
        let previous = try store.sessionID(for: first.id, workingDirectory: other.path)
        try expectNotNil(previous)
        try Data().write(to: root.appendingPathComponent("reject-resume"))
        try await run(changed, using: restarted)
        let replacement = try store.sessionID(for: first.id, workingDirectory: other.path)
        try expectNotNil(replacement)
        try expectNotEqual(previous, replacement)
    }

    func testRecoversMainThreadFromBackgroundAgent() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = CodexSessionStore(directory: root.appendingPathComponent("records"), codexHome: root)
        let instance = UUID()
        let main = UUID()
        let child = UUID()
        let grandchild = UUID()

        func rollout(_ id: UUID, source: Any, cwd: String, folder: String) throws {
            let directory = root.appendingPathComponent(folder)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = directory.appendingPathComponent("rollout-fixture-" + id.uuidString.lowercased() + ".jsonl")
            let meta: [String: Any] = ["type": "session_meta", "payload": ["id": id.uuidString, "source": source, "cwd": cwd]]
            try (JSONSerialization.data(withJSONObject: meta) + Data("\n".utf8)).write(to: url)
        }
        func agent(of parent: UUID) -> [String: Any] {
            ["subagent": ["thread_spawn": ["parent_thread_id": parent.uuidString]]]
        }

        _ = try store.notificationConfiguration(for: instance)
        let record = try JSONSerialization.data(withJSONObject: ["session_id": grandchild.uuidString, "cwd": root.path])
        try record.write(to: store.recordURL(for: instance))
        try rollout(grandchild, source: agent(of: child), cwd: root.path, folder: "sessions/2026/12/03")
        try rollout(child, source: agent(of: main), cwd: root.path, folder: "sessions/2026/12/03")
        try expectNil(try store.sessionID(for: instance, workingDirectory: root.path))

        try rollout(main, source: "cli", cwd: root.path, folder: "archived_sessions")
        try expectEqual(try store.sessionID(for: instance, workingDirectory: root.path), main)
        try rollout(main, source: "cli", cwd: root.appendingPathComponent("other").path, folder: "archived_sessions")
        try expectNil(try store.sessionID(for: instance, workingDirectory: root.path))
        try rollout(main, source: agent(of: child), cwd: root.path, folder: "archived_sessions")
        try expectNil(try store.sessionID(for: instance, workingDirectory: root.path))
    }

    func testNotificationRejectsOtherEventsAndMalformedInput() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Codex notify \(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = CodexSessionStore(directory: root)
        let instance = UUID()
        let config = try store.notificationConfiguration(for: instance)
        let args = try JSONDecoder().decode([String].self, from: Data(config.dropFirst("notify=".count).utf8))
        func notify(_ payload: String) throws -> Int32 {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: args[0])
            process.arguments = Array(args.dropFirst()) + [payload]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run(); process.waitUntilExit()
            return process.terminationStatus
        }
        try expectEqual(try notify("{\"type\":\"other\"}"), 0)
        try expectNil(try store.sessionID(for: instance, workingDirectory: root.path))
        try expectNotEqual(try notify("bad JSON"), 0)
        try expectNotEqual(try notify("{\"type\":\"agent-turn-complete\"}"), 0)
        try expectNil(try store.sessionID(for: instance, workingDirectory: root.path))
    }

    static func fakeCLI(arguments: [String]) throws {
        guard arguments.contains("--no-alt-screen"), arguments.contains("--dangerously-bypass-approvals-and-sandbox"),
              let index = arguments.firstIndex(of: "-c"), index + 1 < arguments.count else {
            throw NSError(domain: "CodexFixtureArguments", code: 1)
        }
        let config = arguments[index + 1]
        guard config.hasPrefix("notify=") else { throw NSError(domain: "CodexFixtureNotify", code: 1) }
        let args = try JSONDecoder().decode([String].self, from: Data(config.dropFirst("notify=".count).utf8))
        let id = arguments.first == "resume" ? arguments[1] : UUID().uuidString.lowercased()
        let payload: [String: Any] = ["type": "agent-turn-complete", "thread-id": id,
            "cwd": FileManager.default.currentDirectoryPath, "last-assistant-message": "Do not store this text"]
        let notification = Process()
        notification.executableURL = URL(fileURLWithPath: args[0])
        notification.arguments = Array(args.dropFirst()) + [String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)]
        try notification.run(); notification.waitUntilExit()
        guard notification.terminationStatus == 0 else { throw NSError(domain: "CodexFixtureCallback", code: 1) }
    }
}
