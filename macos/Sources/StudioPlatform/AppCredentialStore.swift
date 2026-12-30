import Darwin
import Foundation
import LocalAuthentication
import Security

public enum AppCredentialKind: String {
    case browserSession = "dev.asyncstudio.browser.session-cookies"
    case pullRequestToken = "dev.asyncstudio.pull-requests"
}

public struct AppCredentialStore {
    public static let localStoragePreference = "useLocalCredentialStorage"

    private let local: PrivateCredentialFiles
    private let keychain: any CredentialKeychain
    private let useLocalStorage: () -> Bool

    public init(_ kind: AppCredentialKind, localStorage: Bool? = nil) {
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AsyncDevStudio/Credentials", isDirectory: true)
        self.init(kind: kind, directory: directory, keychain: SystemCredentialKeychain(service: kind.rawValue),
                  useLocalStorage: { localStorage ?? UserDefaults.standard.bool(forKey: Self.localStoragePreference) })
    }

    init(kind: AppCredentialKind, directory: URL, keychain: any CredentialKeychain, useLocalStorage: @escaping () -> Bool) {
        local = PrivateCredentialFiles(directory: directory, service: kind.rawValue)
        self.keychain = keychain
        self.useLocalStorage = useLocalStorage
    }

    public func load(_ id: UUID) throws -> Data? {
        guard useLocalStorage() else { return try keychain.load(id) }
        if let data = try local.load(id) { return data }
        guard let data = try keychain.load(id) else { return nil }

        // Keep the Keychain item until a local copy is readable. Normal reads then bypass Keychain.
        try local.save(data, id: id, replacing: false)
        guard let stored = try local.load(id) else { throw CocoaError(.fileNoSuchFile) }
        try? keychain.delete(id, allowInteraction: false)
        return stored
    }

    public func save(_ data: Data, id: UUID) throws {
        if useLocalStorage() { try local.save(data, id: id) }
        else { try keychain.save(data, id: id) }
    }

    public func delete(_ id: UUID) throws {
        // Remove the fallback before the local copy so a failed deletion cannot restore stale data.
        try keychain.delete(id, allowInteraction: true)
        try local.delete(id)
    }
}

protocol CredentialKeychain {
    func load(_ id: UUID) throws -> Data?
    func save(_ data: Data, id: UUID) throws
    func delete(_ id: UUID, allowInteraction: Bool) throws
}

private struct SystemCredentialKeychain: CredentialKeychain {
    let service: String

    private func query(_ id: UUID) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: id.uuidString, kSecAttrSynchronizable as String: false]
    }

    func load(_ id: UUID) throws -> Data? {
        var request = query(id)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        try check(status)
        guard let data = item as? Data else { throw CocoaError(.fileReadCorruptFile) }
        return data
    }

    func save(_ data: Data, id: UUID) throws {
        var request = query(id)
        let attributes = [kSecValueData as String: data]
        let status = SecItemUpdate(request as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            request[kSecValueData as String] = data
            request[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            try check(SecItemAdd(request as CFDictionary, nil))
        } else {
            try check(status)
        }
    }

    func delete(_ id: UUID, allowInteraction: Bool) throws {
        var request = query(id)
        if !allowInteraction {
            let context = LAContext()
            context.interactionNotAllowed = true
            request[kSecUseAuthenticationContext as String] = context
        }
        let status = SecItemDelete(request as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
    }

    private func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else {
            let reason = SecCopyErrorMessageString(status, nil) as String? ?? String(status)
            throw CredentialStoreError.message("Keychain: \(reason)")
        }
    }
}

private enum CredentialStoreError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let detail): return detail }
    }
}

private struct PrivateCredentialFiles {
    let directory: URL
    let service: String

    func load(_ id: UUID) throws -> Data? {
        guard let folder = try openDirectory(create: false) else { return nil }
        defer { close(folder) }
        let fd = openat(folder, name(id), O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd == -1 && errno == ENOENT { return nil }
        guard fd >= 0 else { throw posixError() }
        defer { close(fd) }
        try verify(fd, type: mode_t(S_IFREG))
        return try FileHandle(fileDescriptor: fd, closeOnDealloc: false).readToEnd() ?? Data()
    }

    func save(_ data: Data, id: UUID, replacing: Bool = true) throws {
        guard let folder = try openDirectory(create: true) else { throw CocoaError(.fileNoSuchFile) }
        defer { close(folder) }
        let temporary = "." + UUID().uuidString
        let fd = openat(folder, temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { throw posixError() }
        defer {
            close(fd)
            unlinkat(folder, temporary, 0)
        }
        try FileHandle(fileDescriptor: fd, closeOnDealloc: false).write(contentsOf: data)
        guard fsync(fd) == 0 else { throw posixError() }
        if replacing {
            guard renameat(folder, temporary, folder, name(id)) == 0 else { throw posixError() }
        } else {
            // Publish only if another window has not already saved a newer value.
            if linkat(folder, temporary, folder, name(id), 0) != 0 && errno != EEXIST { throw posixError() }
        }
    }

    func delete(_ id: UUID) throws {
        guard let folder = try openDirectory(create: false) else { return }
        defer { close(folder) }
        if unlinkat(folder, name(id), 0) != 0 && errno != ENOENT { throw posixError() }
    }

    private func name(_ id: UUID) -> String { service + "." + id.uuidString }

    private func openDirectory(create: Bool) throws -> Int32? {
        if create {
            try FileManager.default.createDirectory(at: directory.deletingLastPathComponent(), withIntermediateDirectories: true)
            if mkdir(directory.path, mode_t(0o700)) != 0 && errno != EEXIST { throw posixError() }
        }
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd == -1 && errno == ENOENT && !create { return nil }
        guard fd >= 0 else { throw posixError() }
        do {
            try verify(fd, type: mode_t(S_IFDIR))
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    private func verify(_ fd: Int32, type: mode_t) throws {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw posixError() }
        guard info.st_uid == geteuid(), info.st_mode & mode_t(S_IFMT) == type, info.st_mode & 0o077 == 0 else {
            throw CredentialStoreError.message("Credential storage must be owned and accessible only by your macOS account.")
        }
    }

    private func posixError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}
