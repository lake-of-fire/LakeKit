import Foundation
import KeychainSwift
import Security

enum SessionCredentialRead<Value> {
    case value(Value)
    case missing
    case unavailable(OSStatus)

    func resolved() throws -> Value? {
        switch self {
        case .value(let value): return value
        case .missing: return nil
        case .unavailable(let status):
            throw SessionCredentialStorageError.unavailable(status)
        }
    }
}

enum SessionCredentialStorageError: Error {
    case unavailable(OSStatus)

    var isTransientInteractionNotAllowed: Bool {
        guard case .unavailable(let status) = self else { return false }
        return status == errSecInteractionNotAllowed
    }
}

struct SessionCredentialStore {
    let data: (String) -> SessionCredentialRead<Data>
    let string: (String) -> SessionCredentialRead<String>
    let setData: (Data, String) -> Bool
    let setString: (String, String) -> Bool
    let delete: (String) -> Bool

    init(
        data: @escaping (String) -> Data?,
        string: @escaping (String) -> String?,
        setData: @escaping (Data, String) -> Bool,
        setString: @escaping (String, String) -> Bool,
        delete: @escaping (String) -> Bool
    ) {
        self.data = { data($0).map(SessionCredentialRead.value) ?? .missing }
        self.string = { string($0).map(SessionCredentialRead.value) ?? .missing }
        self.setData = setData
        self.setString = setString
        self.delete = delete
    }

    init(
        readData: @escaping (String) -> SessionCredentialRead<Data>,
        readString: @escaping (String) -> SessionCredentialRead<String>,
        setData: @escaping (Data, String) -> Bool,
        setString: @escaping (String, String) -> Bool,
        delete: @escaping (String) -> Bool
    ) {
        data = readData
        string = readString
        self.setData = setData
        self.setString = setString
        self.delete = delete
    }

    init(keychain: KeychainSwift) {
        data = {
            if let value = keychain.getData($0) { return .value(value) }
            let status = keychain.lastResultCode
            return status == errSecItemNotFound ? .missing : .unavailable(status)
        }
        string = {
            if let value = keychain.get($0) { return .value(value) }
            let status = keychain.lastResultCode
            return status == errSecItemNotFound ? .missing : .unavailable(status)
        }
        setData = {
            keychain.set(
                $0,
                forKey: $1,
                withAccess: .accessibleAfterFirstUnlock
            )
        }
        setString = {
            keychain.set(
                $0,
                forKey: $1,
                withAccess: .accessibleAfterFirstUnlock
            )
        }
        delete = {
            let deleted = keychain.delete($0)
            return deleted || keychain.lastResultCode == errSecItemNotFound
        }
    }
}

struct SessionCredentials: Codable, Equatable {
    let authToken: String
    let userID: Int
    let revision: UInt64
    let recordID: String

    init(
        authToken: String,
        userID: Int,
        revision: UInt64 = 0,
        recordID: String = UUID().uuidString
    ) {
        self.authToken = authToken
        self.userID = userID
        self.revision = revision
        self.recordID = recordID
    }

    private enum CodingKeys: String, CodingKey {
        case authToken
        case userID
        case revision
        case recordID
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        authToken = try container.decode(String.self, forKey: .authToken)
        userID = try container.decode(Int.self, forKey: .userID)
        revision = try container.decodeIfPresent(UInt64.self, forKey: .revision) ?? 0
        recordID = try container.decodeIfPresent(String.self, forKey: .recordID) ?? ""
    }

    var isValid: Bool {
        !authToken.isEmpty && userID >= 0
    }
}

/// Stores each complete account credential pair in alternating Keychain records.
/// KeychainSwift replaces values with delete-then-add, so a single-record write can
/// erase the previous login when the add fails. Alternating records preserve the
/// previous complete pair until a newer complete pair has been committed.
struct SessionCredentialRepository {
    private enum Key {
        static let canonicalPrimary = "accountCredentials.v1.primary"
        static let canonicalSecondary = "accountCredentials.v1.secondary"
        static let deprecatedCanonical = "accountCredentials.v1"
        static let legacyAuthToken = "authToken"
        static let legacyUserID = "userID"
    }

    private enum Slot: CaseIterable, Equatable {
        case primary
        case secondary

        var key: String {
            switch self {
            case .primary: Key.canonicalPrimary
            case .secondary: Key.canonicalSecondary
            }
        }

        var alternate: Slot {
            switch self {
            case .primary: .secondary
            case .secondary: .primary
            }
        }
    }

    private struct Record {
        let slot: Slot
        let credentials: SessionCredentials
    }

    private let store: SessionCredentialStore

    init(store: SessionCredentialStore) {
        self.store = store
    }

    func load() throws -> SessionCredentials? {
        if let record = try currentCanonicalRecord() {
            guard record.credentials.recordID.isEmpty else { return record.credentials }
            return migrateToCanonical(record.credentials)
        }

        if let data = try store.data(Key.deprecatedCanonical).resolved() {
            if let credentials = decodeValidCredentials(data) {
                return migrateToCanonical(credentials)
            }
            _ = store.delete(Key.deprecatedCanonical)
        }

        let legacyAuthToken = try store.string(Key.legacyAuthToken).resolved()
        let legacyUserID = try store.string(Key.legacyUserID).resolved().flatMap(Int.init)
        guard let legacyAuthToken,
              !legacyAuthToken.isEmpty,
              let legacyUserID,
              legacyUserID >= 0 else {
            if legacyAuthToken != nil || legacyUserID != nil {
                _ = removeLegacyCredentials()
            }
            return nil
        }
        return migrateToCanonical(SessionCredentials(
            authToken: legacyAuthToken,
            userID: legacyUserID,
            recordID: ""
        ))
    }

    /// Migration/readback failure must preserve a complete login without claiming
    /// that a generated or deprecated identity was confirmed in the active slots.
    private func migrateToCanonical(_ credentials: SessionCredentials) -> SessionCredentials {
        if let written = persistCanonical(credentials),
           let confirmed = (try? currentCanonicalRecord())?.credentials,
           confirmed == written {
            return confirmed
        }
        return SessionCredentials(
            authToken: credentials.authToken,
            userID: credentials.userID,
            revision: credentials.revision,
            recordID: ""
        )
    }

    /// Confirms a freshly authenticated pair against the selected durable slot.
    /// Revision is assigned by persistence, while the caller supplies record ID.
    func confirmedCredentials(matching credentials: SessionCredentials) -> SessionCredentials? {
        guard !credentials.recordID.isEmpty,
              let confirmed = (try? currentCanonicalRecord())?.credentials,
              confirmed.recordID == credentials.recordID,
              confirmed.authToken == credentials.authToken,
              confirmed.userID == credentials.userID else { return nil }
        return confirmed
    }

    func persist(_ credentials: SessionCredentials) -> Bool {
        guard persistCanonical(credentials) != nil else { return false }
        // These mirrors support older app versions but are never read when a
        // canonical record exists.
        _ = store.setString(credentials.authToken, Key.legacyAuthToken)
        _ = store.setString(String(credentials.userID), Key.legacyUserID)
        return true
    }

    func remove() -> Bool {
        let currentRecord: Record?
        do { currentRecord = try currentCanonicalRecord() }
        catch { return false }
        var removedSupersededSlots = true
        for slot in Slot.allCases where slot != currentRecord?.slot {
            let removed = store.delete(slot.key)
            removedSupersededSlots = removed && removedSupersededSlots
        }
        let removedDeprecatedCanonical = store.delete(Key.deprecatedCanonical)
        let removedLegacy = removeLegacyCredentials()
        guard removedSupersededSlots,
              removedDeprecatedCanonical,
              removedLegacy else {
            // Keep the current complete pair when ancillary cleanup fails. This
            // avoids falling back to a superseded account on this or the next launch.
            return false
        }
        guard let currentRecord else { return true }
        return store.delete(currentRecord.slot.key)
    }

    private func persistCanonical(_ credentials: SessionCredentials) -> SessionCredentials? {
        guard credentials.isValid else { return nil }
        let currentRecord: Record?
        do { currentRecord = try currentCanonicalRecord() }
        catch { return nil }
        let currentRevision = currentRecord?.credentials.revision ?? 0
        guard currentRevision < UInt64.max else { return nil }
        let revisedCredentials = SessionCredentials(
            authToken: credentials.authToken,
            userID: credentials.userID,
            revision: currentRevision + 1,
            recordID: credentials.recordID.isEmpty ? UUID().uuidString : credentials.recordID
        )
        guard let data = try? JSONEncoder().encode(revisedCredentials) else {
            return nil
        }
        let destination = currentRecord?.slot.alternate ?? .primary
        guard store.setData(data, destination.key) else { return nil }
        _ = store.delete(Key.deprecatedCanonical)
        return revisedCredentials
    }

    private func currentCanonicalRecord() throws -> Record? {
        var records = [Record]()
        records.reserveCapacity(Slot.allCases.count)
        let values = try Slot.allCases.map { ($0, try store.data($0.key).resolved()) }
        for (slot, value) in values {
            guard let data = value else { continue }
            guard let credentials = decodeValidCredentials(data) else {
                _ = store.delete(slot.key)
                continue
            }
            records.append(Record(slot: slot, credentials: credentials))
        }
        return records.max { lhs, rhs in
            if lhs.credentials.revision != rhs.credentials.revision {
                return lhs.credentials.revision < rhs.credentials.revision
            }
            // Synchronizable keychains can receive equal revisions from two
            // devices. A stable tie-breaker keeps selection deterministic.
            return lhs.credentials.recordID < rhs.credentials.recordID
        }
    }

    private func decodeValidCredentials(_ data: Data) -> SessionCredentials? {
        guard let credentials = try? JSONDecoder().decode(
            SessionCredentials.self,
            from: data
        ), credentials.isValid else { return nil }
        return credentials
    }

    private func removeLegacyCredentials() -> Bool {
        let removedAuthToken = store.delete(Key.legacyAuthToken)
        let removedUserID = store.delete(Key.legacyUserID)
        return removedAuthToken && removedUserID
    }
}
