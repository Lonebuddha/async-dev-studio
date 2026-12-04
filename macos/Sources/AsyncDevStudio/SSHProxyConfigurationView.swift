import SwiftUI
import UniformTypeIdentifiers
import StudioKernel
import SSHProxyPlugin

struct SSHProxyEditRequest: Identifiable {
    let id = UUID()
    let projectID: UUID
    let instance: AppInstance?
}

struct SSHProxyConfigurationView: View {
    let request: SSHProxyEditRequest
    let save: (String, Data) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var configuration: SSHProxyConfiguration
    @State private var sshPort: String
    @State private var remotePort: String
    @State private var localPort: String
    @State private var choosingKey = false
    @State private var error: String?

    init(request: SSHProxyEditRequest, save: @escaping (String, Data) throws -> Void) {
        self.request = request
        self.save = save
        _name = State(initialValue: request.instance?.name ?? "SSH Proxy")
        let config = request.instance.flatMap { try? JSONDecoder().decode(SSHProxyConfiguration.self, from: $0.configuration) }
            ?? SSHProxyConfiguration()
        _configuration = State(initialValue: config)
        _sshPort = State(initialValue: String(config.sshPort))
        _remotePort = State(initialValue: String(config.remotePort))
        _localPort = State(initialValue: String(config.localPort))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(request.instance == nil ? "Add SSH Proxy" : "Configure SSH Proxy")
                .font(.title2).fontWeight(.semibold)
            Form {
                TextField("Name", text: $name)
                Section("SSH connection") {
                    TextField("SSH host", text: $configuration.sshHost, prompt: Text("bastion.example.com"))
                    TextField("SSH username", text: $configuration.sshUser, prompt: Text("Use SSH config"))
                    TextField("SSH port", text: $sshPort)
                    HStack {
                        TextField("Private key", text: $configuration.identityFile, prompt: Text("Use SSH config or agent"))
                        Button("Choose…") { choosingKey = true }.accessibilityLabel("Choose private key")
                    }
                }
                Section("Port forwarding") {
                    TextField("Destination host", text: $configuration.remoteHost, prompt: Text("database.internal"))
                    TextField("Destination port", text: $remotePort)
                    TextField("Local port", text: $localPort)
                    Text("Connect your database client to 127.0.0.1 on the local port.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Toggle("Keep online", isOn: $configuration.keepOnline)
                Text("Start this proxy automatically when Async Dev Studio opens.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if request.instance != nil {
                Text("Connection settings apply the next time you start the proxy.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let error { Text(error).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(request.instance == nil ? "Add & Start" : "Save", action: submit)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24).frame(width: 540)
        .fileImporter(isPresented: $choosingKey, allowedContentTypes: [.item]) { result in
            do { configuration.identityFile = try result.get().path }
            catch { self.error = error.localizedDescription }
        }
    }

    private func submit() {
        guard let ssh = Int(sshPort), let remote = Int(remotePort), let local = Int(localPort) else {
            error = "Enter a whole number for each port."
            return
        }
        do {
            var value = configuration
            value.sshPort = ssh
            value.remotePort = remote
            value.localPort = local
            value.sshHost = value.sshHost.trimmingCharacters(in: .whitespacesAndNewlines)
            value.sshUser = value.sshUser.trimmingCharacters(in: .whitespacesAndNewlines)
            value.remoteHost = value.remoteHost.trimmingCharacters(in: .whitespacesAndNewlines)
            try save(name, value.encoded())
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}
