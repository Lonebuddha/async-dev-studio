import AppKit
import SwiftUI
import StudioKernel
import StudioPresentation
import TerminalPlugin
import ClaudePlugin
import CodexPlugin
import BrowserPlugin
import TeamsPlugin
import EditorPlugin
import ImagePlugin
import PullRequestsPlugin
import StudioPlatform
import SSHProxyPlugin

@main
struct AsyncDevStudioApp: App {
    @NSApplicationDelegateAdaptor(ApplicationDelegate.self) private var delegate
    @StateObject private var application = ApplicationModel()
    @StateObject private var updates = ApplicationUpdates()
    @AppStorage("showArchivedProjects") private var showArchivedProjects = false
    @AppStorage(AppCredentialStore.localStoragePreference) private var usesLocalCredentialStorage = false

    var body: some Scene {
        WindowGroup("Async Dev Studio") {
            VStack(spacing: 0) {
                if let pending = updates.pending {
                    HStack {
                        Text("Update ready (\(pending.label))")
                        Spacer()
                        Button("Install Update & Restart") { delegate.installUpdate() }
                    }.padding(10)
                    Divider()
                }
                if let workspace = application.workspace {
                    WorkspaceView(model: workspace, terminals: application.terminals, browsers: application.browsers, editors: application.editors, images: application.images)
                        .onAppear { delegate.workspace = workspace }
                        .onChange(of: showArchivedProjects, initial: true) { _, value in
                            workspace.showArchivedProjects = value
                        }
                } else {
                    VStack(spacing: 16) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.largeTitle)
                        Text("Couldn’t open projects").font(.title2)
                        Text(application.startupError ?? "Please try again.")
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                        Button("Try Again", action: application.load)
                    }
                    .padding(32)
                }
            }
            .frame(minWidth: 700, minHeight: 440)
            .onAppear { delegate.terminals = application.terminals; delegate.browsers = application.browsers; delegate.editors = application.editors; delegate.workspace = application.workspace; delegate.updates = updates }
            .onReceive(Timer.publish(every: 3, on: .main, in: .common).autoconnect()) { _ in updates.refresh() }
            .alert("Application update", isPresented: Binding(get: { updates.failure != nil }, set: { if !$0 { updates.dismissFailure() } })) {
                Button("OK") { updates.dismissFailure() }
            } message: { Text(updates.failure ?? "") }
            .alert("Couldn’t start an SSH proxy", isPresented: Binding(
                get: { application.proxyStartupError != nil },
                set: { if !$0 { application.proxyStartupError = nil } }
            )) {
                Button("OK") { application.proxyStartupError = nil }
            } message: { Text(application.proxyStartupError ?? "") }
        }
        .defaultSize(width: 960, height: 640)
        .windowToolbarStyle(.unified(showsTitle: false))
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About Async Dev Studio") {
                    let build = ApplicationBuild()
                    NSApplication.shared.orderFrontStandardAboutPanel(options: [
                        .applicationName: "Async Dev Studio",
                        .applicationVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Development",
                        .version: build.label
                    ])
                }
            }
            CommandGroup(replacing: .newItem) {
                Button("New Project…") { application.workspace?.beginCreatingProject() }
                    .keyboardShortcut("n")
                    .disabled(application.workspace == nil)
                Button("Restart", action: delegate.restart)
                Button("Install Update & Restart", action: delegate.installUpdate)
                    .disabled(updates.pending == nil)
                Button(usesLocalCredentialStorage ? "Local Credential Storage Enabled" : "Use Local Credential Storage…") {
                    enableLocalCredentialStorage()
                }
                .disabled(usesLocalCredentialStorage)
                Divider()
                Toggle("Show Archived Project", isOn: $showArchivedProjects)
            }
        }
    }

    @MainActor private func enableLocalCredentialStorage() {
        let alert = NSAlert()
        alert.messageText = "Use Local Credential Storage?"
        alert.informativeText = """
        Studio will store Pull Requests tokens and browser sessions in unencrypted files in your Library’s Application Support folder. Other apps running under your macOS account can read them.

        You may need to allow one final Keychain request for each existing credential.
        """
        alert.addButton(withTitle: "Use Local Storage")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn { usesLocalCredentialStorage = true }
    }
}

@MainActor
final class ApplicationDelegate: NSObject, NSApplicationDelegate {
    var terminals: TerminalRuntime?
    var browsers: BrowserRuntime?
    var editors: EditorRuntime?
    var workspace: WorkspaceModel?
    var updates: ApplicationUpdates?
    private let restartCoordinator = RestartCoordinator()
    private var terminationInProgress = false

    func restart() {
        guard !terminationInProgress, workspace?.isDeletingProject != true else { return }
        restartCoordinator.request()
        NSApplication.shared.terminate(nil)
    }

    func installUpdate() {
        guard !terminationInProgress, workspace?.isDeletingProject != true, let updates else { return }
        do {
            let others = NSWorkspace.shared.runningApplications.filter {
                $0.bundleIdentifier == "dev.asyncstudio.macos" && $0.processIdentifier != ProcessInfo.processInfo.processIdentifier
            }
            guard others.isEmpty else { throw ApplicationUpdateError.failed("Close other copies of Async Dev Studio before installing the update.") }
            try updates.requestInstallation()
            restartCoordinator.cancel()
            NSApplication.shared.terminate(nil)
        } catch {
            let alert = NSAlert(); alert.messageText = "Couldn’t prepare the update"
            alert.informativeText = error.localizedDescription
            alert.addButton(withTitle: "OK"); alert.runModal()
        }
    }

    private func cancelTermination() -> NSApplication.TerminateReply {
        restartCoordinator.cancel()
        updates?.cancelInstallation()
        terminationInProgress = false
        workspace?.isTerminating = false
        return .terminateCancel
    }

    private func completeTermination() -> Bool {
        let installingUpdate = updates?.isRequested == true
        guard installingUpdate || restartCoordinator.isRequested else { return true }
        do {
            if installingUpdate {
                try updates?.scheduleIfRequested(afterExitOf: ProcessInfo.processInfo.processIdentifier)
                return true
            }
            try restartCoordinator.scheduleIfRequested(target: RestartTarget.current(), processID: ProcessInfo.processInfo.processIdentifier)
            return true
        } catch {
            _ = cancelTermination()
            let alert = NSAlert()
            alert.messageText = installingUpdate ? "Couldn’t install the update" : "Couldn’t restart the application"
            alert.informativeText = error.localizedDescription + "\nThe application will remain open."
            alert.addButton(withTitle: "OK")
            alert.runModal()
            return false
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if workspace?.isDeletingProject == true {
            restartCoordinator.cancel()
            updates?.cancelInstallation()
            NSSound.beep()
            return .terminateCancel
        }
        guard !terminationInProgress else { return .terminateLater }
        terminationInProgress = true
        workspace?.isTerminating = true
        do {
            guard try editors?.approveQuit() ?? true else { return cancelTermination() }
        } catch {
            let alert = NSAlert(); alert.messageText = "Couldn’t save editor changes"
            alert.informativeText = error.localizedDescription; alert.addButton(withTitle: "OK"); alert.runModal()
            return cancelTermination()
        }
        if let terminals, terminals.hasRunningSessions {
            let alert = NSAlert()
            alert.messageText = "Quit and stop running terminals?"
            alert.informativeText = "Shells and their running commands will stop. Browser logins and saved configurations will be kept."
            alert.addButton(withTitle: "Quit and Stop")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return cancelTermination() }
        }
        guard terminals?.hasRunningSessions == true || browsers?.controllers.isEmpty == false else {
            return completeTermination() ? .terminateNow : .terminateCancel
        }
        Task { @MainActor in
            do {
                try await browsers?.prepareToQuit()
                terminals?.stopAll()
                while terminals?.hasRunningSessions == true {
                    try? await Task.sleep(nanoseconds: 20_000_000)
                }
                sender.reply(toApplicationShouldTerminate: completeTermination())
            } catch {
                let alert = NSAlert()
                alert.messageText = "Couldn’t save browser login state"
                alert.informativeText = error.localizedDescription + "\nThe application will remain open. Resolve the problem and try quitting again."
                alert.addButton(withTitle: "OK")
                alert.runModal()
                _ = cancelTermination()
                sender.reply(toApplicationShouldTerminate: false)
            }
        }
        return .terminateLater
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@MainActor
final class ApplicationModel: ObservableObject {
    let terminals = TerminalRuntime(plugins: [TerminalPlugin(), ClaudePlugin(), CodexPlugin(), SSHProxyPlugin()])
    let editors = EditorRuntime()
    let images = ImageRuntime()
    let browsers = BrowserRuntime(directory: FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/AsyncDevStudio/BrowserNavigation"), plugins: [BrowserPlugin(), TeamsPlugin()])
    @Published private(set) var workspace: WorkspaceModel?
    @Published private(set) var startupError: String?
    @Published var proxyStartupError: String?

    init() { load() }

    func load() {
        do {
            let base = try FileManager.default.url(
                for: .applicationSupportDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            )
            let file = base.appendingPathComponent("AsyncDevStudio/projects.json")
            let plugins = PluginRegistry()
            try plugins.register(TerminalPlugin())
            try plugins.register(ClaudePlugin())
            try plugins.register(CodexPlugin())
            try plugins.register(SSHProxyPlugin())
            try plugins.register(BrowserPlugin())
            try plugins.register(TeamsPlugin())
            try plugins.register(EditorPlugin())
            try plugins.register(ImagePlugin())
            try plugins.register(PullRequestsPlugin())
            let model = WorkspaceModel(kernel: try ProjectKernel(store: JSONProjectStore(fileURL: file), plugins: plugins))
            workspace = model
            startupError = nil
            let failures = SSHProxyPlugin.startSaved(in: model.projects, runtime: terminals)
            proxyStartupError = failures.isEmpty ? nil : failures.joined(separator: "\n")
        } catch {
            workspace = nil
            startupError = error.localizedDescription
        }
    }
}

struct WorkspaceView: View {
    @ObservedObject var model: WorkspaceModel
    @ObservedObject var terminals: TerminalRuntime
    @ObservedObject var browsers: BrowserRuntime
    @ObservedObject var editors: EditorRuntime
    @ObservedObject var images: ImageRuntime
    @State private var editing: TerminalEditRequest?
    @State private var editingSSHProxy: SSHProxyEditRequest?
    @State private var editingBrowser: BrowserEditRequest?
    @State private var editingEditor: EditorEditRequest?
    @State private var editingImage: ImageEditRequest?
    @State private var editingPullRequests: PullRequestEditRequest?
    @State private var actionError: String?
    @State private var renamingProject: Project?

    var body: some View {
        NavigationSplitView {
            List {
                Section("Projects") {
                    ForEach(model.visibleProjects) { project in
                        DisclosureGroup {
                            ForEach(project.instances) { instance in
                                Button { open(instance) } label: {
                                    Label { Text(instance.name) } icon: { instanceIcon(instance) }
                                        .foregroundStyle(model.selectedProjectID == project.id && model.selectedInstanceID == instance.id ? Color.accentColor : Color.primary)
                                }
                                .buttonStyle(.plain)
                                .contextMenu {
                                    Button("Open") { open(instance) }
                                    if instance.appTypeID == SSHProxyPlugin.id, terminals.controllers[instance.id]?.session.processID != nil {
                                        Button("Stop…") { stop(instance) }
                                    }
                                    Button("Configure…") { configure(instance, projectID: project.id) }
                                    Button("Delete…", role: .destructive) { delete(instance) }
                                }
                            }
                        } label: {
                            Button {
                                model.selectedProjectID = project.id
                            } label: {
                                Label(project.name, systemImage: project.isArchived ? "archivebox" : "folder")
                                    .foregroundStyle(model.selectedProjectID == project.id ? Color.accentColor : Color.primary)
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button("Rename…") { renamingProject = project }
                                Button(project.isArchived ? "Restore" : "Archive") {
                                    do { try model.setProjectArchived(id: project.id, archived: !project.isArchived) }
                                    catch { actionError = error.localizedDescription }
                                }
                                Divider()
                                Button("Add Terminal…") { editing = TerminalEditRequest(projectID: project.id, instance: nil) }
                                Button("Add Claude…") { editing = TerminalEditRequest(projectID: project.id, instance: nil, plugin: ClaudePlugin()) }
                                Button("Add Codex…") { editing = TerminalEditRequest(projectID: project.id, instance: nil, plugin: CodexPlugin()) }
                                Button("Add SSH Proxy…") { editingSSHProxy = SSHProxyEditRequest(projectID: project.id, instance: nil) }
                                Button("Add Browser…") { editingBrowser = BrowserEditRequest(projectID: project.id, instance: nil) }
                                Button("Add Teams…") { editingBrowser = BrowserEditRequest(projectID: project.id, instance: nil, plugin: TeamsPlugin()) }
                                Button("Add Text Editor…") { editingEditor = EditorEditRequest(projectID: project.id, instance: nil) }
                                Button("Add Image Viewer…") { editingImage = ImageEditRequest(projectID: project.id, instance: nil) }
                                Button("Add Pull Requests…") { editingPullRequests = PullRequestEditRequest(projectID: project.id, instance: nil) }
                                Divider()
                                Button("Delete…", role: .destructive) { deleteProject(project) }
                            }
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                MemoryUsageLabel()
                    .background(.bar)
            }
            .navigationSplitViewColumnWidth(min: 210, ideal: 270)
        } detail: {
            if let project = model.selectedProject {
                VStack(spacing: 0) {
                    if !model.openInstances.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 4) {
                                ForEach(model.openInstances) { instance in
                                    HStack(spacing: 8) {
                                        Button(instance.name) { model.openInstance(instance.id) }.buttonStyle(.plain)
                                        Button { close(instance) } label: { Image(systemName: "xmark").font(.caption) }
                                            .buttonStyle(.plain).help(browsers.plugin(for: instance.appTypeID) != nil ? "Close browser and keep login profile" : (instance.appTypeID == "editor" ? "Close editor" : (instance.appTypeID == "images" ? "Close image viewer" : (instance.appTypeID == PullRequestsPlugin.id ? "Close pull requests" : "Close and stop terminal"))))
                                    }
                                    .padding(10)
                                    .background(model.selectedInstanceID == instance.id ? Color.accentColor.opacity(0.16) : Color.clear)
                                    .clipShape(RoundedRectangle(cornerRadius: 6))
                                    .contextMenu {
                                        if project.instances.contains(where: { $0.id == instance.id }) {
                                            Button("Configure…") { configure(instance, projectID: project.id) }
                                        }
                                        if terminals.plugin(for: instance.appTypeID) != nil { Button("Stop…") { stop(instance) } }
                                    }
                                }
                            }
                            .padding(6)
                        }
                        Divider()
                    }
                    if let id = model.selectedInstanceID, let controller = terminals.controllers[id] {
                        TerminalPane(controller: controller) { openTerminalFile($0, in: project.id) }.id(id)
                    } else if let id = model.selectedInstanceID, let controller = browsers.controllers[id] {
                        BrowserPane(controller: controller).id(id)
                    } else if let id = model.selectedInstanceID, let workspace = images.controllers[id] {
                        ImagePane(workspace: workspace).id(id)
                    } else if let id = model.selectedInstanceID, let workspace = editors.controllers[id] {
                        EditorPane(workspace: workspace).id(id)
                    } else if let id = model.selectedInstanceID,
                              let instance = model.openInstances.first(where: { $0.id == id && $0.appTypeID == PullRequestsPlugin.id }) {
                        PullRequestPane(instance: instance).id(instance.id.uuidString + instance.configuration.base64EncodedString())
                    } else {
                        VStack(spacing: 16) {
                            Image(systemName: "folder").font(.system(size: 44)).foregroundStyle(.secondary)
                            Text(project.name).font(.largeTitle).textSelection(.enabled)
                            VStack(spacing: 8) {
                                HStack {
                                    Button("Add Terminal…") { editing = TerminalEditRequest(projectID: project.id, instance: nil) }
                                    Button("Add Claude…") { editing = TerminalEditRequest(projectID: project.id, instance: nil, plugin: ClaudePlugin()) }
                                    Button("Add Codex…") { editing = TerminalEditRequest(projectID: project.id, instance: nil, plugin: CodexPlugin()) }
                                    Button("Add Browser…") { editingBrowser = BrowserEditRequest(projectID: project.id, instance: nil) }
                                }
                                HStack {
                                    Button("Add SSH Proxy…") { editingSSHProxy = SSHProxyEditRequest(projectID: project.id, instance: nil) }
                                    Button("Add Teams…") { editingBrowser = BrowserEditRequest(projectID: project.id, instance: nil, plugin: TeamsPlugin()) }
                                    Button("Add Text Editor…") { editingEditor = EditorEditRequest(projectID: project.id, instance: nil) }
                                    Button("Add Image Viewer…") { editingImage = ImageEditRequest(projectID: project.id, instance: nil) }
                                    Button("Add Pull Requests…") { editingPullRequests = PullRequestEditRequest(projectID: project.id, instance: nil) }
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            } else {
                VStack(spacing: 16) {
                    Image(systemName: "folder.badge.plus").font(.system(size: 44)).foregroundStyle(.secondary)
                    Text(model.projects.isEmpty ? "Create your first project" : (model.visibleProjects.isEmpty ? "All projects are archived" : "Select a project")).font(.title2)
                    if !model.projects.isEmpty && model.visibleProjects.isEmpty {
                        Text("Choose File → Show Archived Project to view them.").foregroundStyle(.secondary)
                    }
                    Button("Create Project", action: model.beginCreatingProject).buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle(model.selectedProject?.name ?? "Async Dev Studio")
        .toolbar {
            ToolbarItem(placement: .principal) {
                Text(model.selectedProject?.name ?? "Async Dev Studio")
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(model.selectedProject?.name ?? "Async Dev Studio")
                    .accessibilityAddTraits(.isHeader)
            }
            ToolbarItemGroup(placement: .primaryAction) {
                Button(action: model.beginCreatingProject) { Label("Create Project", systemImage: "plus") }
                    .help("Create a project (⌘N)")
                Button {
                    if let id = model.selectedProjectID { editing = TerminalEditRequest(projectID: id, instance: nil) }
                } label: { Label("Add Terminal", systemImage: "terminal") }
                    .disabled(model.selectedProjectID == nil)
                Button {
                    if let id = model.selectedProjectID { editing = TerminalEditRequest(projectID: id, instance: nil, plugin: ClaudePlugin()) }
                } label: { Label("Add Claude", systemImage: "sparkles") }
                    .disabled(model.selectedProjectID == nil)
                Button {
                    if let id = model.selectedProjectID { editing = TerminalEditRequest(projectID: id, instance: nil, plugin: CodexPlugin()) }
                } label: { Label("Add Codex", systemImage: "chevron.left.forwardslash.chevron.right") }
                    .disabled(model.selectedProjectID == nil)
                Button {
                    if let id = model.selectedProjectID { editingSSHProxy = SSHProxyEditRequest(projectID: id, instance: nil) }
                } label: { Label("Add SSH Proxy", systemImage: "lock.shield") }
                    .disabled(model.selectedProjectID == nil)
                Button {
                    if let id = model.selectedProjectID { editingBrowser = BrowserEditRequest(projectID: id, instance: nil) }
                } label: { Label("Add Browser", systemImage: "globe") }
                    .disabled(model.selectedProjectID == nil)
                Button {
                    if let id = model.selectedProjectID { editingBrowser = BrowserEditRequest(projectID: id, instance: nil, plugin: TeamsPlugin()) }
                } label: { Label { Text("Add Teams") } icon: { TeamsIcon() } }
                    .disabled(model.selectedProjectID == nil)
                Button {
                    if let id = model.selectedProjectID { editingEditor = EditorEditRequest(projectID: id, instance: nil) }
                } label: { Label("Add Text Editor", systemImage: "doc.text") }
                    .disabled(model.selectedProjectID == nil)
                Button {
                    if let id = model.selectedProjectID { editingImage = ImageEditRequest(projectID: id, instance: nil) }
                } label: { Label("Add Image Viewer", systemImage: "photo.on.rectangle") }
                    .disabled(model.selectedProjectID == nil)
                Button {
                    if let id = model.selectedProjectID { editingPullRequests = PullRequestEditRequest(projectID: id, instance: nil) }
                } label: { Label("Add Pull Requests", systemImage: "arrow.triangle.branch") }
                    .disabled(model.selectedProjectID == nil)
            }
        }
        .disabled(model.isDeletingProject || model.isTerminating)
        .overlay {
            if model.isDeletingProject {
                ProgressView("Deleting project…")
                    .padding(24)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .sheet(item: $renamingProject) { project in
            RenameProjectView(model: model, project: project)
        }
        .sheet(isPresented: $model.isCreatingProject, onDismiss: model.cancelCreatingProject) {
            CreateProjectView(model: model)
        }
        .sheet(item: $editing) { request in
            TerminalConfigurationView(request: request, defaultFolder: defaultFolder(for: request.projectID)) { name, data in
                if let instance = request.instance {
                    try model.updateInstance(id: instance.id, name: name, configuration: data)
                    try terminals.configure(AppInstance(id: instance.id, appTypeID: instance.appTypeID, name: name, configuration: data))
                } else {
                    _ = try model.createInstance(projectID: request.projectID, appTypeID: request.plugin.descriptor.id, name: name, configuration: data)
                }
            }
        }
        .sheet(item: $editingSSHProxy) { request in
            SSHProxyConfigurationView(request: request) { name, data in
                if let instance = request.instance {
                    try model.updateInstance(id: instance.id, name: name, configuration: data)
                    try terminals.configure(AppInstance(id: instance.id, appTypeID: instance.appTypeID, name: name, configuration: data))
                } else {
                    let instance = try model.createInstance(projectID: request.projectID, appTypeID: SSHProxyPlugin.id, name: name, configuration: data)
                    open(instance)
                }
            }
        }
        .sheet(item: $editingBrowser) { request in
            BrowserConfigurationView(request: request) { name, configuration in
                if let instance = request.instance {
                    try model.updateInstance(id: instance.id, name: name, configuration: configuration.encoded())
                } else {
                    _ = try model.createInstance(projectID: request.projectID, appTypeID: request.plugin.descriptor.id, name: name, configuration: configuration.encoded())
                }
            }
        }
        .sheet(item: $editingPullRequests) { request in
            PullRequestConfigurationView(instance: request.instance) { name, configuration, token in
                try savePullRequests(request, name: name, configuration: configuration, token: token)
            }
        }
        .sheet(item: $editingImage) { request in
            ImageConfigurationView(request: request, defaultFolder: defaultFolder(for: request.projectID)) { name, configuration in
                if let instance = request.instance {
                    let folder = URL(fileURLWithPath: configuration.folder).standardizedFileURL.resolvingSymlinksInPath()
                    let changingFolder = images.controllers[instance.id].map { $0.root != folder } ?? false
                    try model.updateInstance(id: instance.id, name: name, configuration: configuration.encoded())
                    if changingFolder { images.close(instance.id); model.closeInstance(instance.id) }
                } else {
                    _ = try model.createInstance(projectID: request.projectID, appTypeID: "images", name: name, configuration: configuration.encoded())
                }
            }
        }
        .sheet(item: $editingEditor) { request in
            EditorConfigurationView(request: request, defaultFolder: defaultFolder(for: request.projectID)) { name, configuration in
                if let instance = request.instance {
                    let folder = URL(fileURLWithPath: configuration.folder).standardizedFileURL.resolvingSymlinksInPath()
                    let changingFolder = editors.controllers[instance.id].map { $0.root != folder } ?? false
                    if changingFolder, try !editors.approveClose(instance.id) { throw EditorActionCancelled() }
                    try model.updateInstance(id: instance.id, name: name, configuration: configuration.encoded())
                    if changingFolder { editors.closeApproved(instance.id); model.closeInstance(instance.id) }
                } else {
                    _ = try model.createInstance(projectID: request.projectID, appTypeID: "editor", name: name, configuration: configuration.encoded())
                }
            }
        }
        .alert("Couldn’t complete action", isPresented: Binding(get: { actionError != nil }, set: { if !$0 { actionError = nil } })) {
            Button("OK") { actionError = nil }
        } message: { Text(actionError ?? "") }
    }

    private func defaultFolder(for projectID: UUID) -> String? {
        model.projects.first { $0.id == projectID }?.defaultFolder
    }

    private func deleteProject(_ project: Project) {
        guard !model.isDeletingProject, !model.isTerminating else { return }
        let instances = model.instances(in: project)
        let running = project.instances.filter { terminals.controllers[$0.id]?.session.processID != nil }
        let alert = NSAlert()
        alert.messageText = "Delete \(project.name)?"
        var detail = "This removes the project and its \(project.instances.count) instance definitions, including saved browser profiles and remembered logins. Source files and editor folders will be kept."
        if !running.isEmpty {
            detail += "\n\nRunning terminals will stop: " + running.map(\.name).joined(separator: ", ") + "."
        }
        detail += "\n\nYou’ll be asked to save any modified editor files."
        alert.informativeText = detail
        alert.addButton(withTitle: running.isEmpty ? "Delete" : "Delete and Stop")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        model.isDeletingProject = true
        Task { @MainActor in
            defer { model.isDeletingProject = false }
            do {
                // Approval does not discard buffers or stop resources before storage commits.
                for instance in instances where instance.appTypeID == "editor" {
                    guard try editors.approveClose(instance.id) else { return }
                }
                for instance in project.instances where browsers.plugin(for: instance.appTypeID) != nil {
                    try await browsers.controllers[instance.id]?.checkpoint()
                }
                let terminalControllers = project.instances.compactMap { terminals.controllers[$0.id] }
                try model.deleteProject(id: project.id)
                for instance in instances {
                    if instance.appTypeID == "editor" { editors.closeApproved(instance.id) }
                    if instance.appTypeID == "images" { images.close(instance.id) }
                    if terminals.plugin(for: instance.appTypeID) != nil { terminals.close(instance.id) }
                }
                var cleanupErrors: [String] = []
                for instance in instances where instance.appTypeID == PullRequestsPlugin.id {
                    do { try removePullRequestCredentials(instance) }
                    catch { cleanupErrors.append(instance.name + ": " + error.localizedDescription) }
                }
                for instance in project.instances where browsers.plugin(for: instance.appTypeID) != nil {
                    do { try await browsers.deleteProfile(instance.id) }
                    catch { cleanupErrors.append(instance.name + ": " + error.localizedDescription) }
                }
                for controller in terminalControllers {
                    while controller.session.processID != nil { try? await Task.sleep(nanoseconds: 20_000_000) }
                }
                if !cleanupErrors.isEmpty {
                    actionError = "The project was deleted, but some saved credentials or browser data could not be removed.\n" + cleanupErrors.joined(separator: "\n")
                }
            } catch { actionError = error.localizedDescription }
        }
    }

    @ViewBuilder private func instanceIcon(_ instance: AppInstance) -> some View {
        switch instance.appTypeID {
        case "terminal": Image(systemName: "terminal")
        case "claude": Image(systemName: "sparkles")
        case SSHProxyPlugin.id: Image(systemName: "lock.shield")
        case "codex": Image(systemName: "chevron.left.forwardslash.chevron.right")
        case "browser": Image(systemName: "globe")
        case "teams": TeamsIcon()
        case "editor": Image(systemName: "doc.text")
        case "images": Image(systemName: "photo.on.rectangle")
        case PullRequestsPlugin.id: Image(systemName: "arrow.triangle.branch")
        default: Image(systemName: "app")
        }
    }

    private func open(_ instance: AppInstance) {
        do {
            if browsers.plugin(for: instance.appTypeID) != nil { try browsers.open(instance) }
            else if instance.appTypeID == "editor" { try editors.open(instance) }
            else if instance.appTypeID == "images" { try images.open(instance) }
            else if instance.appTypeID != PullRequestsPlugin.id { try terminals.open(instance) }
            model.openInstance(instance.id)
        } catch { actionError = error.localizedDescription }
    }

    private func openTerminalFile(_ url: URL, in projectID: UUID) {
        guard !model.isDeletingProject, !model.isTerminating,
              let project = model.visibleProjects.first(where: { $0.id == projectID }) else { return }
        do {
            let file = url.standardizedFileURL.resolvingSymlinksInPath()
            guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw CocoaError(.fileReadUnknown, userInfo: [NSLocalizedDescriptionKey: "The link must point to a local file."])
            }
            let isImage = file.pathExtension.lowercased() != "pdf" && ImageFileSystem.supportsImage(file)
            let type = isImage ? ImagePlugin().descriptor : EditorPlugin().descriptor
            let candidates = model.instances(in: project).filter { $0.appTypeID == type.id }
            let instance = candidates.first { instance in
                if isImage {
                    guard let images = images.controllers[instance.id] else { return false }
                    return (try? images.files.contained(file)) != nil
                }
                return editors.controllers[instance.id]?.documents.contains { $0.url == file } ?? false
            } ?? candidates.first { instance in
                let folder = isImage ? (try? ImageConfiguration.decode(instance.configuration).folder)
                    : (try? EditorConfiguration.decode(instance.configuration).folder)
                guard let folder else { return false }
                let root = URL(fileURLWithPath: folder, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath().path
                return file.path.hasPrefix(root == "/" ? "/" : root + "/")
            }
            let target: AppInstance
            if let instance {
                target = instance
            } else {
                let folder = file.deletingLastPathComponent().path
                let configuration = isImage ? try ImageConfiguration(folder: folder).encoded()
                    : try EditorConfiguration(folder: folder).encoded()
                target = AppInstance(appTypeID: type.id, name: type.name, configuration: configuration)
            }

            if isImage {
                let alreadyOpen = images.controllers[target.id] != nil
                do {
                    try images.open(target)
                    try images.controllers[target.id]?.openImage(file)
                } catch {
                    if !alreadyOpen { images.close(target.id) }
                    throw error
                }
            } else {
                let alreadyOpen = editors.controllers[target.id] != nil
                do {
                    try editors.open(target)
                    try editors.controllers[target.id]?.openFile(file)
                } catch {
                    if !alreadyOpen { editors.closeApproved(target.id) }
                    throw error
                }
            }
            if instance == nil { model.openTemporaryInstance(target, projectID: projectID) }
            else { model.openInstance(target.id) }
        } catch { actionError = "Couldn’t open \(url.lastPathComponent). \(error.localizedDescription)" }
    }

    private func savePullRequests(_ request: PullRequestEditRequest, name: String,
                                  configuration: PullRequestConfiguration, token: String?) throws {
        let vault = PullRequestCredentials()
        if let token { try vault.save(token, for: configuration.credentialID) }
        do {
            let data = try JSONEncoder().encode(configuration)
            if let instance = request.instance {
                try model.updateInstance(id: instance.id, name: name, configuration: data)
            } else {
                let instance = try model.createInstance(projectID: request.projectID, appTypeID: PullRequestsPlugin.id,
                                                        name: name, configuration: data)
                open(instance)
            }
        } catch {
            if token != nil { try? vault.delete(configuration.credentialID) }
            throw error
        }
        if token != nil, let instance = request.instance {
            do { try removePullRequestCredentials(instance) }
            catch { actionError = error.localizedDescription }
        }
    }

    private func removePullRequestCredentials(_ instance: AppInstance) throws {
        let config = try JSONDecoder().decode(PullRequestConfiguration.self, from: instance.configuration)
        try PullRequestCredentials().delete(config.credentialID)
    }

    private func configure(_ instance: AppInstance, projectID: UUID) {
        if let plugin = browsers.plugin(for: instance.appTypeID) { editingBrowser = BrowserEditRequest(projectID: projectID, instance: instance, plugin: plugin) }
        else if instance.appTypeID == "editor" { editingEditor = EditorEditRequest(projectID: projectID, instance: instance) }
        else if instance.appTypeID == "images" { editingImage = ImageEditRequest(projectID: projectID, instance: instance) }
        else if instance.appTypeID == PullRequestsPlugin.id { editingPullRequests = PullRequestEditRequest(projectID: projectID, instance: instance) }
        else if instance.appTypeID == SSHProxyPlugin.id { editingSSHProxy = SSHProxyEditRequest(projectID: projectID, instance: instance) }
        else if let plugin = terminals.plugin(for: instance.appTypeID) { editing = TerminalEditRequest(projectID: projectID, instance: instance, plugin: plugin) }
    }
    private func confirmStop(_ instance: AppInstance, title: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = instance.appTypeID == SSHProxyPlugin.id
            ? "This will disconnect the SSH tunnel and stop its retries."
            : "This will stop the shell and its running commands."
        alert.addButton(withTitle: "Stop")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }
    private func close(_ instance: AppInstance) {
        if instance.appTypeID == "images" { images.close(instance.id); model.closeInstance(instance.id); return }
        if instance.appTypeID == "editor" {
            do {
                guard try editors.approveClose(instance.id) else { return }
                editors.closeApproved(instance.id); model.closeInstance(instance.id)
            } catch { actionError = error.localizedDescription }
            return
        }
        if browsers.plugin(for: instance.appTypeID) != nil {
            Task { @MainActor in
                do { try await browsers.close(instance.id); model.closeInstance(instance.id) }
                catch { actionError = error.localizedDescription }
            }
            return
        }
        if terminals.controllers[instance.id]?.session.processID != nil && !confirmStop(instance, title: "Close \(instance.name)?") { return }
        terminals.close(instance.id)
        model.closeInstance(instance.id)
    }
    private func stop(_ instance: AppInstance) {
        guard let controller = terminals.controllers[instance.id], controller.session.processID != nil else { return }
        if confirmStop(instance, title: "Stop \(instance.name)?") { controller.session.stop() }
    }
    private func delete(_ instance: AppInstance) {
        let alert = NSAlert()
        alert.messageText = "Delete \(instance.name)?"
        alert.informativeText = browsers.plugin(for: instance.appTypeID) != nil
            ? "Its saved configuration, browser profile, and remembered logins will be removed."
            : (instance.appTypeID == PullRequestsPlugin.id ? "Its saved configuration and API token will be removed."
            : (["editor", "images"].contains(instance.appTypeID) ? "Its saved configuration will be deleted. Files in its folder will be kept." : "Its saved configuration will be deleted and any running shell will stop."))
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        if instance.appTypeID == PullRequestsPlugin.id {
            do {
                try model.deleteInstance(id: instance.id)
                try removePullRequestCredentials(instance)
            } catch { actionError = error.localizedDescription }
        } else if instance.appTypeID == "images" {
            do { try model.deleteInstance(id: instance.id); images.close(instance.id) }
            catch { actionError = error.localizedDescription }
        } else if instance.appTypeID == "editor" {
            do {
                guard try editors.approveClose(instance.id) else { return }
                try model.deleteInstance(id: instance.id); editors.closeApproved(instance.id)
            } catch { actionError = error.localizedDescription }
        } else if browsers.plugin(for: instance.appTypeID) != nil {
            Task { @MainActor in
                do {
                    try model.deleteInstance(id: instance.id)
                    do { try await browsers.deleteProfile(instance.id) }
                    catch { actionError = "The browser definition was deleted, but its saved profile could not be fully removed: " + error.localizedDescription }
                } catch { actionError = error.localizedDescription }
            }
        } else {
            do { try model.deleteInstance(id: instance.id); terminals.close(instance.id) }
            catch { actionError = error.localizedDescription }
        }
    }
}

struct CreateProjectView: View {
    @ObservedObject var model: WorkspaceModel
    @FocusState private var nameIsFocused: Bool
    @State private var pickerError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Create Project").font(.title2).fontWeight(.semibold)
            Form {
                TextField("Project name", text: $model.draftName)
                    .focused($nameIsFocused)
                    .onSubmit(model.createProject)
                    .accessibilityIdentifier("projectName")
                HStack {
                    TextField("Default folder", text: $model.draftDefaultFolder, prompt: Text("Optional"))
                        .accessibilityIdentifier("projectDefaultFolder")
                    DirectoryPickerButton(path: $model.draftDefaultFolder, canCreateDirectories: true) { pickerError = $0 }
                }
            }
            if let error = model.creationError ?? pickerError {
                Text(error).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("creationError")
            }
            HStack {
                Spacer()
                Button("Cancel", action: model.cancelCreatingProject)
                    .keyboardShortcut(.cancelAction)
                Button("Create", action: model.createProject)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("createProject")
            }
        }
        .padding(24)
        .frame(width: 540)
        .onAppear { nameIsFocused = true }
        .onChange(of: model.draftDefaultFolder) { pickerError = nil }
    }
}
