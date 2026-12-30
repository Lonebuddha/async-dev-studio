import Foundation
import StudioPlatform
import StudioKernel

public struct PullRequestsPlugin: AppPlugin {
    public static let id = "pull-requests"
    public let descriptor = AppDescriptor(id: Self.id, name: "Pull Requests")
    public init() {}
    public func validate(configuration: Data) throws {
        try JSONDecoder().decode(PullRequestConfiguration.self, from: configuration).validate()
    }
}

public enum PullRequestProvider: String, Codable, CaseIterable, Identifiable {
    case github, bitbucket

    public var id: Self { self }
    public var name: String { self == .github ? "GitHub" : "Bitbucket Cloud" }

    var origin: URL {
        URL(string: self == .github ? "https://api.github.com" : "https://api.bitbucket.org")!
    }
}

public struct PullRequestConfiguration: Codable {
    public let provider: PullRequestProvider
    public let repositories: [String]
    public let email: String
    public let credentialID: UUID

    public init(provider: PullRequestProvider, repositories: [String], email: String, credentialID: UUID = UUID()) {
        self.provider = provider
        self.repositories = repositories
        self.email = email
        self.credentialID = credentialID
    }

    public func validate() throws {
        guard !repositories.isEmpty, repositories.allSatisfy(Self.isRepository) else {
            throw PullRequestError.message("Enter one owner/repository or workspace/repository per line.")
        }
        if provider == .bitbucket && (!email.contains("@") || email.contains(":") || email.contains(where: \.isWhitespace)) {
            throw PullRequestError.message("Enter the Atlassian account email that owns the Bitbucket API token.")
        }
    }

    private static func isRepository(_ pair: String) -> Bool {
        let parts = pair.split(separator: "/", omittingEmptySubsequences: false)
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.")
        return parts.count == 2 && parts.allSatisfy {
            !$0.isEmpty && $0 != "." && $0 != ".." && $0.unicodeScalars.allSatisfy(allowed.contains)
        }
    }
}

enum PullRequestError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let value): return value }
    }
}

public struct PullRequestCredentials {
    private let store = AppCredentialStore(.pullRequestToken)
    public init() {}

    public func token(for id: UUID) throws -> String {
        guard let data = try store.load(id), let token = String(data: data, encoding: .utf8), !token.isEmpty else {
            throw PullRequestError.message("Enter your API token in Configure Pull Requests to save it on this Mac.")
        }
        return token
    }

    public func save(_ token: String, for id: UUID) throws { try store.save(Data(token.utf8), id: id) }
    public func delete(_ id: UUID) throws { try store.delete(id) }
}
