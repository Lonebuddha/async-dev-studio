import PullRequestsPlugin
import StudioKernel
import SwiftUI

struct PullRequestEditRequest: Identifiable {
    let id = UUID()
    let projectID: UUID
    let instance: AppInstance?
}

struct PullRequestConfigurationView: View {
    private let original: PullRequestConfiguration?
    let save: (String, PullRequestConfiguration, String?) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var provider: PullRequestProvider
    @State private var repositories: String
    @State private var email: String
    @State private var token = ""
    @State private var error: String?

    init(instance: AppInstance?, save: @escaping (String, PullRequestConfiguration, String?) throws -> Void) {
        let config = instance.flatMap { try? JSONDecoder().decode(PullRequestConfiguration.self, from: $0.configuration) }
        original = config
        self.save = save
        _name = State(initialValue: instance?.name ?? "Pull Requests")
        _provider = State(initialValue: config?.provider ?? .github)
        _repositories = State(initialValue: config?.repositories.joined(separator: "\n") ?? "")
        _email = State(initialValue: config?.email ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(original == nil ? "Add Pull Requests" : "Configure Pull Requests").font(.title2).fontWeight(.semibold)
            Form {
                TextField("Name", text: $name)
                Picker("Git service", selection: $provider) {
                    ForEach(PullRequestProvider.allCases) { Text($0.name).tag($0) }
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("Repositories")
                    TextEditor(text: $repositories)
                        .font(.system(.body, design: .monospaced))
                        .frame(height: 95)
                        .border(.quaternary)
                    Text(provider == .github ? "One owner/repository per line." : "One workspace/repository per line.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if provider == .bitbucket { TextField("Atlassian account email", text: $email) }
                SecureField("API token", text: $token, prompt: Text(original == nil ? "Required" : "Enter a new token to replace it"))
            }
            Text(provider == .github
                 ? "Use a GitHub personal access token for the selected repositories with Pull requests read and write access."
                 : "Use a Bitbucket API token with User read, Repositories read, and Pull requests read and write scopes.")
                .font(.caption).foregroundStyle(.secondary)
            if let error { Text(error).font(.callout).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(original == nil ? "Add" : "Save") { submit() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 540)
    }

    private func submit() {
        let secret = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let account = provider == .bitbucket ? email.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        if secret.isEmpty && (original?.provider != provider || original?.email != account) {
            error = "Enter an API token for this account."
            return
        }
        if secret.contains(where: \.isWhitespace) {
            error = "The API token must not contain spaces or line breaks."
            return
        }
        var seen = Set<String>()
        let repos = repositories.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
        let config = PullRequestConfiguration(provider: provider, repositories: repos, email: account,
            credentialID: secret.isEmpty ? (original?.credentialID ?? UUID()) : UUID())
        do {
            try config.validate()
            try save(name, config, secret.isEmpty ? nil : secret)
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}
