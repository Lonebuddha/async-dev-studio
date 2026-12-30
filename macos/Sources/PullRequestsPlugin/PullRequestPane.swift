import StudioKernel
import SwiftUI

public struct PullRequestPane: View {
    private let instance: AppInstance
    private let configure: () -> Void
    @State private var api: PullRequestAPI?
    @State private var error: String?
    @State private var retry = 0

    public init(instance: AppInstance, configure: @escaping () -> Void) {
        self.instance = instance
        self.configure = configure
    }

    public var body: some View {
        Group {
            if let api {
                PullRequestBrowser(api: api)
            } else if let error {
                PullRequestLoadError(message: error, configure: configure) { retry += 1 }
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: retry) {
            do {
                let configuration = try JSONDecoder().decode(PullRequestConfiguration.self, from: instance.configuration)
                try configuration.validate()
                api = PullRequestAPI(configuration: configuration, token: try PullRequestCredentials().token(for: configuration.credentialID))
                error = nil
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

struct PullRequestBrowser: View {
    let api: PullRequestAPI
    @State private var repository: String

    init(api: PullRequestAPI) {
        self.api = api
        _repository = State(initialValue: api.configuration.repositories[0])
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("Repository", selection: $repository) {
                    ForEach(api.configuration.repositories, id: \.self) { Text($0).tag($0) }
                }
                .fixedSize(horizontal: true, vertical: false)
                Spacer()
                Text(api.configuration.provider.name).foregroundStyle(.secondary)
            }
            .padding(10)
            Divider()
            RepositoryPullRequests(api: api, repository: repository).id(repository)
        }
    }
}

private struct RepositoryPullRequests: View {
    let api: PullRequestAPI
    let repository: String
    @State private var requests: [PullRequest] = []
    @State private var mineOnly = true
    @State private var selectedID: Int?
    @State private var refresh = 0
    @State private var isLoading = true
    @State private var isLoadingMore = false
    @State private var pageRequest = 0
    @State private var nextPage: PullRequestListPage.Cursor?
    @State private var total: Int?
    @State private var pageError: String?
    @State private var error: String?
    @State private var creating = false

    private var visible: [PullRequest] { mineOnly ? requests.filter(\.mine) : requests }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("Author", selection: $mineOnly) {
                    Text("Mine").tag(true)
                    Text("Everyone").tag(false)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 170)
                .disabled(isLoadingMore)
                Spacer()
                Button { refresh += 1 } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                    .disabled(isLoadingMore)
                Button { creating = true } label: { Label("New Pull Request", systemImage: "plus") }
                    .disabled(isLoading || isLoadingMore)
            }
            .padding(10)
            Divider()
            if let error {
                PullRequestLoadError(message: error) { refresh += 1 }
            } else if isLoading && requests.isEmpty {
                ProgressView("Loading pull requests…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if visible.isEmpty {
                ContentUnavailableView(mineOnly ? "No Pull Requests by You" : "No Pull Requests",
                                       systemImage: "arrow.triangle.branch")
            } else {
                HSplitView {
                    List(visible, selection: $selectedID) { request in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(request.title).lineLimit(2)
                            Text("#\(request.id) · \(request.state) · \(request.author)")
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        .padding(.vertical, 4)
                        .tag(request.id)
                    }
                    .frame(minWidth: 180, idealWidth: 240, maxWidth: 360)
                    if let request = visible.first(where: { $0.id == selectedID }) {
                        PullRequestDetail(api: api, repository: repository, request: request)
                            .id(request.id)
                            .frame(minWidth: 280, maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        ContentUnavailableView("Select a Pull Request", systemImage: "arrow.triangle.branch")
                            .frame(minWidth: 280, maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
            if nextPage != nil && !isLoading {
                Divider()
                HStack {
                    if let pageError {
                        Text(pageError).font(.caption).foregroundStyle(.secondary)
                    } else if let total {
                        Text("Showing \(requests.count) of \(total)").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if isLoadingMore { ProgressView().controlSize(.small) }
                    Button(pageError == nil ? "Load More" : "Retry Page") { pageRequest += 1 }
                        .disabled(isLoadingMore)
                }
                .padding(8)
            }
        }
        .onChange(of: mineOnly) {
            if api.configuration.provider == .bitbucket { refresh += 1 }
        }
        .task(id: refresh) {
            isLoading = true
            error = nil
            pageError = nil
            nextPage = nil
            requests = []
            do {
                let loaded = try await api.list(repository: repository, mineOnly: mineOnly)
                try Task.checkCancellation()
                requests = loaded.requests
                nextPage = loaded.next
                total = loaded.total
                isLoading = false
            } catch {
                if !Task.isCancelled {
                    self.error = error.localizedDescription
                    isLoading = false
                }
            }
        }
        .task(id: pageRequest) {
            guard pageRequest != 0, let cursor = nextPage else { return }
            isLoadingMore = true
            pageError = nil
            defer { isLoadingMore = false }
            do {
                let loaded = try await api.nextListPage(cursor)
                try Task.checkCancellation()
                var ids = Set(requests.map(\.id))
                requests += loaded.requests.filter { ids.insert($0.id).inserted }
                nextPage = loaded.next
                total = loaded.total ?? total
            } catch {
                if !Task.isCancelled { pageError = error.localizedDescription }
            }
        }
        .sheet(isPresented: $creating) {
            CreatePullRequest(api: api, repository: repository) { created in
                requests.removeAll { $0.id == created.id }
                requests.insert(PullRequest(id: created.id, title: created.title, state: created.state, author: created.author,
                                            mine: true, summary: created.summary, source: created.source,
                                            destination: created.destination, updated: created.updated, link: created.link), at: 0)
                selectedID = created.id
                if let total { self.total = total + 1 }
            }
        }
    }
}

private struct PullRequestDetail: View {
    enum Section: String, CaseIterable {
        case conversation = "Conversation", commits = "Commits", changes = "Files Changed"
    }

    let api: PullRequestAPI
    let repository: String
    let request: PullRequest
    @State private var section = Section.conversation
    @State private var detail: PullRequest?

    var body: some View {
        let current = detail ?? request
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text(current.title).font(.title2).fontWeight(.semibold).textSelection(.enabled)
                Text("#\(current.id) · \(current.state) · \(current.author)")
                    .foregroundStyle(.secondary)
                if !current.source.isEmpty && !current.destination.isEmpty {
                    Text("\(current.source) → \(current.destination)")
                        .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                }
                if let url = current.link, url.scheme == "https",
                   url.host == (api.configuration.provider == .github ? "github.com" : "bitbucket.org") {
                    Link("Open in \(api.configuration.provider.name)", destination: url)
                }
                Picker("Detail", selection: $section) {
                    ForEach(Section.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }.padding(12)
            Divider()
            Group {
                switch section {
                case .conversation:
                    PullRequestSection(load: { try await api.comments(repository: repository, id: request.id) }) { items in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 14) {
                                if !current.summary.isEmpty {
                                    Text(current.summary).textSelection(.enabled)
                                    Divider()
                                }
                                if items.isEmpty { Text("No comments yet.").foregroundStyle(.secondary) }
                                ForEach(items.indices, id: \.self) { i in
                                    let item = items[i]
                                    VStack(alignment: .leading, spacing: 5) {
                                        Text(item.author).fontWeight(.semibold)
                                        Text([item.context, String(item.date.prefix(10))].filter { !$0.isEmpty }.joined(separator: " · "))
                                            .font(.caption).foregroundStyle(.secondary)
                                        if !item.text.isEmpty { Text(item.text).textSelection(.enabled) }
                                    }
                                    Divider()
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading).padding(12)
                        }
                    }
                case .commits:
                    PullRequestSection(load: { try await api.commits(repository: repository, id: request.id) }) { items in
                        if items.isEmpty {
                            ContentUnavailableView("No Commits", systemImage: "clock")
                        } else {
                            List(items.indices, id: \.self) { i in
                                let item = items[i]
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(item.description).textSelection(.enabled)
                                    Text("\(item.hash.prefix(12)) · \(item.author) · \(item.date.prefix(10))")
                                        .font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                                }.padding(.vertical, 4)
                            }
                        }
                    }
                case .changes:
                    PullRequestSection(load: { try await api.diff(repository: repository, id: request.id) }) { files in
                        if files.isEmpty {
                            ContentUnavailableView("No File Changes", systemImage: "doc.text")
                        } else {
                            PullRequestDiffView(files: files)
                        }
                    }
                }
            }.id(section)
        }
        .task {
            detail = try? await api.detail(repository: repository, id: request.id)
        }
    }
}

private struct PullRequestDiffView: View {
    let files: [PullRequestDiff]
    @State private var selection = 0
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Picker("File", selection: $selection) {
                ForEach(files.indices, id: \.self) { Text(files[$0].header).tag($0) }
            }
            .padding(8)
            Divider()
            ScrollView([.horizontal, .vertical]) {
                Text(highlighted(files[selection].text))
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(10)
            }
            .id(selection)
        }
    }

    private func highlighted(_ diff: String) -> AttributedString {
        var result = AttributedString()
        for line in diff.split(separator: "\n", omittingEmptySubsequences: false) {
            var segment = AttributedString(String(line) + "\n")
            if line.hasPrefix("@@") { segment.foregroundColor = .secondary }
            else if line.first == "+" && !line.hasPrefix("+++") { segment.foregroundColor = .green }
            else if line.first == "-" && !line.hasPrefix("---") { segment.foregroundColor = .red }
            result += segment
        }
        return result
    }
}

private struct PullRequestSection<Value, Content: View>: View {
    let load: () async throws -> Value
    @ViewBuilder let content: (Value) -> Content
    @State private var value: Value?
    @State private var error: String?
    @State private var retry = 0

    var body: some View {
        Group {
            if let value { content(value) }
            else if let error { PullRequestLoadError(message: error) { retry += 1 } }
            else { ProgressView() }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: retry) {
            error = nil
            do {
                let loaded = try await load()
                try Task.checkCancellation()
                value = loaded
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }
}

private struct PullRequestLoadError: View {
    let message: String
    let configure: (() -> Void)?
    let retry: () -> Void

    init(message: String, configure: (() -> Void)? = nil, retry: @escaping () -> Void) {
        self.message = message
        self.configure = configure
        self.retry = retry
    }

    var body: some View {
        ContentUnavailableView {
            Label("Couldn’t Load Pull Requests", systemImage: "exclamationmark.triangle")
        } description: {
            Text(message).textSelection(.enabled)
        } actions: {
            if let configure {
                Button("Configure Pull Requests…", action: configure)
            }
            Button("Retry", action: retry)
        }
    }
}

private struct CreatePullRequest: View {
    let api: PullRequestAPI
    let repository: String
    let done: (PullRequest) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var draft = PullRequestDraft()
    @State private var isSubmitting = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("New Pull Request").font(.title2).fontWeight(.semibold)
            Text(repository).foregroundStyle(.secondary)
            Form {
                TextField("Title", text: $draft.title)
                TextField("Source branch", text: $draft.source)
                TextField("Destination branch", text: $draft.destination)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Description")
                    TextEditor(text: $draft.description)
                        .frame(minHeight: 100).border(.quaternary)
                }
            }
            .disabled(isSubmitting)
            if let error { Text(error).font(.callout).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                if isSubmitting { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(isSubmitting)
                Button("Create Pull Request") { submit() }.keyboardShortcut(.defaultAction)
                    .disabled(isSubmitting || [draft.title, draft.source, draft.destination].contains { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
            }
        }
        .padding(20)
        .frame(width: 520)
        .interactiveDismissDisabled(isSubmitting)
    }

    private func submit() {
        guard !isSubmitting else { return }
        isSubmitting = true
        error = nil
        Task { @MainActor in
            defer { isSubmitting = false }
            do {
                done(try await api.create(repository: repository, draft: draft))
                dismiss()
            } catch {
                self.error = error.localizedDescription
                    + (error is URLError ? " Refresh the repository list before trying again." : "")
            }
        }
    }
}
