import Foundation
import StudioKernel
import TerminalPlugin

public final class CodexPlugin: TerminalAppPlugin {
    public let sessions: CodexSessionStore
    private let executable: String?
    private let bundledExecutable: String
    public override var configurationSummary: String? {
        "Codex starts automatically with unrestricted permissions and resumes this instance’s conversation after its first completed response."
    }
    public convenience init(sessions: CodexSessionStore = CodexSessionStore(), executable: String? = nil) {
        self.init(sessions: sessions, executable: executable,
                  bundledExecutable: "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex")
    }

    init(sessions: CodexSessionStore, executable: String?, bundledExecutable: String) {
        self.sessions = sessions
        self.executable = executable
        self.bundledExecutable = bundledExecutable
        super.init(id: "codex", name: "Codex")
    }
    public override func decodeConfiguration(_ data: Data) throws -> TerminalConfiguration {
        try CodexConfiguration.decode(data).terminalConfiguration
    }
    public override func configurationData(shell: String, workingDirectory: String, startupCommands: [String]) throws -> Data {
        try CodexConfiguration(shell: shell, workingDirectory: workingDirectory).encoded()
    }
    public override func launchConfiguration(for instance: AppInstance) throws -> TerminalConfiguration {
        var configuration = try decodeConfiguration(instance.configuration)
        let sessionID = try sessions.sessionID(for: instance.id, workingDirectory: configuration.workingDirectory)
        let notification = try sessions.notificationConfiguration(for: instance.id)
        let cli = executable.map(CodexSessionStore.quote) ?? "\"$studio_codex\""
        var command = "exec " + cli
        if let sessionID {
            let recovery = try sessions.recoveryLauncher(for: instance.id)
            command = "exec /bin/sh " + CodexSessionStore.quote(recovery) + " " + cli
                + " resume " + CodexSessionStore.quote(sessionID.uuidString.lowercased())
        }
        command += " --no-alt-screen --dangerously-bypass-approvals-and-sandbox -c " + CodexSessionStore.quote(notification)
        if executable == nil {
            // Resolve after the interactive login shell has loaded its PATH.
            command = """
            studio_codex=$(/usr/bin/which codex 2>/dev/null) || studio_codex=\(CodexSessionStore.quote(bundledExecutable))
            if [ ! -x "$studio_codex" ]; then
                /usr/bin/printf '%s\\n' 'Codex CLI was not found. Install it or add it to your shell PATH.' >&2
                exit 127
            fi
            \(command)
            """
        }
        configuration.startupCommands = [command]
        return configuration
    }
}
