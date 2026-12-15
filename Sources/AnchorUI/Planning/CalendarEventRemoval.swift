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

    @MainActor
    init?(_ block: PlanBlock, context: ModelContext) {
        guard let key = block.externalEventKey else { return nil }
        id = key
        title = block.title
        let start = block.plannedStart
        let query = FetchDescriptor<PlanBlock>(predicate: #Predicate { $0.plannedStart == start && $0.externalEventKey != nil })
        let defaults = UserDefaults.standard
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
                Alert(title: Text("Remove this event from Anchor?"),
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
                Text("Open the event and try again.")
            }
    }
}
#endif
