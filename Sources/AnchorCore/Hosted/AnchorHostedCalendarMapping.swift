#if !os(watchOS)
import CryptoKit
import Foundation
import Security

/// Provider identities are retained exclusively in the owner-bound encrypted
/// annotation mirror. The hosted authority receives opaque record IDs and a
/// random-seeded commitment to the original private mapping.
struct AnchorHostedCalendarMapping {
    struct Link: Codable, Equatable, Sendable {
        let blockID: UUID
        let eventKey: String
        var predecessorID: UUID? = nil
    }
    struct Baseline: Codable, Equatable, Sendable {
        let epoch: String
        let seed: Data
        let appleInstallation: UUID
        let links: [Link]
        let suppressedKeys: [String]
        var fingerprint: String {
            get throws { Self.hash(try AnchorContinuityRecords.encode(self)) }
        }
        static func hash(_ bytes: Data) -> String {
            SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        }
        static func make(epoch: String, installation: UUID, links: [Link], suppressed: Set<String>) -> Baseline {
            Baseline(epoch: epoch, seed: SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) },
                     appleInstallation: installation, links: links.sorted { $0.blockID.uuidString < $1.blockID.uuidString },
                     suppressedKeys: suppressed.sorted())
        }
        func blockID(for eventKey: String, after predecessor: UUID? = nil) -> UUID {
            let suffix = predecessor.map { "\nreplacement/" + $0.uuidString.lowercased() } ?? ""
            let bytes = Array(HMAC<SHA256>.authenticationCode(
                for: Data(("anchor-hosted-calendar-v1\n" + epoch + "\n" + eventKey + suffix).utf8),
                using: SymmetricKey(data: seed)).prefix(16))
            return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5],
                               (bytes[6] & 0x0f) | 0x40, bytes[7], (bytes[8] & 0x3f) | 0x80,
                               bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
        }
    }
    enum MappingError: LocalizedError {
        case unavailable, ambiguous, incomplete, appleSourceChanged, tooLarge
        var errorDescription: String? {
            switch self {
            case .unavailable: "The private calendar mapping is unavailable. Synchronize this device and try again."
            case .ambiguous: "Calendar identity is ambiguous. Previous shared entries were kept."
            case .incomplete: "The original calendar mapping is incomplete. Use the device that imported those entries."
            case .appleSourceChanged: "Apple Calendar publishing belongs to the original installation. Reconcile on that device; events can still be previewed here."
            case .tooLarge: "The private calendar mapping is too large to synchronize safely. Previously imported entries were kept."
            }
        }
    }
    let baseline: Baseline
    var links: [Link]
    let fingerprint: String
    static func digest(_ ids: [UUID]) -> String {
        Baseline.hash(Data(ids.map { $0.uuidString.lowercased() }.sorted().joined(separator: "\n").utf8))
    }
    private static func prefix(_ epoch: String) -> String { "calendarMap/" + epoch + "/" }
    static func recover(epoch: String, fingerprint: String?, installation: UUID,
                        revisions: [AnchorPrivateAnnotations.Revision]) throws -> Self? {
        let prefix = Self.prefix(epoch)
        let candidates = try revisions.filter { $0.key == prefix + "baseline" }.map { revision in
            guard let bytes = revision.payload else { throw MappingError.ambiguous }
            return try JSONDecoder().decode(Baseline.self, from: bytes)
        }
        let matching = try candidates.filter {
            guard $0.epoch == epoch, $0.seed.count == 32 else { throw MappingError.ambiguous }
            if let fingerprint { return try $0.fingerprint == fingerprint }
            return $0.appleInstallation == installation
        }
        guard let baseline = matching.first else {
            if fingerprint != nil { throw MappingError.unavailable }
            return nil
        }
        guard matching.allSatisfy({ $0 == baseline }) else { throw MappingError.ambiguous }
        let pin = try baseline.fingerprint
        let linkPrefix = prefix + pin + "/link/"
        let extra = try revisions.filter { $0.key.hasPrefix(linkPrefix) }.map { revision -> Link in
            guard let bytes = revision.payload else { throw MappingError.ambiguous }
            let link = try JSONDecoder().decode(Link.self, from: bytes)
            guard revision.key == linkPrefix + link.blockID.uuidString.lowercased(),
                  link.blockID == baseline.blockID(for: link.eventKey, after: link.predecessorID) else { throw MappingError.ambiguous }
            return link
        }
        var byID: [UUID: Link] = [:]
        for link in baseline.links + extra {
            guard GoogleCalendarEvent.linkedCalendar(link.eventKey) != nil,
                  byID[link.blockID] == nil || byID[link.blockID] == link else { throw MappingError.ambiguous }
            byID[link.blockID] = link
        }
        for link in extra {
            if let predecessor = link.predecessorID {
                guard predecessor != link.blockID, byID[predecessor]?.eventKey == link.eventKey else { throw MappingError.ambiguous }
            }
        }
        return Self(baseline: baseline, links: Array(byID.values), fingerprint: pin)
    }
    static func baselineRevision(_ baseline: Baseline) throws -> AnchorPrivateAnnotations.Revision {
        let payload = try AnchorContinuityRecords.encode(baseline)
        // Each encrypted CloudKit record must fit independently. Do not
        // truncate a baseline or lose its prior identities to make it fit.
        guard payload.count <= 300_000 else { throw MappingError.tooLarge }
        return .init(key: prefix(baseline.epoch) + "baseline", id: UUID(), modifiedAt: revisionDate(), payload: payload)
    }
    func linkRevision(_ link: Link) throws -> AnchorPrivateAnnotations.Revision {
        guard link.blockID == baseline.blockID(for: link.eventKey, after: link.predecessorID) else { throw MappingError.ambiguous }
        let payload = try AnchorContinuityRecords.encode(link)
        guard payload.count <= 20_000 else { throw MappingError.tooLarge }
        return .init(key: Self.prefix(baseline.epoch) + fingerprint + "/link/" + link.blockID.uuidString.lowercased(),
                     id: UUID(), modifiedAt: Self.revisionDate(), payload: payload)
    }
    private static func revisionDate() -> Date {
        Date(timeIntervalSince1970: (Date().timeIntervalSince1970 * 1000).rounded() / 1000)
    }

    /// EventKit's identifiers are installation-local and may be ambiguous
    /// after account/calendar reconstruction. A non-migrating identity is
    /// distinct from the hosted signing key, so routine re-enrollment on
    /// the original installation can still recover its encrypted map.
    static func installationIdentity() throws -> UUID {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.significanthobbies.anchor.hosted-calendar-installation",
            kSecAttrAccount as String: "identity", kSecUseDataProtectionKeychain as String: true]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query.merging([kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne]) { _, next in next } as CFDictionary, &result)
        if status == errSecSuccess, let bytes = result as? Data, let value = String(data: bytes, encoding: .utf8),
           let id = UUID(uuidString: value) { return id }
        guard status == errSecItemNotFound else { throw MappingError.unavailable }
        let id = UUID()
        let insert = SecItemAdd(query.merging([kSecValueData as String: Data(id.uuidString.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]) { _, next in next } as CFDictionary, nil)
        if insert == errSecDuplicateItem { return try installationIdentity() }
        guard insert == errSecSuccess else { throw MappingError.unavailable }
        return id
    }
}
#endif
