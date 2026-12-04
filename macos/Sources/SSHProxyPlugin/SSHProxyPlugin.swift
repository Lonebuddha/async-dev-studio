import Darwin
import Foundation
import StudioKernel
import TerminalPlugin

public struct SSHProxyConfiguration: Codable, Equatable {
    public var sshHost = ""
    public var sshUser = ""
    public var sshPort = 22
    public var identityFile = ""
    public var remoteHost = ""
    public var remotePort = 3306
    public var localPort = 3306
    public var keepOnline = false

    public init() {}

    public func encoded() throws -> Data {
        try validate()
        return try JSONEncoder().encode(self)
    }

    public static func decode(_ data: Data) throws -> Self {
        let configuration = try JSONDecoder().decode(Self.self, from: data)
        try configuration.validate()
        return configuration
    }

    public var identityPath: String { (identityFile as NSString).expandingTildeInPath }

    private func validate() throws {
        guard Self.validHost(sshHost), Self.validHost(remoteHost) else {
            throw TerminalError.invalidConfiguration("Enter an SSH host and a destination host, without a scheme, user, or port.")
        }
        guard sshUser.isEmpty || sshUser.range(of: #"^[a-zA-Z0-9_][a-zA-Z0-9_.@-]*$"#, options: .regularExpression) == sshUser.startIndex..<sshUser.endIndex else {
            throw TerminalError.invalidConfiguration("Enter the SSH username in its own field.")
        }
        guard [sshPort, localPort, remotePort].allSatisfy({ (1...65535).contains($0) }) else {
            throw TerminalError.invalidConfiguration("Ports must be between 1 and 65535.")
        }
        // A key can be temporarily unavailable (for example on a removable volume).
        // Let OpenSSH report its availability when the proxy connects.
        guard identityFile.isEmpty || (identityPath.hasPrefix("/") && identityPath.utf8.count <= 512
                && identityPath.rangeOfCharacter(from: .controlCharacters) == nil) else {
            throw TerminalError.invalidConfiguration("Choose an SSH private key or enter its absolute path.")
        }
    }

    private static func validHost(_ host: String) -> Bool {
        guard !host.isEmpty, host.utf8.count <= 253 else { return false }
        if host.contains(":") {
            var address = in6_addr()
            return inet_pton(AF_INET6, host, &address) == 1
        }
        return host.range(of: #"^[a-zA-Z0-9_][a-zA-Z0-9_.-]*$"#, options: .regularExpression) == host.startIndex..<host.endIndex
    }

    var arguments: [String] {
        let destination = remoteHost.contains(":") ? "[\(remoteHost)]" : remoteHost
        var args = ["-N", "-T", "-a", "-x", "-S", "none",
                    "-o", "ForkAfterAuthentication=no",
                    "-o", "ExitOnForwardFailure=yes",
                    "-o", "PermitLocalCommand=yes",
                    "-o", "LocalCommand=/usr/bin/printf 'SSH tunnel ready on 127.0.0.1:\(localPort)\\n'",
                    "-o", "ConnectTimeout=10",
                    "-o", "ConnectionAttempts=1",
                    "-o", "ServerAliveInterval=15",
                    "-o", "ServerAliveCountMax=3",
                    "-p", String(sshPort),
                    "-L", "127.0.0.1:\(localPort):\(destination):\(remotePort)"]
        if !sshUser.isEmpty { args += ["-l", sshUser] }
        if !identityFile.isEmpty { args += ["-o", "IdentitiesOnly=yes", "-i", identityPath] }
        return args + ["--", sshHost]
    }
}

public final class SSHProxyPlugin: TerminalAppPlugin {
    public static let id = "ssh-proxy"
    private let executable: String
    private let initialRetrySeconds: Int

    public convenience init() { self.init(executable: "/usr/bin/ssh", initialRetrySeconds: 2) }

    init(executable: String, initialRetrySeconds: Int) {
        self.executable = executable
        self.initialRetrySeconds = initialRetrySeconds
        super.init(id: Self.id, name: "SSH Proxy")
    }

    public override func decodeConfiguration(_ data: Data) throws -> TerminalConfiguration {
        _ = try SSHProxyConfiguration.decode(data)
        return TerminalConfiguration(shell: "/bin/sh", workingDirectory: FileManager.default.homeDirectoryForCurrentUser.path)
    }

    public override func launchConfiguration(for instance: AppInstance) throws -> TerminalConfiguration {
        let proxy = try SSHProxyConfiguration.decode(instance.configuration)
        var configuration = TerminalConfiguration(shell: "/bin/sh", workingDirectory: FileManager.default.homeDirectoryForCurrentUser.path)
        configuration.launchArguments = ["-c", retryScript(localPort: proxy.localPort), "studio-ssh-proxy", executable] + proxy.arguments
        return configuration
    }

    @MainActor
    public static func startSaved(in projects: [Project], runtime: TerminalRuntime) -> [String] {
        var errors: [String] = []
        for project in projects where !project.isArchived {
            for instance in project.instances where instance.appTypeID == Self.id {
                // Check the saved preference independently so a bad config can report an error.
                guard (try? JSONDecoder().decode(SSHProxyConfiguration.self, from: instance.configuration))?.keepOnline == true else { continue }
                do { try runtime.open(instance) }
                catch { errors.append("\(project.name) / \(instance.name) — \(error.localizedDescription)") }
            }
        }
        return errors
    }

    private func retryScript(localPort: Int) -> String {
        // Keep SSH and the retry delay in the terminal's process group. Studio
        // stops that group on tab close, explicit Stop, or application exit.
        return """
        trap 'exit 0' HUP INT TERM
        studio_delay=\(initialRetrySeconds)
        while :; do
            /usr/bin/printf '%s\\n' 'Connecting SSH proxy on 127.0.0.1:\(localPort)…'
            studio_start=$(/bin/date +%s)
            "$@"
            studio_status=$?
            if [ "$studio_status" -eq 126 ] || [ "$studio_status" -eq 127 ] || [ "$studio_status" -eq 130 ]; then exit "$studio_status"; fi
            studio_end=$(/bin/date +%s)
            if [ "$((studio_end - studio_start))" -ge 60 ]; then studio_delay=\(initialRetrySeconds); fi
            /usr/bin/printf 'SSH tunnel closed (status %s). Reconnecting in %s seconds…\\n' "$studio_status" "$studio_delay"
            /bin/sleep "$studio_delay"
            studio_delay=$((studio_delay * 2))
            if [ "$studio_delay" -gt 30 ]; then studio_delay=30; fi
        done
        """
    }
}
