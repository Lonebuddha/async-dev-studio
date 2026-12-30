import Foundation
@testable import StudioPlatform

final class AppCredentialStoreTests {
    func testLocalCredentialMigrationSurvivesReopening() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("Credentials")
        let browser = FakeCredentialKeychain()
        let id = UUID()
        let previous = Data("old session".utf8)
        browser.values[id] = previous

        func store(_ kind: AppCredentialKind = .browserSession) -> AppCredentialStore {
            AppCredentialStore(kind: kind, directory: directory, keychain: browser)
        }

        try expectEqual(try store().load(id), previous)
        try expectEqual(browser.reads, 1)
        try expectEqual(browser.promptOnDelete, [false])

        // Future processes can read and replace local credentials without querying Keychain.
        let updated = Data("new session".utf8)
        try store().save(updated, id: id)
        try expectEqual(try store().load(id), updated)
        try expectEqual(browser.reads, 1)
        try expectNil(try store(.pullRequestToken).load(id))

        let file = directory.appendingPathComponent(AppCredentialKind.browserSession.rawValue + "." + id.uuidString)
        let perms = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
        let dirPerms = try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? NSNumber
        try expectEqual(perms?.intValue, 0o600)
        try expectEqual(dirPerms?.intValue, 0o700)

        try store().delete(id)
        try expectNil(try store().load(id))
    }

    func testMigrationKeepsKeychainItemIfLocalStorageFails() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                 attributes: [.posixPermissions: 0o755])
        let keychain = FakeCredentialKeychain()
        let id = UUID()
        let data = Data("test credential".utf8)
        keychain.values[id] = data
        let store = AppCredentialStore(kind: .browserSession, directory: directory, keychain: keychain)
        try expectThrows(try store.load(id))
        try expectEqual(keychain.values[id], data)
        try expectTrue(keychain.promptOnDelete.isEmpty)
    }

    func testPullRequestCredentialsUseOnlyLocalStorage() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let keychain = FakeCredentialKeychain()
        let id = UUID()
        let legacy = Data("legacy token".utf8)
        let local = Data("local token".utf8)
        keychain.values[id] = legacy
        let store = AppCredentialStore(kind: .pullRequestToken, directory: directory, keychain: keychain)

        try expectNil(try store.load(id))
        try store.save(local, id: id)
        try expectEqual(try store.load(id), local)
        try store.delete(id)
        try expectNil(try store.load(id))
        try expectEqual(keychain.reads, 0)
        try expectTrue(keychain.promptOnDelete.isEmpty)
        try expectEqual(keychain.values[id], legacy)
    }

    func testLocalStorageRefusesCredentialSymlinks() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let keychain = FakeCredentialKeychain()
        let id = UUID()
        let store = AppCredentialStore(kind: .pullRequestToken, directory: directory, keychain: keychain)
        let original = Data("unrelated file".utf8)
        try store.save(original, id: UUID())
        let unrelated = directory.appendingPathComponent("unrelated")
        try original.write(to: unrelated)
        let link = directory.appendingPathComponent(AppCredentialKind.pullRequestToken.rawValue + "." + id.uuidString)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: unrelated)
        try expectThrows(try store.load(id))
        try expectEqual(keychain.reads, 0)
        let credential = Data("replacement".utf8)
        try store.save(credential, id: id)
        try expectEqual(try Data(contentsOf: unrelated), original)
        try expectEqual(try store.load(id), credential)
    }
}

private final class FakeCredentialKeychain: CredentialKeychain {
    var values: [UUID: Data] = [:]
    var reads = 0
    var promptOnDelete: [Bool] = []

    func load(_ id: UUID) throws -> Data? {
        reads += 1
        return values[id]
    }

    func delete(_ id: UUID, allowInteraction: Bool) throws {
        promptOnDelete.append(allowInteraction)
        values[id] = nil
    }
}
