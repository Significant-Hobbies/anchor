#if !os(watchOS)
import AnchorCore
import SwiftData
import SwiftUI

/// Calendar selection is local to this device. Copies imported on a different
/// device stay visible unless the owner explicitly hides their source here.
@MainActor
struct CalendarBlockVisibility: DynamicProperty {
    @AppStorage(CalendarSyncCoordinator.accountsKey) private var accountsData = Data()
    @AppStorage(CalendarSyncCoordinator.disconnectedAccountsKey) private var disconnectedData = Data()
    @AppStorage(CalendarSyncCoordinator.appleSelectionKey) private var appleData = Data()
    @Query private var removals: [RemovedCalendarOccurrence]

    var removedKeys: Set<String> { Set(removals.map(\.eventKey)) }
    var removedBlockIDs: Set<String> { Set(removals.flatMap(\.removedBlockIDs)) }

    static func marker(_ id: UUID) -> String { "hidden-calendar/" + id.uuidString.lowercased() }

    static func editedKey(_ key: String) -> String { "edited-calendar/" + key }

    static func isHidden(_ key: String, in markers: Set<String>) -> Bool {
        markers.contains(key) || markers.contains(editedKey(key))
    }

    static func normalized(_ title: String) -> String {
        title.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static func represents(_ block: PlanBlock, preview: PlanBlock, imported: Bool) -> Bool {
        if let key = preview.externalEventKey, key == block.externalEventKey { return true }
        guard block.plannedStart == preview.plannedStart, normalized(block.title) == normalized(preview.title) else { return false }
        return block.plannedEnd == preview.plannedEnd || imported
    }

    // Device previews never enter the shared store.
    static func previews(_ events: [GoogleCalendarEvent], excluding removed: Set<String>) -> [PlanBlock] {
        events.compactMap { event in
            guard !isHidden(event.linkKey, in: removed), !event.isAllDay, !event.isCancelled,
                  event.end > event.start else { return nil }
            let block = PlanBlock(title: event.title, plannedStart: event.start,
                                  plannedSeconds: Int(event.end.timeIntervalSince(event.start)), kind: .commitment)
            block.externalEventKey = event.linkKey
            return block
        }
    }

    static func additional(_ previews: [PlanBlock], alongside plans: [PlanBlock], imported: Set<UUID>) -> [PlanBlock] {
        previews.filter { event in
            !plans.contains {
                represents($0, preview: event, imported: $0.externalEventKey != nil || imported.contains($0.id))
            }
        }
    }

    /// Suppress the displayed occurrence and its paired provider copy. A preview
    /// gets a fresh UUID on every refresh, so only its provider key is durable.
    static func removalKeys(for block: PlanBlock, preview: Bool, mappedKey: String?,
                            events: [GoogleCalendarEvent], plans: [PlanBlock]) -> Set<String> {
        var keys: Set<String> = preview ? [] : [marker(block.id)]
        let source = block.externalEventKey ?? mappedKey
        if let source { keys.insert(source) }
        let timed = events.filter { !$0.isAllDay && !$0.isCancelled }
        let exact = timed.first { $0.linkKey == source }
        let matching = timed.filter {
            $0.start == (exact?.start ?? block.plannedStart) &&
            normalized($0.title) == normalized(exact?.title ?? block.title)
        }
        if let exact {
            let mirrors = matching.filter {
                $0.end == exact.end && ($0.accountID == AppleCalendarStore.account) != (exact.accountID == AppleCalendarStore.account)
            }
            if mirrors.count == 1 { keys.insert(mirrors[0].linkKey) }
        } else if source == nil {
            let sameDuration = matching.filter { $0.end == block.plannedEnd }
            let candidates = sameDuration.isEmpty ? matching : sameDuration
            // Imported replicas may lack a private provider map. Never guess
            // between unrelated meetings in the same slot.
            if candidates.count == 1 || (candidates.count == 2 && candidates[0].end == candidates[1].end &&
                (candidates[0].accountID == AppleCalendarStore.account) != (candidates[1].accountID == AppleCalendarStore.account)) {
                keys.formUnion(candidates.map(\.linkKey))
            }
        }
        if !preview, let copy = mirrors(plans)[block.id] {
            keys.insert(marker(copy.id))
            if let key = copy.externalEventKey { keys.insert(key) }
        }
        return keys
    }

    static func remember(_ keys: Set<String>, in container: ModelContainer) throws {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        let known = Set(try context.fetch(FetchDescriptor<RemovedCalendarOccurrence>()).map(\.eventKey))
        // Private visibility markers never tombstone a shared block or its history.
        for key in keys.subtracting(known) {
            context.insert(RemovedCalendarOccurrence(eventKey: key))
        }
        try context.save()
    }

    func filter(_ blocks: [PlanBlock]) -> [PlanBlock] {
        Self.filter(blocks, accountsData: accountsData, disconnectedData: disconnectedData, appleData: appleData, removed: removedKeys)
    }

    static func filter(_ blocks: [PlanBlock], accountsData: Data, disconnectedData: Data, appleData: Data = Data(),
                       removed: Set<String>, combine: Bool = true) -> [PlanBlock] {
        let accounts = (try? JSONDecoder().decode([ConnectedGoogleAccount].self, from: accountsData)) ?? []
        let disconnected = (try? JSONDecoder().decode(Set<String>.self, from: disconnectedData)) ?? []
        return Self.filter(blocks, accounts: accounts, disconnected: disconnected, appleSelection: try? JSONDecoder().decode(Set<String>.self, from: appleData), removed: removed, combine: combine)
    }

    static func filter(_ blocks: [PlanBlock], accounts: [ConnectedGoogleAccount],
                       disconnected: Set<String>, appleSelection: Set<String>? = nil, removed: Set<String>, combine: Bool = true) -> [PlanBlock] {
        let selections = Dictionary(accounts.map { ($0.id, Set($0.selectedCalendarIDs)) },
                                    uniquingKeysWith: { first, _ in first })
        let visible = blocks.filter { block in
            if removed.contains(marker(block.id)) { return false }
            guard let key = block.externalEventKey else { return true }
            if removed.contains(key) { return false }
            guard let source = GoogleCalendarEvent.linkedCalendar(key),
                  CalendarSyncPolicy.isUntouched(block.snapshot()) else { return true }
            if source.accountID == AppleCalendarStore.account, let appleSelection {
                return appleSelection.contains(source.calendarID)
            }
            if let selected = selections[source.accountID] { return selected.contains(source.calendarID) }
            return !disconnected.contains(source.accountID)
        }
        guard combine else { return visible }
        let hidden = Set(mirrors(visible).values.map(\.id))
        return visible.filter { !hidden.contains($0.id) }
    }

    /// Preserve both provider links so either can be deselected independently.
    /// Match only across providers, never two entries from the same source.
    private struct Slot: Hashable {
        let title: String
        let start: Date
        let seconds: Int
    }

    static func mirrors(_ blocks: [PlanBlock]) -> [UUID: PlanBlock] {
        var apple: [Slot: [PlanBlock]] = [:]
        var google: [Slot: [PlanBlock]] = [:]
        for block in blocks {
            guard let key = block.externalEventKey, let source = GoogleCalendarEvent.linkedCalendar(key) else { continue }
            let slot = Slot(title: block.title, start: block.plannedStart, seconds: block.plannedSeconds)
            if source.accountID == AppleCalendarStore.account {
                apple[slot, default: []].append(block)
            } else {
                google[slot, default: []].append(block)
            }
        }
        func byKey(_ lhs: PlanBlock, _ rhs: PlanBlock) -> Bool {
            (lhs.externalEventKey ?? "") < (rhs.externalEventKey ?? "")
        }
        var pairs = [UUID: PlanBlock]()
        for (slot, copies) in apple {
            guard let matches = google[slot] else { continue }
            for (local, direct) in zip(copies.sorted(by: byKey), matches.sorted(by: byKey)) {
                let localFree = CalendarSyncPolicy.isUntouched(local.snapshot())
                let directFree = CalendarSyncPolicy.isUntouched(direct.snapshot())
                if directFree && (!localFree || local.reminderExternalIdentifier != nil) {
                    pairs[local.id] = direct
                } else if localFree {
                    pairs[direct.id] = local
                }
            }
        }
        return pairs
    }
}
#endif
