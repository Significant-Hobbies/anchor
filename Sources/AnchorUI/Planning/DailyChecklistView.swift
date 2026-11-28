#if !os(watchOS)
import AnchorCore
import SwiftData
import SwiftUI

struct DailyChecklistScreen: View {
    @Environment(\.modelContext) private var context
    @Environment(\.anchorTheme) private var theme

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Space.md) {
                #if os(macOS)
                Text("Daily checklist").font(.title.bold())
                #endif
                if let url = context.plannerSidecarURL {
                    DailyChecklistView(store: DailyChecklistStore(storeURL: url))
                } else {
                    Text("The checklist is unavailable while Anchor is using a temporary planner.")
                        .foregroundStyle(theme.textSecondary)
                }
            }
            .padding(Space.lg)
            .frame(maxWidth: 560, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(theme.canvas)
        .accessibilityIdentifier("anchor.checklist")
    }
}

private struct DailyChecklistView: View {
    @Environment(\.anchorTheme) private var theme
    @Environment(\.scenePhase) private var scenePhase
    let store: DailyChecklistStore
    @State private var checklist: DailyChecklist?
    @State private var yesterday = false
    @State private var isEditing = false
    @State private var canRecover = false
    @State private var title = ""
    @State private var message: String?
    var body: some View {
        TimelineView(.everyMinute) { clock in
            let dates = DailyChecklist.availableDates(at: clock.date)
            let key = yesterday ? (dates.last ?? "") : (dates.first ?? "")
            Card {
                VStack(alignment: .leading, spacing: Space.sm) {
                    if let checklist {
                        HStack(spacing: Space.sm) {
                            Picker("Checklist day", selection: $yesterday) {
                                Text("Today").tag(false)
                                Text("Yesterday").tag(true)
                            }
                            .labelsHidden()
                            .pickerStyle(.segmented)
                            .frame(maxWidth: 250)
                            Spacer(minLength: 0)
                            if !checklist.items.isEmpty || isEditing {
                                Button(isEditing ? "Done" : "Edit") { isEditing.toggle() }
                            }
                        }

                        ForEach(checklist.items) { item in
                            row(item, date: key)
                            Divider()
                        }

                        HStack(spacing: Space.xs) {
                            TextField("New checklist item", text: $title)
                                .textFieldStyle(.roundedBorder)
                                .onSubmit(add)
                            Button("Add", action: add)
                                .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }

                    if let message {
                        Text(message).font(.footnote).foregroundStyle(theme.caution)
                    }
                    if checklist == nil {
                        if canRecover {
                            Button("Start a new checklist") { save { try store.recover() } }
                        } else {
                            Button("Retry", action: reload)
                        }
                    }
                }
            }
        }
        .onAppear(perform: reload)
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { reload() }
        }
    }

    private var rowHeight: CGFloat {
        #if os(macOS)
        32
        #else
        44
        #endif
    }

    private func row(_ item: DailyChecklist.Item, date: String) -> some View {
        let isChecked = item.isChecked(on: date)
        return HStack {
            Button {
                save { try store.setChecked(!isChecked, itemID: item.id, on: date) }
            } label: {
                HStack(spacing: Space.xs) {
                    Image(systemName: isChecked ? "checkmark.square.fill" : "square")
                        .foregroundStyle(isChecked ? theme.positive : theme.textSecondary)
                        .accessibilityHidden(true)
                    Text(item.title)
                        .strikethrough(isChecked)
                        .foregroundStyle(isChecked ? theme.textSecondary : theme.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, minHeight: rowHeight, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(isChecked ? "Checked" : "Unchecked")

            if isEditing {
                Button("Remove \(item.title)", systemImage: "minus.circle") {
                    save { try store.remove(item.id) }
                }
                .buttonStyle(.plain)
                .labelStyle(.iconOnly)
                .foregroundStyle(theme.caution)
            }
        }
    }

    private func add() {
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if save({ try store.add(title) }) { title = "" }
    }

    private func reload() {
        do {
            checklist = try store.load()
            message = nil
            canRecover = false
        } catch is DecodingError {
            checklist = nil
            canRecover = true
            message = "Anchor couldn’t read the saved checklist. Starting a new one keeps a copy of the original file."
        } catch {
            checklist = nil
            canRecover = false
            message = "Couldn’t open the checklist."
        }
    }

    @discardableResult
    private func save(_ change: () throws -> DailyChecklist) -> Bool {
        do {
            checklist = try change()
            message = nil
            return true
        } catch DailyChecklistStore.EditError.dateClosed {
            message = "You can only check items for today and yesterday."
        } catch DailyChecklistStore.EditError.itemRemoved {
            reload()
        } catch is DecodingError {
            reload()
        } catch {
            message = "Couldn’t save the checklist. Try again."
        }
        return false
    }
}
#endif
