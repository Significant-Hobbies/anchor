#if !os(watchOS)
import AnchorCore
import SwiftData
import SwiftUI

#if DEBUG
// Manual demo sessions get disposable sidecars alongside their in-memory models.
private let demoPlannerURL = FileManager.default.temporaryDirectory
    .appendingPathComponent("anchor-demo-" + UUID().uuidString)
#endif

extension ModelContext {
    var plannerSidecarURL: URL? {
        guard let config = container.configurations.first else { return nil }
        if !config.isStoredInMemoryOnly { return config.url }
        #if DEBUG
        if DemoData.isRequested { return demoPlannerURL }
        #endif
        return nil
    }

    var plannerModelContainer: ModelContainer? {
        container.configurations.first?.isStoredInMemoryOnly == false ? container : nil
    }

    var plannerCheckInStore: PlannerCheckInStore? {
        plannerSidecarURL.map { PlannerCheckInStore(storeURL: $0, container: plannerModelContainer) }
    }

    func savePlannerCheckIn(_ record: PlannerCheckIn, replacing previous: PlannerCheckIn?) throws {
        guard let store = plannerCheckInStore else { throw CocoaError(.fileWriteUnknown) }
        try store.save(record, replacing: previous)
        NotificationCenter.default.post(name: .plannerCheckInsChanged, object: nil)
    }
}

extension Notification.Name {
    static let plannerCheckInsChanged = Notification.Name("anchor.planner.check-ins.changed")
}

extension PlannerCheckIn {
    init(block: PlanBlock) {
        self.init(id: block.id, title: block.title, plannedStart: block.plannedStart,
                  outcome: .successful, reason: "")
    }
}

struct PlannerCheckInSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.anchorTheme) private var theme
    @Environment(AnchorICloudSyncStatus.self) private var iCloudStatus: AnchorICloudSyncStatus?
    let entry: PlannerCheckIn
    let alternates: [PlannerCheckIn]
    @State private var previous: PlannerCheckIn?
    let onSave: (PlannerCheckIn, PlannerCheckIn?) throws -> Void
    @State private var outcome: PlannerOutcome?
    @State private var reason: String
    @State private var saveError: String?

    init(entry: PlannerCheckIn, previous: PlannerCheckIn?, alternates: [PlannerCheckIn] = [],
         onSave: @escaping (PlannerCheckIn, PlannerCheckIn?) throws -> Void) {
        self.entry = entry
        self.alternates = alternates
        _previous = State(initialValue: previous)
        self.onSave = onSave
        _outcome = State(initialValue: previous?.outcome)
        _reason = State(initialValue: previous?.reason ?? "")
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Space.md) {
                    Text(entry.title).font(.title2.weight(.semibold))
                    ForEach(PlannerOutcome.allCases, id: \.self) { choice in
                        Button {
                            outcome = choice
                        } label: {
                            HStack {
                                Label(choice.rawValue, systemImage: choice.symbol)
                                Spacer()
                                Image(systemName: outcome == choice ? "checkmark.circle.fill" : "circle")
                            }
                            .padding(Space.md)
                            .background(theme.surface, in: .rect(cornerRadius: Radius.md))
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(outcome == choice ? .isSelected : [])
                    }
                    if outcome == .blocked {
                        TextField("What blocked you?", text: $reason, axis: .vertical)
                            .lineLimit(2...5).textFieldStyle(.roundedBorder)
                    }
                    if !alternates.isEmpty {
                        DisclosureGroup("Other saved versions") {
                            ForEach(Array(alternates.enumerated()), id: \.offset) { _, version in
                                Button {
                                    outcome = version.outcome
                                    reason = version.reason
                                } label: {
                                    VStack(alignment: .leading) {
                                        Text(version.outcome.rawValue)
                                        if !version.reason.isEmpty {
                                            Text(version.reason).foregroundStyle(theme.textSecondary)
                                        }
                                    }
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .font(.footnote)
                    }
                    Text(iCloudStatus == nil ? "Check-ins are saved on this device." : "Check-ins sync through your private iCloud.").font(.footnote).foregroundStyle(theme.textSecondary)
                    if let saveError {
                        Text(saveError).foregroundStyle(theme.negative)
                    }
                }
                .padding(Space.lg)
            }
            .background(theme.canvas)
            .navigationTitle("Check in")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        guard let outcome else { return }
                        do {
                            try onSave(PlannerCheckIn(id: entry.id, title: entry.title, plannedStart: entry.plannedStart,
                                                      outcome: outcome, reason: reason), previous)
                            dismiss()
                        } catch PlannerCheckInStore.ValidationError.changedElsewhere {
                            saveError = "This check-in changed. Reopen it to see the latest version."
                        } catch {
                            saveError = "Couldn’t save this check-in. Your draft is still here."
                        }
                    }
                    .disabled(outcome == nil || (outcome == .blocked && reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 360, minHeight: 400)
        #endif
    }
}
#endif
