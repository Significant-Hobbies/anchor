#if !os(watchOS)
import AnchorCore
import SwiftData
import SwiftUI

/// Snapshot the occurrence before presenting a confirmation. Calendar refresh
/// can update or remove the SwiftData object while the dialog is open.
struct CalendarEventRemoval: Identifiable {
    let id: String
    let title: String

    let mirrorKey: String?
    let local: PlanBlockRecord?

    @MainActor
    init?(_ block: PlanBlock, context: ModelContext, defaults: UserDefaults = .standard) {
        title = block.title
        guard let key = block.externalEventKey else {
            id = block.id.uuidString
            local = block.snapshot()
            mirrorKey = nil
            return
        }
        local = nil
        id = key
        let start = block.plannedStart
        let query = FetchDescriptor<PlanBlock>(predicate: #Predicate { $0.plannedStart == start && $0.externalEventKey != nil })
        let candidates = CalendarBlockVisibility.filter(
            (try? context.fetch(query)) ?? [],
            accountsData: defaults.data(forKey: CalendarSyncCoordinator.accountsKey) ?? Data(),
            disconnectedData: defaults.data(forKey: CalendarSyncCoordinator.disconnectedAccountsKey) ?? Data(),
            appleData: defaults.data(forKey: CalendarSyncCoordinator.appleSelectionKey) ?? Data(),
            removed: Set((try? context.fetch(FetchDescriptor<RemovedCalendarOccurrence>()))?.map(\.eventKey) ?? []),
            combine: false
        )
        mirrorKey = CalendarBlockVisibility.mirrors(candidates)[block.id]?.externalEventKey
    }
}

struct CalendarEventRemovalDialog: ViewModifier {
    @Environment(\.modelContext) private var context
    @Binding var request: CalendarEventRemoval?
    @State private var failed = false
    let onRemove: () -> Void

    func body(content: Content) -> some View {
        content
            .alert(item: $request) { event in
                if let block = event.local {
                    let scope = block.templateID == nil ? "" : " Other dates in the series stay scheduled."
                    let logged = block.actualStartedAt == nil ? "" : " Time logged directly on this entry will also be removed."
                    return Alert(title: Text("Delete scheduled entry?"),
                                 message: Text("Delete “\(event.title)” from your schedule?\(scope)\(logged) Focus sessions and separate Done entries stay in History."),
                                 primaryButton: .destructive(Text("Delete")) {
                                     do {
                                         try DayPlanService(context: context).deleteScheduledEntry(block)
                                         onRemove()
                                     } catch { failed = true }
                                 }, secondaryButton: .cancel())
                }
                return Alert(title: Text("Remove this event from Anchor?"),
                      message: Text((event.mirrorKey == nil ? "" : "Apple and Google have matching entries. ") + "Anchor will delete “\(event.title)” from your planner, including any entry details and manually logged time. Linked focus sessions stay in History. The event stays in its original calendar, and future imports will skip this occurrence."),
                      primaryButton: .destructive(Text(event.mirrorKey == nil ? "Remove from Anchor" : "Remove both copies from Anchor")) {
                          do {
                              try DayPlanService(context: context).removeImportedEvent(key: event.id, mirrorKey: event.mirrorKey)
                              onRemove()
                          } catch { failed = true }
                      }, secondaryButton: .cancel())
            }
            .alert("Couldn’t remove this event", isPresented: $failed) {
                Button("OK") {}
            } message: {
                Text("The entry may have changed. Finish any active timer, then reopen the entry and try again.")
            }
    }
}
#endif
