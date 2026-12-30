import Foundation

struct PullRequest: Identifiable {
    let id: Int
    let title: String
    let state: String
    let author: String
    let mine: Bool
    let summary: String
    let source: String
    let destination: String
    let updated: String
    let link: URL?
}

struct PullRequestComment {
    let author: String
    let text: String
    let date: String
    let context: String
}

struct PullRequestCommit {
    let hash: String
    let description: String
    let author: String
    let date: String
}

struct PullRequestDiff {
    let header: String
    let text: String
}

struct PullRequestDraft {
    var title = ""
    var description = ""
    var source = ""
    var destination = ""
}

struct PullRequestListPage {
    let requests: [PullRequest]
    let total: Int?
    let next: Cursor?

    struct Cursor {
        fileprivate let url: URL
        fileprivate let viewer: User
        fileprivate let visited: Set<URL>
    }
}

struct PullRequestAPI {
    typealias Transport = (URLRequest) async throws -> (Data, URLResponse)
    let configuration: PullRequestConfiguration
    let token: String
    private let transport: Transport
    private var provider: PullRequestProvider { configuration.provider }

    init(configuration: PullRequestConfiguration, token: String, transport: Transport? = nil) {
        self.configuration = configuration
        self.token = token
        self.transport = transport ?? { try await PullRequestNetwork.session.data(for: $0) }
    }

    func list(repository: String, mineOnly: Bool = false) async throws -> PullRequestListPage {
        let viewer: User = try await decode(url("/user"))
        guard viewer.identifier != nil else { throw PullRequestError.message("The API did not identify your account.") }
        if provider == .github {
            let records: [PullWire] = try await pages(url(path(repository), parameters: [URLQueryItem(name: "state", value: "all")]))
            let requests = records.map { $0.presentation(viewer: viewer) }.sorted { $0.updated > $1.updated }
            return PullRequestListPage(requests: requests, total: nil, next: nil)
        }

        var parameters = ["OPEN", "MERGED", "DECLINED", "SUPERSEDED"].map { URLQueryItem(name: "state", value: $0) }
        parameters.append(URLQueryItem(name: "sort", value: "-updated_on"))
        if mineOnly {
            guard let uuid = viewer.uuid else { throw PullRequestError.message("Bitbucket did not return your account’s UUID.") }
            let quoted = String(decoding: try JSONEncoder().encode(uuid), as: UTF8.self)
            parameters.append(URLQueryItem(name: "q", value: "author.uuid = " + quoted))
        }
        let address = url(path(repository), parameters: parameters)
        return try await nextListPage(PullRequestListPage.Cursor(url: address, viewer: viewer, visited: []))
    }

    func nextListPage(_ cursor: PullRequestListPage.Cursor) async throws -> PullRequestListPage {
        var visited = cursor.visited
        guard visited.insert(cursor.url).inserted else { throw PullRequestError.message("The API repeated a page.") }
        let page: Page<PullWire> = try await decode(cursor.url)
        return PullRequestListPage(
            requests: page.values.map { $0.presentation(viewer: cursor.viewer) },
            total: page.size,
            next: page.next.map { PullRequestListPage.Cursor(url: $0, viewer: cursor.viewer, visited: visited) }
        )
    }

    func detail(repository: String, id: Int) async throws -> PullRequest {
        let record: PullWire = try await decode(url(path(repository, id: id)))
        return record.presentation()
    }

    func comments(repository: String, id: Int) async throws -> [PullRequestComment] {
        let root = path(repository, id: id)
        async let conversation: [CommentWire] = pages(url(provider == .github ? "/repos/\(repository)/issues/\(id)/comments" : root + "/comments"))
        if provider == .github {
            async let inline: [CommentWire] = pages(url(root + "/comments"))
            async let reviews: [CommentWire] = pages(url(root + "/reviews"))
            return try await (conversation + inline + reviews).compactMap(\.presentation).sorted { $0.date < $1.date }
        }
        return try await conversation.compactMap(\.presentation).sorted { $0.date < $1.date }
    }

    func commits(repository: String, id: Int) async throws -> [PullRequestCommit] {
        let records: [CommitWire] = try await pages(url(path(repository, id: id) + "/commits"))
        return records.map(\.presentation)
    }

    func diff(repository: String, id: Int) async throws -> [PullRequestDiff] {
        let root = path(repository, id: id)
        if provider == .github {
            let files: [FileWire] = try await pages(url(root + "/files"))
            if files.allSatisfy({ $0.patch != nil }) {
                return files.map { PullRequestDiff(header: $0.filename, text: $0.patch ?? "") }
            }
            do {
                let (data, _) = try await request(url(root), accept: "application/vnd.github.diff")
                return Self.splitDiff(String(decoding: data, as: UTF8.self))
            } catch let error where !(error is CancellationError) && !Task.isCancelled {
                return files.map {
                    PullRequestDiff(header: $0.filename, text: $0.patch ?? "The API omitted this file’s patch.")
                }
            }
        }
        let (data, _) = try await request(url(root + "/diff"), accept: "text/plain")
        return Self.splitDiff(String(decoding: data, as: UTF8.self))
    }

    func create(repository: String, draft: PullRequestDraft) async throws -> PullRequest {
        let title = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let head = draft.source.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = draft.destination.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, !head.isEmpty, !base.isEmpty, head != base else {
            throw PullRequestError.message("Enter a title and two different branch names.")
        }
        let body: [String: Any]
        if provider == .github {
            body = ["title": title, "head": head, "base": base, "body": draft.description]
        } else {
            body = ["title": title, "description": draft.description, "source": ["branch": ["name": head]],
                    "destination": ["branch": ["name": base]]]
        }
        let (data, _) = try await request(url(path(repository)), body: JSONSerialization.data(withJSONObject: body))
        return try JSONDecoder().decode(PullWire.self, from: data).presentation()
    }

    private func path(_ repository: String, id: Int? = nil) -> String {
        let collection = provider == .github ? "/repos/\(repository)/pulls" : "/2.0/repositories/\(repository)/pullrequests"
        return collection + (id.map { "/\($0)" } ?? "")
    }

    private func url(_ path: String, parameters: [URLQueryItem] = []) -> URL {
        var components = URLComponents(url: provider.origin, resolvingAgainstBaseURL: false)!
        components.path = (provider == .bitbucket && path == "/user") ? "/2.0/user" : path
        components.queryItems = parameters.isEmpty ? nil : parameters
        return components.url!
    }

    private func decode<T: Decodable>(_ url: URL) async throws -> T {
        let (data, _) = try await request(url)
        return try JSONDecoder().decode(T.self, from: data)
    }

    private func pages<T: Decodable>(_ first: URL) async throws -> [T] {
        var initial = URLComponents(url: first, resolvingAgainstBaseURL: false)!
        // Bitbucket can reject an explicit page size. Let it choose the size and follow its next links.
        if provider == .github {
            initial.queryItems = (initial.queryItems ?? []) + [URLQueryItem(name: "per_page", value: "100")]
        }
        var next = initial.url
        var visited = Set<URL>()
        var result: [T] = []
        let decoder = JSONDecoder()
        while let address = next {
            try Task.checkCancellation()
            guard visited.insert(address).inserted else { throw PullRequestError.message("The API repeated a page.") }
            let (data, response) = try await request(address)
            if provider == .github {
                result += try decoder.decode([T].self, from: data)
                next = Self.nextGitHubPage(response.value(forHTTPHeaderField: "Link"))
            } else {
                let page = try decoder.decode(Page<T>.self, from: data)
                result += page.values
                next = page.next
            }
        }
        return result
    }

    private func request(_ url: URL, accept: String? = nil, body: Data? = nil) async throws -> (Data, HTTPURLResponse) {
        guard PullRequestNetwork.sameOrigin(url, provider.origin) else {
            throw PullRequestError.message("The API returned a link outside the configured service.")
        }
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.setValue("AsyncDevStudio", forHTTPHeaderField: "User-Agent")
        request.setValue(accept ?? (provider == .github ? "application/vnd.github+json" : "application/json"), forHTTPHeaderField: "Accept")
        if provider == .github {
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            request.setValue("2026-03-10", forHTTPHeaderField: "X-GitHub-Api-Version")
        } else {
            let basic = Data("\(configuration.email):\(token)".utf8).base64EncodedString()
            request.setValue("Basic " + basic, forHTTPHeaderField: "Authorization")
        }
        if let body {
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, rawResponse) = try await transport(request)
        guard let response = rawResponse as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        if !(200..<300).contains(response.statusCode) {
            let payload = try? JSONDecoder().decode(APIError.self, from: data)
            let messages = [payload?.message ?? payload?.error?.message, payload?.errors?.first?.message]
            let detail = String(messages.compactMap { $0 }.joined(separator: " ").prefix(300))
            throw PullRequestError.message("\(provider.name) returned HTTP \(response.statusCode)."
                                           + (detail.isEmpty ? "" : " " + detail))
        }
        return (data, response)
    }

    private static func nextGitHubPage(_ link: String?) -> URL? {
        guard let item = link?.split(separator: ",").first(where: { $0.contains("rel=\"next\"") }),
              let start = item.firstIndex(of: "<"), let end = item.firstIndex(of: ">"), start < end else { return nil }
        return URL(string: String(item[item.index(after: start)..<end]))
    }

    private static func splitDiff(_ diff: String) -> [PullRequestDiff] {
        let sections = diff.components(separatedBy: "\ndiff --git ")
        return sections.enumerated().compactMap { index, section in
            guard !section.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            let content = index == 0 ? section : "diff --git " + section
            let header = content.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? "Diff"
            return PullRequestDiff(header: header.hasPrefix("diff --git ") ? String(header.dropFirst(11)) : "Diff", text: content)
        }
    }
}

private final class PullRequestNetwork: NSObject, URLSessionTaskDelegate {
    static let session = URLSession(configuration: .ephemeral, delegate: PullRequestNetwork(), delegateQueue: nil)

    static func sameOrigin(_ first: URL, _ second: URL) -> Bool {
        first.scheme == "https" && second.scheme == "https" && first.host != nil &&
        first.host == second.host && (first.port ?? 443) == (second.port ?? 443) &&
        first.user == nil && first.password == nil
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let source = task.originalRequest?.url, let destination = request.url,
              Self.sameOrigin(destination, source), task.originalRequest?.httpMethod == "GET" else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

private struct Page<T: Decodable>: Decodable {
    let values: [T]
    let size: Int?
    let next: URL?
}

private struct APIError: Decodable {
    struct Detail: Decodable { let message: String? }
    let message: String?
    let error: Detail?
    let errors: [Detail]?
}

private struct User: Decodable {
    let id: Int?
    let uuid: String?
    let account_id: String?
    let login: String?
    let display_name: String?
    let nickname: String?

    var identifier: String? { id.map(String.init) ?? uuid ?? account_id }
    var name: String { login ?? display_name ?? nickname ?? "Unknown author" }

    func matches(_ other: User?) -> Bool {
        guard let other else { return false }
        return (id != nil && id == other.id) || (uuid != nil && uuid == other.uuid) ||
            (account_id != nil && account_id == other.account_id)
    }
}

private struct PullWire: Decodable {
    struct Ref: Decodable {
        struct Branch: Decodable { let name: String }
        let ref: String?
        let label: String?
        let branch: Branch?
        var name: String { label ?? ref ?? branch?.name ?? "" }
    }
    struct Links: Decodable {
        struct Link: Decodable { let href: URL? }
        let html: Link?
    }
    let id: Int
    let number: Int?
    let title: String
    let state: String
    let user: User?
    let author: User?
    let body: String?
    let description: String?
    let head: Ref?
    let base: Ref?
    let source: Ref?
    let destination: Ref?
    let html_url: URL?
    let links: Links?
    let updated_at: String?
    let updated_on: String?
    let merged_at: String?
    let draft: Bool?

    func presentation(viewer: User? = nil) -> PullRequest {
        let person = user ?? author
        let status: String
        if merged_at != nil { status = "Merged" }
        else if state.lowercased() == "open" && draft == true { status = "Draft" }
        else { status = state.capitalized }
        return PullRequest(id: number ?? id, title: title, state: status, author: person?.name ?? "Unknown author",
                           mine: viewer?.matches(person) ?? false,
                           summary: body ?? description ?? "", source: (head ?? source)?.name ?? "",
                           destination: (base ?? destination)?.name ?? "", updated: updated_at ?? updated_on ?? "",
                           link: html_url ?? links?.html?.href)
    }
}

private struct CommentWire: Decodable {
    struct Content: Decodable { let raw: String? }
    struct Inline: Decodable { let path: String?; let to: Int?; let from: Int? }
    let user: User?
    let body: String?
    let content: Content?
    let inline: Inline?
    let path: String?
    let line: Int?
    let original_line: Int?
    let state: String?
    let created_at: String?
    let submitted_at: String?
    let created_on: String?
    let deleted: Bool?

    var presentation: PullRequestComment? {
        guard deleted != true, state != "PENDING" else { return nil }
        let date = created_at ?? submitted_at ?? created_on ?? ""
        let lineNumber = line ?? original_line ?? inline?.to ?? inline?.from
        let file = (path ?? inline?.path).map { $0 + (lineNumber.map { ":\($0)" } ?? "") }
        return PullRequestComment(author: user?.name ?? "Unknown author", text: body ?? content?.raw ?? "",
                                  date: date, context: file ?? state?.capitalized ?? "Comment")
    }
}

private struct CommitWire: Decodable {
    struct Details: Decodable {
        struct Author: Decodable { let name: String?; let date: String? }
        let message: String?
        let author: Author?
    }
    struct Author: Decodable {
        let login: String?
        let user: User?
        let raw: String?
    }
    let sha: String?
    let hash: String?
    let commit: Details?
    let author: Author?
    let message: String?
    let date: String?

    var presentation: PullRequestCommit {
        PullRequestCommit(hash: sha ?? hash ?? "", description: commit?.message ?? message ?? "",
                          author: author?.login ?? author?.user?.name ?? commit?.author?.name ?? author?.raw ?? "Unknown author",
                          date: commit?.author?.date ?? date ?? "")
    }
}

private struct FileWire: Decodable {
    let filename: String
    let patch: String?
}
