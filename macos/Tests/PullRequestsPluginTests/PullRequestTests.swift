import AppKit
import SwiftUI
@testable import PullRequestsPlugin

final class PullRequestTests {
    func testGitHubLoadsAllPagesAndCreatesPR() async throws {
        let config = PullRequestConfiguration(provider: .github, repositories: ["company/app"], email: "")
        let api = PullRequestAPI(configuration: config, token: "fixture-token") { request in
            try expectEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-token")
            let address = try Self.address(request)
            let root = "/repos/company/app/pulls"
            switch (request.httpMethod, address.path) {
            case ("GET", "/user"):
                return Self.response(address, json: #"{"id":7,"login":"me"}"#)
            case ("GET", root) where address.query?.contains("page=2") != true:
                try expectTrue(address.query?.contains("state=all") == true)
                return Self.response(address, json: "[" + Self.gitHubPR + "]",
                    headers: ["Link": "<https://api.github.com/repos/company/app/pulls?page=2>; rel=\"next\""])
            case ("GET", root):
                return Self.response(address, json: #"[{"id":51,"number":3,"title":"Other PR","state":"closed","user":{"id":8}}]"#)
            case ("POST", root):
                let body = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: String]
                try expectEqual(body?["head"], "feature")
                try expectEqual(body?["base"], "main")
                try expectEqual(body?["title"], "Add feature")
                try expectEqual(body?["body"], "Summary")
                return Self.response(address, json: Self.gitHubPR, status: 201)
            case ("GET", root + "/2"):
                return Self.response(address, json: Self.gitHubPR)
            case ("GET", "/repos/company/app/issues/2/comments"):
                return Self.response(address, json: #"[{"body":"Looks good","user":{"login":"reviewer"}}]"#)
            case ("GET", root + "/2/comments"):
                return Self.response(address, json: #"[{"body":"Question","path":"App.swift","line":12}]"#)
            case ("GET", root + "/2/reviews"):
                return Self.response(address, json: #"[{"body":"Approved","state":"APPROVED"}]"#)
            case ("GET", root + "/2/commits"):
                return Self.response(address, json: #"[{"sha":"abc","commit":{"message":"Implement feature","author":{"name":"Developer"}}}]"#)
            case ("GET", root + "/2/files"):
                return Self.response(address, json: #"[{"filename":"App.swift","patch":"+let feature = true"}]"#)
            default:
                throw URLError(.unsupportedURL)
            }
        }
        let listed = try await api.list(repository: "company/app").requests
        try expectEqual(listed.count, 2)
        try expectEqual(listed.filter(\.mine).map(\.id), [2])
        let detail = try await api.detail(repository: "company/app", id: 2)
        try expectEqual(detail.title, "Add feature")
        let comments = try await api.comments(repository: "company/app", id: 2)
        try expectEqual(Set(comments.map(\.text)), Set(["Looks good", "Question", "Approved"]))
        try expectTrue(comments.contains { $0.context == "App.swift:12" })
        let commits = try await api.commits(repository: "company/app", id: 2)
        try expectEqual(commits.first?.hash, "abc")
        let diff = try await api.diff(repository: "company/app", id: 2)
        try expectEqual(diff.first?.text, "+let feature = true")
        let created = try await api.create(repository: "company/app",
            draft: PullRequestDraft(title: "Add feature", description: "Summary", source: "feature", destination: "main"))
        try expectEqual(created.id, 2)
    }

    func testBitbucketScopesRequestsToTheCloudAPI() async throws {
        let config = PullRequestConfiguration(provider: .bitbucket, repositories: ["workspace/repo"], email: "person@example.com")
        let api = PullRequestAPI(configuration: config, token: "fixture") { request in
            let expected = Data("person@example.com:fixture".utf8).base64EncodedString()
            try expectEqual(request.value(forHTTPHeaderField: "Authorization"), "Basic " + expected)
            let address = try Self.address(request)
            let root = "/2.0/repositories/workspace/repo/pullrequests"
            switch (request.httpMethod, address.path) {
            case ("GET", "/2.0/user"):
                return Self.response(address, json: #"{"uuid":"{me}","display_name":"Developer"}"#)
            case ("GET", root) where address.query == "page=2&pagelen=10":
                return Self.response(address, json: #"{"values":[{"id":5,"title":"Older PR","state":"MERGED","author":{"uuid":"{me}"}}]}"#)
            case ("GET", root):
                try expectTrue(address.query?.contains("state=MERGED") == true)
                try expectFalse(address.query?.contains("pagelen") == true)
                let query = URLComponents(url: address, resolvingAgainstBaseURL: false)?.queryItems
                try expectEqual(query?.first { $0.name == "q" }?.value, "author.uuid = \"{me}\"")
                try expectEqual(query?.first { $0.name == "sort" }?.value, "-updated_on")
                return Self.response(address, json: "{\"size\":2,\"values\":[" + Self.bitbucketPR + "],"
                    + "\"next\":\"https://api.bitbucket.org\(root)?page=2&pagelen=10\"}")
            case ("GET", root + "/4/comments"):
                return Self.response(address, json: #"{"values":[{"content":{"raw":"Reply"},"inline":{"path":"README.md","to":3}}]}"#)
            case ("GET", root + "/4/commits"):
                return Self.response(address, json: #"{"values":[{"hash":"def","message":"Update docs"}]}"#)
            case ("GET", root + "/4/diff"):
                return Self.response(address, json: "diff --git a/README.md b/README.md\n+one\ndiff --git a/Other b/Other\n+two")
            case ("POST", root):
                let body = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
                let source = body?["source"] as? [String: [String: String]]
                let destination = body?["destination"] as? [String: [String: String]]
                try expectEqual(source?["branch"]?["name"], "docs")
                try expectEqual(destination?["branch"]?["name"], "main")
                return Self.response(address, json: Self.bitbucketPR, status: 201)
            default:
                throw URLError(.unsupportedURL)
            }
        }
        let first = try await api.list(repository: "workspace/repo", mineOnly: true)
        try expectEqual(first.total, 2)
        try expectEqual(first.requests.filter(\.mine).map(\.id), [4])
        guard let next = first.next else { throw URLError(.badServerResponse) }
        let second = try await api.nextListPage(next)
        try expectEqual(second.requests.filter(\.mine).map(\.id), [5])
        try expectNil(second.next)
        let comments = try await api.comments(repository: "workspace/repo", id: 4)
        try expectEqual(comments.first?.context, "README.md:3")
        let commits = try await api.commits(repository: "workspace/repo", id: 4)
        try expectEqual(commits.first?.description, "Update docs")
        let diffs = try await api.diff(repository: "workspace/repo", id: 4)
        try expectEqual(diffs.map(\.header), ["a/README.md b/README.md", "a/Other b/Other"])
        let created = try await api.create(repository: "workspace/repo",
            draft: PullRequestDraft(title: "Docs", source: "docs", destination: "main"))
        try expectEqual(created.id, 4)
    }

    func testPaginationRejectsThirdPartyHosts() async throws {
        let config = PullRequestConfiguration(provider: .bitbucket, repositories: ["workspace/repo"], email: "person@example.com")
        let api = PullRequestAPI(configuration: config, token: "fixture") { request in
            let address = try Self.address(request)
            try expectEqual(address.host, "api.bitbucket.org")
            if address.path == "/2.0/user" { return Self.response(address, json: #"{"uuid":"{me}"}"#) }
            return Self.response(address, json: #"{"values":[],"next":"https://example.test/next"}"#)
        }
        let first = try await api.list(repository: "workspace/repo")
        guard let next = first.next else { throw URLError(.badServerResponse) }
        do {
            _ = try await api.nextListPage(next)
        } catch {
            try expectTrue(error.localizedDescription.contains("outside the configured service"))
            return
        }
        try expectTrue(false)
    }

    @MainActor
    func testBrowserLayout() async throws {
        let config = PullRequestConfiguration(provider: .bitbucket, repositories: ["workspace/repo"], email: "person@example.com")
        let api = PullRequestAPI(configuration: config, token: "fixture") { request in
            let address = try Self.address(request)
            if address.path == "/2.0/user" { return Self.response(address, json: #"{"uuid":"{me}"}"#) }
            return Self.response(address, json: #"{"size":12,"values":[\#(Self.bitbucketPR)],"next":"https://api.bitbucket.org/next"}"#)
        }
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 760),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: PullRequestBrowser(api: api))
        window.contentView = host
        window.alphaValue = 0
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        func splitView(in view: NSView) -> NSSplitView? {
            if let split = view as? NSSplitView { return split }
            for child in view.subviews {
                if let split = splitView(in: child) { return split }
            }
            return nil
        }

        // Wait for the first page to replace the loading indicator, without selecting a PR.
        for _ in 0..<100 {
            host.layoutSubtreeIfNeeded()
            if splitView(in: host) != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        guard let split = splitView(in: host) else { throw URLError(.timedOut) }
        func checkLayout() throws {
            host.layoutSubtreeIfNeeded()
            let frame = split.convert(split.bounds, to: host)
            // Allow space for both toolbars and the pagination footer.
            try expectTrue(frame.minY < 120)
            try expectTrue(frame.height >= host.bounds.height - 160)
            try expectTrue(abs(frame.width - host.bounds.width) < 1)
        }
        try checkLayout()
        window.setContentSize(NSSize(width: 860, height: 550))
        try checkLayout()
    }

    private static let gitHubPR = #"{"id":50,"number":2,"title":"Add feature","state":"open","user":{"id":7,"login":"me"},"updated_at":"2026-04-04T00:00:00Z"}"#
    private static let bitbucketPR = #"{"id":4,"title":"Docs","state":"OPEN","author":{"uuid":"{me}","display_name":"Developer"}}"#

    private static func address(_ request: URLRequest) throws -> URL {
        guard let address = request.url else { throw URLError(.badURL) }
        return address
    }

    private static func response(_ url: URL, json: String, status: Int = 200, headers: [String: String] = [:]) -> (Data, URLResponse) {
        (Data(json.utf8), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!)
    }
}
