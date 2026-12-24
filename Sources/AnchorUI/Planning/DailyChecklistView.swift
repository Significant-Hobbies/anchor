#if !os(watchOS)
import AnchorCore
import CoreData
import SwiftData
import SwiftUI

struct ChecklistEntryDraftKey: Hashable {
    let item: UUID
    let date: String
}

struct DailyChecklistScreen: View {
    @Environment(\.anchorWorkspaceMaxWidth) private var workspaceMaxWidth
    @Environment(\.modelContext) private var context
    @Environment(\.anchorTheme) private var theme
    @Binding var textDrafts: [ChecklistEntryDraftKey: String]
    var openHabits: (() -> Void)? = nil

    var startsEditing = false

    var body: some View {
        ScrollView {
            Group {
                if let url = context.plannerSidecarURL {
                    DailyChecklistView(store: DailyChecklistStore(storeURL: url, container: context.plannerModelContainer), isEditing: startsEditing, textDrafts: $textDrafts, openHabits: openHabits)
                } else {
                    Text("The checklist is unavailable while Anchor is using a temporary planner.")
                        .foregroundStyle(theme.textSecondary)
                }
            }
            .font(.body)
            .padding(.vertical, Space.lg)
            .padding(.horizontal, Space.md)
            .frame(maxWidth: workspaceMaxWidth, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(theme.canvas)
        .accessibilityIdentifier("anchor.checklist")
    }
}

private struct DailyChecklistView: View {
    @Environment(\.anchorHostedReplicaMode) private var hostedReplica
    @Environment(\.anchorTheme) private var theme
    @Environment(\.scenePhase) private var scenePhase
    let store: DailyChecklistStore

    @State private var checklist: DailyChecklist?
    @State private var yesterday = false
    @State var isEditing = false
    @State private var compactGoals = true
    @ScaledMetric(relativeTo: .body) private var valueWidth = 96.0
    @State private var isAdding = false
    @FocusState private var addingTitle: Bool
    @State private var canRecover = false
    @State private var textStorage: DailyChecklistStore.TextStorageStatus = .available
    @State private var title = ""
    @State private var kind: DailyChecklist.Item.Kind = .checkbox
    @Binding var textDrafts: [ChecklistEntryDraftKey: String]
    var openHabits: (() -> Void)? = nil
    @State private var numberDrafts: [ChecklistEntryDraftKey: String] = [:]
    @State private var itemToRename: DailyChecklist.Item?
    @State private var openNote: ChecklistEntryDraftKey?
    @FocusState private var focusedNote: ChecklistEntryDraftKey?

    @State private var message: String?
    var body: some View {
        TimelineView(.everyMinute) { clock in
            let calendar = Calendar.current
            let day = yesterday ? calendar.date(byAdding: .day, value: -1, to: clock.date) ?? clock.date : clock.date
            VStack(alignment: .leading, spacing: Space.md) {
                header(day)
                if !yesterday, let openHabits {
                    DueHabitsButton(day: day, openHabits: openHabits)
                }
                if let checklist {
                    Card(padding: Space.md) {
                        checklistRows(checklist.items, day: day)
                            .onGeometryChange(for: Bool.self) { $0.size.width < 610 } action: { compactGoals = $0 }
                    }
                    if textStorage != .available { textStorageNotice }
                }
                unavailableTextDrafts(at: clock.date, items: checklist?.items ?? [])
                if let message {
                    Text(message).font(AnchorTypography.detail).foregroundStyle(theme.caution)
                }
                if checklist == nil {
                    if canRecover {
                        Button("Start a new checklist") { save { try store.recover() } }
                    } else {
                        Button("Retry", action: reload)
                    }
                }
            }
            .onChange(of: DailyChecklist.dateKey(for: day)) { _, _ in
                focusedNote = nil
                openNote = nil
                saveTextDrafts()
            }
        }
        .onAppear(perform: reload)
        .onDisappear {
            focusedNote = nil
            openNote = nil
            saveTextDrafts()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { reload() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .dailyChecklistChanged)) { _ in reload() }
        .onReceive(NotificationCenter.default.publisher(for: .NSPersistentStoreRemoteChange).receive(on: RunLoop.main)) { _ in reload() }
        .onChange(of: checklist?.items.isEmpty) { _, isEmpty in
            if isEmpty == true {
                isEditing = false
                isAdding = false
            }
        }
        .sheet(item: $itemToRename) { item in
            ChecklistRenameSheet(title: item.title) { name in
                var renameError: String?
                let saved = save(reportError: { renameError = $0 }) {
                    try store.rename(item.id, to: name)
                }
                return saved ? nil : renameError ?? message ?? "This checklist item is no longer available."
            }
        }
    }

    private func header(_ day: Date) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: Space.md) {
                heading(day)
                Spacer(minLength: 0)
                dayPicker.fixedSize()
            }
            VStack(alignment: .leading, spacing: Space.sm) {
                heading(day)
                dayPicker
            }
        }
        .padding(.bottom, Space.xs)
    }

    private func heading(_ day: Date) -> some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            #if os(macOS)
            Text("Daily checklist").font(AnchorTypography.pageTitle)
            #endif
            Text(day, format: .dateTime.weekday(.wide).month(.wide).day())
                .font(AnchorTypography.detail)
                .foregroundStyle(theme.textSecondary)
        }
    }

    private var dayPicker: some View {
        Picker("Checklist day", selection: Binding(
            get: { yesterday },
            set: { selected in
                guard selected != yesterday else { return }
                saveTextDrafts()
                yesterday = selected
            }
        )) {
            Text("Today").tag(false)
            Text("Yesterday").tag(true)
        }
        .labelsHidden()
        .pickerStyle(.menu)
        .accessibilityIdentifier("anchor.checklist.day")
    }

    private func checklistRows(_ items: [DailyChecklist.Item], day: Date) -> some View {
        let key = DailyChecklist.dateKey(for: day)
        let weekdays = DailyChecklist.mondayWeek(containing: day).map(ChecklistWeekday.init)
        let completed = items.count(where: { $0.isLogged(on: key) })
        let progressWord = items.contains(where: { $0.kind != .checkbox }) ? "logged" : "complete"
        return VStack(alignment: .leading, spacing: 0) {
            if !items.isEmpty {
                HStack {
                    ProgressView(value: Double(completed), total: Double(items.count))
                        .progressViewStyle(.linear)
                        .tint(theme.positive)
                        .frame(maxWidth: 112)
                        .accessibilityHidden(true)
                    Text("\(completed) of \(items.count) \(progressWord)")
                        .font(AnchorTypography.detail.weight(.medium).monospacedDigit())
                        .foregroundStyle(completed == items.count ? theme.positive : theme.textSecondary)
                    Spacer()
                    Button(isEditing || isAdding ? "Done" : "Edit") {
                        if isAdding { isAdding = false } else { isEditing.toggle() }
                    }
                        .buttonStyle(.plain)
                        .font(AnchorTypography.control)
                        .padding(.leading, Space.sm)
                        .frame(minHeight: rowHeight)
                }
                Divider()
            }

            ForEach(items) { item in
                row(item, date: key, day: day, weekdays: weekdays)
                if item.id != items.last?.id { Divider() }
            }

            if items.isEmpty {
                PlannerHint(symbol: "checklist", title: "Start your daily checklist",
                            detail: "Choose Checkbox for a task or Number for a daily measurement.")
                    .padding(.bottom, Space.sm)
            } else if !isEditing && !isAdding {
                Divider()
                Button("Add item", systemImage: "plus") { isAdding = true }
                    .buttonStyle(QuietButtonStyle(expands: false))
                    .padding(.top, Space.sm)
            }

            if items.isEmpty || isEditing || isAdding {
                composer
                    .onAppear { if isAdding { addingTitle = true } }
                    .padding(.top, items.isEmpty ? 0 : Space.md)
            }
        }
    }

    private var composer: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Space.sm) {
                titleInput.frame(minWidth: 140)
                kindPicker.fixedSize()
                addButton
            }
            VStack(alignment: .leading, spacing: Space.xs) {
                HStack(spacing: Space.sm) {
                    titleInput
                    addButton
                }
                kindPicker
            }
        }
        .padding(.horizontal, Space.sm)
        .padding(.vertical, Space.xs)
        .background(theme.surface, in: RoundedRectangle(cornerRadius: Radius.sm))
        .overlay {
            RoundedRectangle(cornerRadius: Radius.sm)
                .strokeBorder(theme.hairline, lineWidth: 1)
                .allowsHitTesting(false)
        }
    }

    private var titleInput: some View {
        HStack(spacing: Space.sm) {
            Image(systemName: "plus")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(theme.textSecondary)
                .accessibilityHidden(true)
            TextField("New checklist item", text: $title)
                .font(.body)
                .textFieldStyle(.plain)
                .focused($addingTitle)
                .onSubmit(add)
        }
    }

    private var kindPicker: some View {
        Picker("Item type", selection: $kind) {
            Text("Checkbox").tag(DailyChecklist.Item.Kind.checkbox)
            Text("Number").tag(DailyChecklist.Item.Kind.number)
        }
        .labelsHidden()
        .pickerStyle(.segmented)
        .accessibilityIdentifier("anchor.checklist.item-kind")
    }

    private var addButton: some View {
        Button("Add", action: add)
            .buttonStyle(QuietButtonStyle(expands: false))
            .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    private var rowHeight: CGFloat {
        #if os(macOS)
        42
        #else
        44
        #endif
    }

    private func row(_ item: DailyChecklist.Item, date: String, day: Date, weekdays: [ChecklistWeekday]) -> some View {
        let key = ChecklistEntryDraftKey(item: item.id, date: date)
        let note = checklist?.note(on: date, for: item)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Space.sm) {
                switch item.kind {
                case .checkbox, .text:
                    checkboxRow(item, date: date, weekdays: weekdays, noteKey: key, note: note)
                case .number:
                    rowLabel(Text(item.title)) {
                        numberWeekLabel(item.weekResult(ending: day))
                    }
                    ChecklistNumberField(
                        title: item.title,
                        value: item.number(on: date),
                        draft: Binding(get: { numberDrafts[key] }, set: { numberDrafts[key] = $0 })
                    ) { value in
                        save { try store.setNumber(value, itemID: item.id, on: date) }
                    }
                    .id(date)
                    noteButton(for: item, key: key, note: note)
                }

                if !isEditing && !compactGoals {
                    GoalItemMenu(title: item.title, itemID: item.id)
                        .frame(width: 138, alignment: .trailing)
                }
                if isEditing {
                    Button("Rename \(item.title)", systemImage: "pencil") {
                        itemToRename = item
                    }
                    .buttonStyle(.plain)
                    .labelStyle(.iconOnly)
                    .foregroundStyle(theme.textSecondary)

                    Button("Remove \(item.title)", systemImage: "minus.circle") {
                        guard saveTextDrafts(for: item.id) else { return }
                        save { try store.remove(item.id, preserveStructuredIdentity: hostedReplica) }
                    }
                    .buttonStyle(.plain)
                    .labelStyle(.iconOnly)
                    .foregroundStyle(theme.caution)
                }
            }
            .frame(minHeight: rowHeight)

            if !isEditing && compactGoals {
                GoalItemMenu(title: item.title, itemID: item.id)
                    .padding(.bottom, Space.xs)
            }
            if openNote == key {
                ChecklistTextField(title: item.title, value: note, focus: $focusedNote, key: key,
                                   draft: Binding(get: { textDrafts[key] }, set: { textDrafts[key] = $0 })) { value in
                    save { try store.setNote(value, itemID: item.id, on: date) }
                }
                .id(key)
                .padding(.bottom, Space.sm)
            }
        }
    }

    private func noteButton(for item: DailyChecklist.Item, key: ChecklistEntryDraftKey, note: String?) -> some View {
        let isOpen = openNote == key
        let hasDraft = textDrafts[key] != nil
        let hasNote = note != nil
        let label = hasDraft ? "Resume note draft" : (hasNote ? "Edit note" : "Add note")
        let emphasis = hasDraft ? theme.caution : theme.textPrimary
        return Button {
            if isOpen {
                openNote = nil
                if focusedNote == key { focusedNote = nil }
                saveTextDraft(key)
            } else {
                let previousNote = openNote
                openNote = key
                focusedNote = key
                if let previousNote { saveTextDraft(previousNote) }
            }
        } label: {
            Image(systemName: hasNote || hasDraft ? "text.bubble.fill" : "text.bubble")
                .font(.subheadline)
                .foregroundStyle(hasNote || hasDraft || isOpen ? emphasis : theme.textSecondary)
                .frame(width: rowHeight, height: rowHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(ChecklistRowStyle())
        .accessibilityLabel("\(label) for \(item.title)")
        .accessibilityValue(noteState(isOpen: isOpen, hasNote: hasNote, hasDraft: hasDraft))
        .help(isOpen ? "Close note" : label)
    }

    private func noteState(isOpen: Bool, hasNote: Bool, hasDraft: Bool) -> String {
        let state = isOpen ? "Expanded" : "Collapsed"
        if hasDraft { return "Unsaved note. \(state)" }
        return hasNote ? "Note saved. \(state)" : state
    }

    private func checkboxRow(_ item: DailyChecklist.Item, date: String, weekdays: [ChecklistWeekday],
                             noteKey: ChecklistEntryDraftKey, note: String?) -> some View {
        let isChecked = item.isChecked(on: date)
        let checkedDays = weekdays.filter { item.isChecked(on: $0.key) }
        let completionText = checkedDays.isEmpty
            ? "No days checked this week"
            : "Checked this week on \(checkedDays.map(\.name).formatted(.list(type: .and)))"
        func toggle() {
            save { try store.setChecked(!isChecked, itemID: item.id, on: date) }
        }
        return HStack(spacing: Space.sm) {
            rowLabel(
                Text(item.title)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture(perform: toggle)
            ) {
                ChecklistWeekStrip(weekdays: weekdays, item: item)
            }
            .foregroundStyle(isChecked ? theme.textSecondary : theme.textPrimary)
            .accessibilityHidden(true)

            Button(action: toggle) {
                Image(systemName: isChecked ? "checkmark.square.fill" : "square")
                    .font(.title3.weight(.medium))
                    .foregroundStyle(isChecked ? theme.positive : theme.textSecondary)
                    .frame(minWidth: compactGoals ? rowHeight : min(valueWidth, 128), minHeight: rowHeight, alignment: .trailing)
                    .contentShape(Rectangle())
            }
            .buttonStyle(ChecklistRowStyle())
            .accessibilityLabel(item.title)
            .accessibilityValue("\(isChecked ? "Checked" : "Unchecked"). \(completionText)")
            noteButton(for: item, key: noteKey, note: note)
        }
    }

    private func rowLabel<Title: View, Detail: View>(_ title: Title, @ViewBuilder detail: () -> Detail) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Space.md) {
                title.fixedSize().font(AnchorTypography.detail.weight(.medium))
                Spacer(minLength: Space.md)
                detail().fixedSize()
            }.frame(minWidth: 405)
            VStack(alignment: .leading, spacing: Space.xxs) {
                title.font(AnchorTypography.detail.weight(.medium)).fixedSize(horizontal: false, vertical: true)
                detail()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, Space.xs)
    }

    @ViewBuilder
    private func numberWeekLabel(_ result: DailyChecklist.Item.WeekResult) -> some View {
        if case .measured(let average, let days) = result {
            let label = average.map { value in
                let format: FloatingPointFormatStyle<Double> = value != 0 && abs(value) < 0.001
                    ? .number.notation(.scientific).precision(.significantDigits(1...4))
                    : .number.precision(.fractionLength(0...3))
                return "7-day avg \(value.formatted(format)) · \(days) logged"
            } ?? "No readings in 7 days"
            Text(label)
                .font(AnchorTypography.label.monospacedDigit())
                .foregroundStyle(theme.textSecondary)
        }
    }

    private func add() {
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if save({ try store.add(title, kind: kind) }) {
            title = ""
            isAdding = false
        }
    }

    @discardableResult
    private func saveTextDrafts(for item: UUID? = nil) -> Bool {
        let editableDays = Set(DailyChecklist.availableDates(at: .now))
        let itemIDs = Set(checklist?.items.map(\.id) ?? [])
        var saved = true
        for key in textDrafts.keys where (item == nil || key.item == item)
            && editableDays.contains(key.date) && itemIDs.contains(key.item) {
            if !saveTextDraft(key) { saved = false }
        }
        return saved
    }

    @discardableResult
    private func saveTextDraft(_ key: ChecklistEntryDraftKey) -> Bool {
        guard let draft = textDrafts[key] else { return true }
        guard save({ try store.setNote(draft, itemID: key.item, on: key.date) }) else { return false }
        textDrafts[key] = nil
        return true
    }

    private func unavailableTextDrafts(at now: Date, items: [DailyChecklist.Item]) -> some View {
        let editableDays = Set(DailyChecklist.availableDates(at: now))
        let itemIDs = Set(items.map(\.id))
        let keys = textDrafts.keys.filter { !editableDays.contains($0.date) || !itemIDs.contains($0.item) }
            .sorted { ($0.date, $0.item.uuidString) < ($1.date, $1.item.uuidString) }
        return ForEach(keys, id: \.self) { key in
            VStack(alignment: .leading, spacing: Space.xs) {
                Text("Unsaved checklist note").font(.subheadline.weight(.semibold))
                Text("This note is still a draft. You can select and copy it here.")
                    .font(.footnote)
                    .foregroundStyle(theme.textSecondary)
                Text(textDrafts[key] ?? "").textSelection(.enabled)
                Button("Discard draft", role: .destructive) { textDrafts[key] = nil }
                    .buttonStyle(.plain)
            }
        }
    }

    private func reload() {
        do {
            let available = try store.loadAvailable()
            checklist = available.checklist
            textStorage = available.textStorage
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

    private var textStorageNotice: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            Text(textStorage == .unreadable
                 ? "Some older checklist notes couldn’t be read."
                 : "Some older checklist data couldn’t be opened. Available entries are shown below.")
                .font(.footnote)
                .foregroundStyle(theme.caution)
            Button("Retry", action: reload)
            if textStorage == .unreadableEntries {
                Button("Recover checklist") {
                    let recovered = save { try store.recover() }
                    if recovered { reload() }
                }
                .help("Keeps a local copy of the unreadable file.")
            } else if textStorage == .unreadable {
                Button("Reset unreadable notes") { save { try store.recoverText() } }
                    .help("Keeps a local copy of the unreadable file.")
            }
        }
    }

    @discardableResult
    private func save(reportError: ((String) -> Void)? = nil, _ change: () throws -> DailyChecklist) -> Bool {
        func report(_ detail: String) {
            if let reportError {
                reportError(detail)
            } else {
                message = detail
            }
        }
        do {
            #if os(macOS)
            checklist = try AnchorDiagnostics.shared.measure(.checklistSave, change)
            #else
            checklist = try change()
            #endif
            message = nil
            NotificationCenter.default.post(name: .dailyChecklistChanged, object: nil)
            return true
        } catch DailyChecklistStore.EditError.dateClosed {
            report("You can only log checklist entries for today and yesterday.")
        } catch DailyChecklistStore.EditError.itemRemoved {
            reload()
        } catch DailyChecklistStore.EditError.emptyTitle {
            report("Enter a name for this item.")
        } catch DailyChecklistStore.EditError.titleAlreadyUsed {
            report("That name is already used by an item of the same type.")
        } catch DailyChecklistStore.EditError.archivedTitleAlreadyUsed {
            report("A removed item with this name still has history. Choose a different name.")
        } catch DailyChecklistStore.EditError.privateRecoveryPartial {
            NotificationCenter.default.post(name: .dailyChecklistChanged, object: nil)
            report("Some checklist storage was recovered. Anchor still can’t access the remaining notes.")
        } catch DailyChecklistStore.EditError.privateRecoveryFailed {
            reload()
            report("Couldn’t recover the checklist notes. The original files are still in place.")
        } catch is DecodingError {
            reload()
        } catch {
            report("Couldn’t save the checklist. Try again.")
        }
        return false
    }
}

private struct ChecklistWeekday: Identifiable {
    let key: String
    let name: String
    let initial: String

    var id: String { key }

    init(_ date: Date) {
        key = DailyChecklist.dateKey(for: date)
        name = date.formatted(.dateTime.weekday(.wide))
        initial = date.formatted(.dateTime.weekday(.narrow))
    }
}

private struct ChecklistWeekStrip: View {
    @Environment(\.anchorTheme) private var theme
    @ScaledMetric(relativeTo: .caption2) private var cellSize: CGFloat = 19
    @ScaledMetric(relativeTo: .caption2) private var initialSize: CGFloat = 10
    let weekdays: [ChecklistWeekday]
    let item: DailyChecklist.Item

    var body: some View {
        let size = min(cellSize, 28)
        HStack(spacing: 3) {
            ForEach(weekdays) { day in
                let checked = item.isChecked(on: day.key)
                Text(day.initial)
                    .font(.system(size: initialSize, weight: .medium))
                    .foregroundStyle(checked ? (theme.isDark ? theme.onAccent : Color.white) : theme.textSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .frame(width: size, height: size)
                    .background(checked ? theme.positive : theme.surfaceRaised, in: Circle())
            }
        }
        .padding(.top, 2)
        .allowsHitTesting(false)
    }
}

private struct ChecklistRenameSheet: View {
    @Environment(\.anchorTheme) private var theme
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    @State private var title: String
    @State private var error: String?
    let onSave: (String) -> String?

    init(title: String, onSave: @escaping (String) -> String?) {
        _title = State(initialValue: title)
        self.onSave = onSave
    }

    var body: some View {
        #if os(macOS)
        form.frame(width: 360)
        #else
        ScrollView { form }
            .presentationDetents([.medium, .large])
        #endif
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            Text("Rename checklist item").font(AnchorTypography.sectionTitle)
            TextField("Item name", text: $title)
                .font(.body)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .accessibilityLabel("Item name")
                .onSubmit(commit)
            if let error {
                Text(error).font(AnchorTypography.detail).foregroundStyle(theme.caution)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save", action: commit)
                    .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(Space.lg)
        .onAppear { focused = true }
    }

    private func commit() {
        error = onSave(title)
        if error == nil { dismiss() }
    }
}

private struct ChecklistNumberField: View {
    @Environment(\.anchorTheme) private var theme
    @Environment(\.locale) private var locale
    @ScaledMetric(relativeTo: .body) private var fieldWidth = 96.0
    let title: String
    let value: Double?
    @Binding var draft: String?
    let onSave: (Double?) -> Bool
    @State private var invalid = false
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .trailing, spacing: Space.xxs) {
            VStack(alignment: .trailing, spacing: Space.xxs) {
                if draft != nil {
                    Button("Save", action: commit)
                        .buttonStyle(.plain)
                        .font(AnchorTypography.control)
                        .accessibilityLabel("Save number for \(title)")
                }

                TextField("Value", text: Binding(
                    get: { draft ?? value.map(display) ?? "" },
                    set: {
                        draft = $0
                        invalid = false
                    }
                ))
                .font(.body)
                .textFieldStyle(PlannerFieldStyle(focused: focused))
                .multilineTextAlignment(.trailing)
                .monospacedDigit()
                .focused($focused)
                .frame(width: min(fieldWidth, 128))
                .accessibilityLabel("Number for \(title)")
                #if os(iOS)
                .keyboardType(.numbersAndPunctuation)
                #endif
                .onSubmit(commit)

            }
            if invalid {
                Text("Enter a valid number.")
                    .font(AnchorTypography.label)
                    .foregroundStyle(theme.caution)
            }
        }
        .onChange(of: focused) { _, active in
            if !active { commit() }
        }
        .onAppear {
            if let draft { invalid = !isValid(draft) }
        }
        .onDisappear(perform: commit)
    }

    private func display(_ number: Double) -> String {
        let text = String(number)
        let plain = text.hasSuffix(".0") ? String(text.dropLast(2)) : text
        return plain.replacingOccurrences(of: ".", with: locale.decimalSeparator ?? ".")
    }

    private func commit() {
        guard let draft else { return }
        let clean = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsed = parse(clean)
        guard clean.isEmpty || parsed != nil else {
            invalid = true
            return
        }
        if onSave(parsed) { self.draft = nil }
    }

    private func isValid(_ text: String) -> Bool {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.isEmpty || parse(clean) != nil
    }

    private func parse(_ text: String) -> Double? {
        guard !text.isEmpty else { return nil }
        let formatter = NumberFormatter()
        formatter.locale = locale
        formatter.numberStyle = .decimal
        var object: AnyObject?
        let entireInput = NSRange(location: 0, length: text.utf16.count)
        var parsedRange = entireInput
        guard (try? formatter.getObjectValue(&object, for: text, range: &parsedRange)) != nil,
              parsedRange == entireInput, let value = (object as? NSNumber)?.doubleValue,
              value.isFinite else { return nil }
        return value
    }
}

private struct ChecklistTextField: View {
    @Environment(\.anchorTheme) private var theme
    let title: String
    let value: String?
    let focus: FocusState<ChecklistEntryDraftKey?>.Binding
    let key: ChecklistEntryDraftKey
    @Binding var draft: String?
    let onSave: (String) -> Bool
    @State private var confirmDiscard = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.xs) {
            TextField("Optional note", text: Binding(get: { draft ?? value ?? "" }, set: { draft = $0 }), axis: .vertical)
                .font(.body)
                .textFieldStyle(PlannerFieldStyle(focused: focus.wrappedValue == key))
                .lineLimit(1...4)
                .focused(focus, equals: key)
                .accessibilityLabel("Note for \(title)")
            if draft != nil {
                Button("Discard") {
                    if draft == (value ?? "") { draft = nil }
                    else { confirmDiscard = true }
                }
                    .confirmationDialog("Discard changes to this note?", isPresented: $confirmDiscard, titleVisibility: .visible) {
                        Button("Discard changes", role: .destructive) { draft = nil }
                        Button("Keep editing", role: .cancel) {}
                    }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .foregroundStyle(theme.textSecondary)
                    .accessibilityLabel("Discard note draft for \(title)")
                Button("Save", action: commit)
                    .buttonStyle(QuietButtonStyle(expands: false))
                    .accessibilityLabel("Save note for \(title)")
            }
        }
        .padding(.top, Space.xxs)
    }

    private func commit() {
        guard let draft else { return }
        if onSave(draft) { self.draft = nil }
    }
}

private struct ChecklistRowStyle: ButtonStyle {
    @Environment(\.anchorTheme) private var theme
    @State private var isHovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                configuration.isPressed || isHovering ? theme.surfaceRaised : Color.clear,
                in: RoundedRectangle(cornerRadius: Radius.sm)
            )
            .onHover { isHovering = $0 }
    }
}
struct DueHabitsButton: View {
    let day: Date
    let openHabits: () -> Void
    @Query private var templates: [ScheduleTemplate]
    @Query private var completions: [HabitCompletion]

    var body: some View {
        let calendar = Calendar.current
        let done = Set(completions.filter { $0.isCompleted && calendar.isDate($0.day, inSameDayAs: day) }.map(\.habitID))
        let due = templates.filter { $0.isActiveBehaviorHabit && $0.applies(to: day) && !done.contains($0.id) }
        if !due.isEmpty {
            Button(action: openHabits) {
                HStack {
                    Label(due.count == 1 ? "1 habit due" : "\(due.count) habits due", systemImage: "repeat")
                    Image(systemName: "chevron.right").font(.caption)
                }
            }.buttonStyle(.plain).help("Open today’s habits in Schedule")
        }
    }
}
#endif
