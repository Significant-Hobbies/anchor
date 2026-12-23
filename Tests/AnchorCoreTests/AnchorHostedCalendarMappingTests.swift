#if !os(watchOS)
import Foundation
import Testing
@testable import AnchorCore

@Suite("Hosted Calendar private mapping") @MainActor struct AnchorHostedCalendarMappingTests {
    @Test func immutableBaselineAndDeterministicNewLinksRecoverAcrossReplicas() throws {
        let epoch = UUID().uuidString.lowercased(), installation = UUID(), oldID = UUID()
        let migrated = AnchorHostedCalendarMapping.Link(blockID: oldID, eventKey: "apple-eventkit\u{1F}calendar\u{1F}migrated")
        let removed = "account\u{1F}calendar\u{1F}removed"
        let baseline = AnchorHostedCalendarMapping.Baseline.make(epoch: epoch, installation: installation, links: [migrated], suppressed: [removed])
        let base = try AnchorHostedCalendarMapping.baselineRevision(baseline)
        let mapping = try #require(try AnchorHostedCalendarMapping.recover(epoch: epoch, fingerprint: nil, installation: installation, revisions: [base]))
        let event = "account\u{1F}calendar\u{1F}new-event"
        let newID = baseline.blockID(for: event)
        let link = AnchorHostedCalendarMapping.Link(blockID: newID, eventKey: event)
        let stored = try mapping.linkRevision(link)
        let successorID = baseline.blockID(for: event, after: newID)
        let successor = try mapping.linkRevision(.init(blockID: successorID, eventKey: event, predecessorID: newID))
        let other = try #require(try AnchorHostedCalendarMapping.recover(epoch: epoch, fingerprint: mapping.fingerprint,
                                                                     installation: UUID(), revisions: [base, stored, successor, stored]))
        #expect(other.baseline.appleInstallation == installation)
        #expect(other.baseline.suppressedKeys == [removed])
        #expect(Set(other.links.map(\.blockID)) == [oldID, newID, successorID])
        #expect(other.baseline.blockID(for: event) == newID)
        #expect(newID != oldID)
        #expect(successorID != newID)
        #expect(other.baseline.blockID(for: event, after: newID) == successorID)
        #expect(other.fingerprint == mapping.fingerprint)
        #expect(throws: AnchorHostedCalendarMapping.MappingError.self) {
            try AnchorHostedCalendarMapping.recover(epoch: epoch, fingerprint: String(repeating: "0", count: 64), installation: UUID(), revisions: [base, stored])
        }
        let replacement = AnchorHostedCalendarMapping.Baseline.make(epoch: epoch, installation: installation, links: [], suppressed: [])
        #expect(try replacement.fingerprint != mapping.fingerprint)
        #expect(throws: AnchorHostedCalendarMapping.MappingError.self) {
            try AnchorHostedCalendarMapping.recover(epoch: epoch, fingerprint: nil, installation: installation,
                revisions: [base, AnchorHostedCalendarMapping.baselineRevision(replacement)])
        }
    }
    @Test func corruptedOrReassignedPrivateLinkIsRejected() throws {
        let epoch = UUID().uuidString.lowercased(), installation = UUID()
        let baseline = AnchorHostedCalendarMapping.Baseline.make(epoch: epoch, installation: installation, links: [], suppressed: [])
        let initial = try AnchorHostedCalendarMapping.baselineRevision(baseline)
        let mapping = try #require(try AnchorHostedCalendarMapping.recover(epoch: epoch, fingerprint: nil, installation: installation, revisions: [initial]))
        let link = AnchorHostedCalendarMapping.Link(blockID: UUID(), eventKey: "account\u{1F}calendar\u{1F}event")
        #expect(throws: AnchorHostedCalendarMapping.MappingError.self) { try mapping.linkRevision(link) }
        let forged = AnchorPrivateAnnotations.Revision(key: "calendarMap/\(epoch)/\(mapping.fingerprint)/link/\(link.blockID.uuidString.lowercased())",
            id: UUID(), modifiedAt: .now, payload: try AnchorContinuityRecords.encode(link))
        #expect(throws: AnchorHostedCalendarMapping.MappingError.self) {
            try AnchorHostedCalendarMapping.recover(epoch: epoch, fingerprint: mapping.fingerprint, installation: installation, revisions: [initial, forged])
        }
    }
}
#endif
