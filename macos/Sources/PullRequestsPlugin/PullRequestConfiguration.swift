import Foundation
import Security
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

public struct PullRequestKeychain {
    public init() {}

    public func token(for id: UUID) throws -> String {
        var request = query(id)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        if status == errSecItemNotFound {
            throw PullRequestError.message("Configure this plugin to save an API token in Keychain.")
        }
        try check(status)
        guard let data = item as? Data, let token = String(data: data, encoding: .utf8), !token.isEmpty else {
            throw PullRequestError.message("The API token in Keychain could not be read.")
        }
        return token
    }

    public func save(_ token: String, for id: UUID) throws {
        // Each replacement gets its own ID so a failed project save leaves the old token usable.
        var request = query(id)
        request[kSecValueData as String] = Data(token.utf8)
        try check(SecItemAdd(request as CFDictionary, nil))
    }

    public func delete(_ id: UUID) throws {
        let status = SecItemDelete(query(id) as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
    }

    private func query(_ id: UUID) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "dev.asyncstudio.pull-requests",
         kSecAttrAccount as String: id.uuidString,
         kSecAttrSynchronizable as String: false]
    }

    private func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else {
            let reason = SecCopyErrorMessageString(status, nil) as String? ?? String(status)
            throw PullRequestError.message("Keychain: \(reason)")
        }
    }
}
