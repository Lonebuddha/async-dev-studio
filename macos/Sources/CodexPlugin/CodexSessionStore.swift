import Foundation

/// Codex retains its own history; Studio stores only an instance's ID and folder.
public struct CodexSessionStore {
    public let directory: URL
    private let codexHome: URL

    public init(directory: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/AsyncDevStudio/CodexSessions"), codexHome: URL? = nil) {
        self.directory = directory
        let configuredHome = ProcessInfo.processInfo.environment["CODEX_HOME"].flatMap { path in
            path.hasPrefix("/") ? URL(fileURLWithPath: path, isDirectory: true) : nil
        }
        self.codexHome = codexHome ?? configuredHome ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
    }
    public func recordURL(for instance: UUID) -> URL {
        directory.appendingPathComponent(instance.uuidString).appendingPathComponent("session.json")
    }
    public func sessionID(for instance: UUID, workingDirectory: String) throws -> UUID? {
        let data: Data
        do { data = try Data(contentsOf: recordURL(for: instance)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
        guard let record = try? JSONDecoder().decode(Record.self, from: data),
              let id = UUID(uuidString: record.session_id),
              Self.matchesDirectory(record.cwd, workingDirectory) else { return nil }

        var candidate = id
        var visited: Set<UUID> = []
        while visited.insert(candidate).inserted {
            // Other Codex storage configurations may not have a local rollout.
            // In that case the CLI can still try the original, explicit ID.
            guard let metadata = rolloutMetadata(for: candidate) else { return candidate == id ? id : nil }
            guard let cwd = metadata["cwd"] as? String, Self.matchesDirectory(cwd, workingDirectory) else { return nil }
            guard let source = metadata["source"] as? [String: Any], source["subagent"] != nil else { return candidate }
            guard let child = source["subagent"] as? [String: Any],
                  let spawn = child["thread_spawn"] as? [String: Any],
                  let parent = spawn["parent_thread_id"] as? String,
                  let parentID = UUID(uuidString: parent) else { return nil }
            candidate = parentID
        }
        return nil
    }

    private func rolloutMetadata(for id: UUID) -> [String: Any]? {
        let suffix = "-" + id.uuidString.lowercased() + ".jsonl"
        for folder in ["sessions", "archived_sessions"] {
            guard let files = FileManager.default.enumerator(at: codexHome.appendingPathComponent(folder),
                includingPropertiesForKeys: [.isRegularFileKey], options: .skipsHiddenFiles) else { continue }
            for case let file as URL in files where file.lastPathComponent.lowercased().hasSuffix(suffix) {
                guard (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                      let handle = try? FileHandle(forReadingFrom: file) else { continue }
                defer { try? handle.close() }
                // The first JSONL line contains metadata. Avoid loading the conversation.
                guard let chunk = try? handle.read(upToCount: 512 * 1024),
                      let newline = chunk.firstIndex(of: 10),
                      let event = try? JSONSerialization.jsonObject(with: Data(chunk[..<newline])) as? [String: Any],
                      event["type"] as? String == "session_meta",
                      let metadata = event["payload"] as? [String: Any],
                      let storedID = metadata["id"] as? String, UUID(uuidString: storedID) == id else { continue }
                return metadata
            }
        }
        return nil
    }

    private static func matchesDirectory(_ saved: String, _ configured: String) -> Bool {
        guard saved.hasPrefix("/"), !saved.contains("\0") else { return false }
        func canonical(_ path: String) -> URL {
            URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()
        }
        return canonical(saved) == canonical(configured)
    }

    func recoveryLauncher(for instance: UUID) throws -> String {
        let script = """
        studio_cli=$1
        shift
        studio_tty=$(/bin/stty -g 2>/dev/null) || studio_tty=
        "$studio_cli" "$@"
        studio_status=$?
        # A normal exit, missing executable or signal is not a resume failure.
        if [ "$studio_status" -eq 0 ] || [ "$studio_status" -ge 126 ]; then
            exit "$studio_status"
        fi
        if [ -n "$studio_tty" ]; then /bin/stty "$studio_tty" 2>/dev/null || :; fi
        /usr/bin/printf '%s\\n' 'Codex could not resume the saved session. Starting a new session.'
        shift 2
        exec "$studio_cli" "$@"
        """
        return try writeScript(script, name: "resume.sh", for: instance).path
    }

    /// CLI -c accepts this TOML-compatible JSON array. The callback receives a
    /// JSON argument, never shell code. plutil is bundled with macOS.
    public func notificationConfiguration(for instance: UUID) throws -> String {
        let record = recordURL(for: instance)
        let folder = record.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        let command = """
        umask 077
        studio_event=$(/usr/bin/printf '%s' "$1" | /usr/bin/plutil -extract type raw -o - -) || exit 1
        [ "$studio_event" = agent-turn-complete ] || exit 0
        studio_id=$(/usr/bin/printf '%s' "$1" | /usr/bin/plutil -extract thread-id raw -o - -) || exit 1
        studio_cwd=$(/usr/bin/printf '%s' "$1" | /usr/bin/plutil -extract cwd raw -o - -) || exit 1
        studio_tmp=$(/usr/bin/mktemp \(Self.quote(folder.appendingPathComponent(".notify.XXXXXX").path))) || exit 1
        trap '/bin/rm -f "$studio_tmp"' EXIT
        /usr/bin/plutil -create xml1 "$studio_tmp" &&
        /usr/bin/plutil -insert session_id -string "$studio_id" "$studio_tmp" &&
        /usr/bin/plutil -insert cwd -string "$studio_cwd" "$studio_tmp" &&
        /usr/bin/plutil -convert json "$studio_tmp" &&
        /bin/mv -f "$studio_tmp" \(Self.quote(record.path))
        """
        // Keep the startup line below the PTY canonical-input limit.
        let script = try writeScript(command, name: "notify.sh", for: instance)
        let arguments = ["/bin/sh", script.path]
        return "notify=" + String(decoding: try JSONSerialization.data(withJSONObject: arguments,
            options: [.withoutEscapingSlashes]), as: UTF8.self)
    }
    private func writeScript(_ source: String, name: String, for instance: UUID) throws -> URL {
        let script = recordURL(for: instance).deletingLastPathComponent().appendingPathComponent(name)
        try Data(source.utf8).write(to: script, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: script.path)
        return script
    }

    public static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
    private struct Record: Decodable { let session_id: String; let cwd: String }
}
