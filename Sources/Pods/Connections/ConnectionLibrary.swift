import Dispatch
import Foundation
import NSpaceContracts

/// The saved connections and their secrets, kept in step. One per process.
///
/// It runs on its own queue, because the Keychain can block while macOS asks the user. Every method is synchronous inside,
/// so a change to the file and the matching change to the Keychain are never interleaved with another one.
///
/// Order of the two writes: the file first when saving, the Keychain first when deleting. Whatever fails in between, a secret
/// always belongs to a connection that is still listed, so it can be seen and removed.
public actor ConnectionLibrary {
    public static let fileName = "connections.json"

    private let queue = DispatchSerialQueue(label: "com.nspace.NSpace.connections")
    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private var file: DocumentFile<ConnectionList>
    private let credentials: any CredentialStore

    public init(directory: URL, credentials: any CredentialStore) {
        file = DocumentFile(url: directory.appendingPathComponent(Self.fileName), format: "nspace-connections",
                            label: "saved connections", empty: ConnectionList(), isSound: {
            Set($0.connections.map(\.id)).count == $0.connections.count && Set($0.folders.map(\.id)).count == $0.folders.count
        })
        self.credentials = credentials
    }

    // MARK: Reading

    public func list() throws -> ConnectionList {
        var list = try file.load()
        // A connection whose folder is gone shows at the top level rather than nowhere
        let folders = Set(list.folders.map(\.id))
        for index in list.connections.indices {
            if let folder = list.connections[index].folderID, !folders.contains(folder) { list.connections[index].folderID = nil }
        }
        return list
    }

    public func connection(_ id: ConnectionID) throws -> SavedConnection {
        guard let found = try list().connections.first(where: { $0.id == id }) else { throw Self.gone }
        return found
    }

    /// Hands over, once, the report that a damaged file was moved aside
    public func takeProblem() -> ConnectionError? {
        _ = try? file.load()        // A failure stays, and `list` reports it
        defer { file.problem = nil }
        return file.problem
    }

    // MARK: Connections

    /// Adds the connection at the end, or replaces the one with its id. Secrets its options no longer use are deleted.
    /// When only the Keychain fails, the error says that the connection was saved.
    public func save(_ connection: SavedConnection, secrets: [CredentialKind: SecretChange] = [:]) throws {
        try refuseInvalid(connection)
        var list = try list()
        if let index = list.connections.firstIndex(where: { $0.id == connection.id }) {
            list.connections[index] = connection
        } else {
            list.connections.append(connection)
        }
        try file.save(list)
        var secrets = secrets
        // A refresh token belongs to the sign-in the user just replaced
        if secrets[.accessToken] != nil { secrets[.refreshToken] = .remove }
        do {
            let usable = connection.options.keptSecretKinds
            for kind in CredentialKind.savable {
                let account = Self.account(kind, connection.id)
                switch secrets[kind] {
                case .set(let secret) where usable.contains(kind) && !secret.reveal().isEmpty:
                    try credentials.write(secret.reveal(), account: account)
                case .remove:
                    try credentials.delete(account: account)
                case nil where usable.contains(kind):
                    break
                case nil, .set:
                    try credentials.delete(account: account)
                }
            }
        } catch {
            throw Self.keychainError(error, "The connection was saved, but its secrets were not updated.", connectionWasSaved: true)
        }
    }

    /// Adds connections that have no secrets, all or none
    public func add(_ connections: [SavedConnection]) throws {
        for connection in connections { try refuseInvalid(connection) }
        var list = try list()
        let known = Set(list.connections.map(\.id))
        list.connections += connections.filter { !known.contains($0.id) }
        try file.save(list)
    }

    /// Puts a copy, with copies of the secrets, right after the original. Secrets are read first: if the Keychain refuses,
    /// nothing is created, and the caller can offer a copy without them.
    @discardableResult
    public func duplicate(_ id: ConnectionID, named name: String, includingSecrets: Bool = true) throws -> SavedConnection {
        var list = try list()
        guard let index = list.connections.firstIndex(where: { $0.id == id }) else { throw Self.gone }
        let original = list.connections[index]
        let copy = SavedConnection(name: name, folderID: original.folderID, host: original.host, port: original.port,
                                   user: original.user, initialPath: original.initialPath, options: original.options)
        try refuseInvalid(copy)
        var secrets: [(account: String, data: Data)] = []
        if includingSecrets {
            do {
                for kind in original.options.secretKinds {
                    if let data = try credentials.read(account: Self.account(kind, id)) {
                        secrets.append((Self.account(kind, copy.id), data))
                    }
                }
            } catch {
                throw Self.keychainError(error, "The connection was not duplicated, because its secrets could not be read.")
            }
        }
        list.connections.insert(copy, at: index + 1)
        try file.save(list)
        do {
            for secret in secrets { try credentials.write(secret.data, account: secret.account) }
        } catch {
            throw Self.keychainError(error, "The connection was duplicated, but not all of its secrets were.", connectionWasSaved: true)
        }
        return copy
    }

    /// Deletes the secrets, then the connection. If the Keychain refuses, the connection stays, so it can be tried again.
    public func delete(_ id: ConnectionID) throws {
        var list = try list()
        guard list.connections.contains(where: { $0.id == id }) else { throw Self.gone }
        do {
            for kind in CredentialKind.savable { try credentials.delete(account: Self.account(kind, id)) }
        } catch {
            throw Self.keychainError(error, "The connection was not deleted, because its secrets could not be.")
        }
        list.connections.removeAll { $0.id == id }
        try file.save(list)
    }

    /// One place up or down among the connections of the same folder. False at either end.
    @discardableResult
    public func moveConnection(_ id: ConnectionID, by step: Int) throws -> Bool {
        var list = try list()
        guard let index = list.connections.firstIndex(where: { $0.id == id }) else { throw Self.gone }
        let siblings = list.connections.indices.filter { list.connections[$0].folderID == list.connections[index].folderID }
        let target = siblings.firstIndex(of: index)! + step
        guard siblings.indices.contains(target) else { return false }
        list.connections.swapAt(index, siblings[target])
        try file.save(list)
        return true
    }

    // MARK: Folders

    /// Adds the folder at the end, or renames the one with its id
    public func save(_ folder: ConnectionFolder) throws {
        guard !folder.name.allSatisfy(\.isWhitespace) else {
            throw ConnectionError(.invalid([.nameMissing]), "A folder needs a name.", class: .logic)
        }
        guard !folder.name.hasControlCharacter else {
            throw ConnectionError(.invalid([.nameInvalid]), "This folder name has characters that cannot be used.", class: .logic)
        }
        var list = try list()
        if let index = list.folders.firstIndex(where: { $0.id == folder.id }) {
            list.folders[index] = folder
        } else {
            list.folders.append(folder)
        }
        try file.save(list)
    }

    /// Its connections move to the top level
    public func deleteFolder(_ id: UUID) throws {
        var list = try list()
        list.folders.removeAll { $0.id == id }
        for index in list.connections.indices where list.connections[index].folderID == id { list.connections[index].folderID = nil }
        try file.save(list)
    }

    @discardableResult
    public func moveFolder(_ id: UUID, by step: Int) throws -> Bool {
        var list = try list()
        guard let index = list.folders.firstIndex(where: { $0.id == id }) else { throw Self.gone }
        guard list.folders.indices.contains(index + step) else { return false }
        list.folders.swapAt(index, index + step)
        try file.save(list)
        return true
    }

    // MARK: Secrets

    /// Which secrets are saved, without reading any
    public func savedSecrets(of id: ConnectionID) throws -> Set<CredentialKind> {
        do {
            return Set(try CredentialKind.savable.filter { try credentials.contains(account: Self.account($0, id)) })
        } catch {
            throw Self.keychainError(error, "The Keychain could not be searched.")
        }
    }

    /// For the provider that is about to connect. nil = none saved, so ask the user.
    public func secret(_ kind: CredentialKind, of id: ConnectionID) throws -> Secret? {
        do {
            return try credentials.read(account: Self.account(kind, id)).map { Secret($0) }
        } catch {
            throw Self.keychainError(error, "The saved secret could not be read.")
        }
    }

    /// Keeps a secret on its own: one the user typed while connecting, or one the server renewed. Never for a connection that is
    /// not listed, where nobody would find it to delete it.
    public func keep(_ secret: Secret, as kind: CredentialKind, for id: ConnectionID) throws {
        _ = try connection(id)
        guard CredentialKind.savable.contains(kind) else { return }     // Nothing to keep: it works only once
        do {
            try credentials.write(secret.reveal(), account: Self.account(kind, id))
        } catch {
            throw Self.keychainError(error, "The secret could not be saved.")
        }
    }

    // MARK: Helpers

    private static func account(_ kind: CredentialKind, _ id: ConnectionID) -> String { "\(id.value.uuidString).\(kind.rawValue)" }

    private static var gone: ConnectionError { ConnectionError(.notFound, "This connection no longer exists.", class: .logic) }

    private func refuseInvalid(_ connection: SavedConnection) throws {
        let problems = connection.problems
        guard problems.isEmpty else {
            // Names the fields, never their values: one of them could be a pasted password
            throw ConnectionError(.invalid(problems), "This connection cannot be saved: \(problems.map(\.rawValue).joined(separator: ", ")).", class: .logic)
        }
    }

    private static func keychainError(_ error: any Error, _ what: LocalizedStringResource, connectionWasSaved: Bool = false) -> ConnectionError {
        let (reason, why): (ConnectionError.Reason, LocalizedStringResource) = switch error as? CredentialStoreError {
        case .denied: (.keychainDenied, "Access to the Keychain was denied.")
        case .locked: (.keychainLocked, "The Keychain is locked.")
        case .failed(let message): (.keychainFailed, "Keychain: \(message)")
        case nil: (.keychainFailed, "The Keychain did not answer as expected.")    // No detail: it could quote the data
        }
        return ConnectionError(reason, "\(what) \(why)", connectionWasSaved: connectionWasSaved)
    }
}
