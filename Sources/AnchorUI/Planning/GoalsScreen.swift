#if !os(watchOS)
import AnchorCore
import CoreData
import SwiftData
import SwiftUI
import UniformTypeIdentifiers

/// Share suggestions between the timetable, review and checklist. Only one
/// inference runs at a time, even when many rows become visible together.
@MainActor @Observable final class GoalSuggestions {
    private var results: [String: GoalLink] = [:]
    @ObservationIgnored private var pending: [String] = []
    @ObservationIgnored private var processing = false
    private var outcomes: [String] = []
    @ObservationIgnored private var latest = QuarterGoals()

    func link(_ title: String, in goals: QuarterGoals) -> GoalLink {
        goals.resolved(title, suggestion: outcomes == goals.modelContext ? results[title] : nil)
    }

    func request(_ title: String, in goals: QuarterGoals) async {
        guard goals.pillarMatch(title) == .review, !goals.isManual(title),
              TaggingService.availability.isAvailable else { return }
        latest = goals
        let current = goals.modelContext
        if outcomes != current {
            outcomes = current
            results.removeAll()
            pending.removeAll()
        }
        guard results[title] == nil, !pending.contains(title), pending.count < 256 else { return }
        pending.append(title)
        guard !processing else { return }
        processing = true
        defer { processing = false }
        while !pending.isEmpty {
            let next = pending.removeFirst()
            let snapshot = outcomes
            let result = await TaggingService().suggestPillar(title: next, goals: latest)
            guard snapshot == outcomes else { continue }
            if results.count >= 512 { results.removeAll() }
            results[next] = result
        }
    }
}

extension EnvironmentValues {
    @Entry var goalSuggestions: GoalSuggestions?
    @Entry var quarterGoals = QuarterGoals()
    @Entry var hostedGoalsWorkspace: AnchorHostedNativeWorkspace?
}

extension Pillar {
    var chartColor: Color {
        switch self {
        case .pay: Color(red: 0.61, green: 0.73, blue: 1)
        case .learning: Color(red: 0.74, green: 0.65, blue: 1)
        case .fitness: Color(red: 0.45, green: 0.86, blue: 0.69)
        case .relationships: Color(red: 1, green: 0.61, blue: 0.75)
        case .personal: Color(red: 0.96, green: 0.75, blue: 0.47)
        default: Color(red: 0.45, green: 0.83, blue: 0.94)
        }
    }
}

// Inference belongs to the activity, even when the compact card omits its badge.
private struct ActivityGoalSuggestion: ViewModifier {
    @Environment(\.quarterGoals) private var goals
    @Environment(\.goalSuggestions) private var suggestions
    let title: String
    let assignment: GoalLink?
    let enabled: Bool

    func body(content: Content) -> some View {
        content
            .task(id: [title, assignment?.label ?? "", String(enabled)] + goals.modelContext) {
                guard enabled, assignment == nil, let suggestions,
                      goals.pillarMatch(title) == .review, !goals.isManual(title) else { return }
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled else { return }
                Task { await suggestions.request(title, in: goals) }
            }
    }
}

extension View {
    func suggestGoal(for title: String, assignment: GoalLink? = nil, enabled: Bool = true) -> some View {
        modifier(ActivityGoalSuggestion(title: title, assignment: assignment, enabled: enabled))
    }
}

private extension GoalPillar {
    var color: Color {
        switch self {
        case .wealth: Pillar.pay.chartColor
        case .health: Pillar.fitness.chartColor
        case .relationships: Pillar.relationships.chartColor
        case .personalFulfillment: Pillar.personal.chartColor
        }
    }
}

struct GoalBadge: View {
    @Environment(\.quarterGoals) private var goals
    @Environment(\.anchorTheme) private var theme
    @Environment(\.goalSuggestions) private var suggestions
    let title: String
    var pillar: Pillar?
    let itemID: UUID?

    init(_ title: String, pillar: Pillar? = nil, itemID: UUID? = nil) {
        self.itemID = itemID
        self.title = title
        self.pillar = pillar
    }

    private var assignment: GoalLink? { itemID.flatMap { goals.pillarAssignment(for: $0) } }
    private var link: GoalLink {
        if let pillar { return goals.pillarLink(.goal(pillar)) }
        if let assignment { return assignment }
        return suggestions?.link(title, in: goals) ?? goals.resolved(title)
    }

    @Environment(\.colorScheme) private var scheme

    private var tint: Color {
        guard case .pillar(let group) = link else { return theme.textSecondary }
        if scheme == .dark { return group.color }
        switch group {
        case .wealth: return theme.accent
        case .health: return theme.positive
        case .relationships: return .pink
        case .personalFulfillment: return theme.caution
        }
    }

    var body: some View {
        Text(goals.displayLine(link)).font(.caption.weight(.semibold)).lineLimit(1)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 7).padding(.vertical, 3)
            .foregroundStyle(tint).background(tint.opacity(0.12), in: .rect(cornerRadius: 6))
            .help(goals.displayLine(link))
            .suggestGoal(for: title, assignment: assignment, enabled: pillar == nil)
    }
}

struct GoalItemMenu: View {
    @Environment(\.hostedGoalsWorkspace) private var hosted
    @Environment(\.modelContext) private var context
    @Environment(\.quarterGoals) private var goals
    @State private var failed = false
    let title: String
    let itemID: UUID

    var body: some View {
        Menu {
            ForEach(GoalPillar.allCases, id: \.self) { choice(.pillar($0)) }
            Section("This item only") {
                choice(.unrelated)
                choice(.review)
                choice(nil)
            }
            Menu("All matching titles") {
                ForEach(GoalPillar.allCases, id: \.self) { pillar in
                    Button(pillar.title) { remember(.pillar(pillar)) }
                }
                Button("Untagged") { remember(.unrelated) }
                Button("Forget title rule") { remember(nil) }
            }
        } label: {
            GoalBadge(title, itemID: itemID)
                .frame(minWidth: 44, maxWidth: 122, alignment: .trailing)
                .contentShape(Rectangle())
        }
        #if os(macOS)
        .menuStyle(.button)
        .buttonStyle(.plain)
        #else
        .frame(minHeight: 44)
        #endif
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("Pillar for " + title)
        .accessibilityIdentifier("anchor.goal.item." + itemID.uuidString)
        .alert("Couldn’t save the pillar for this item", isPresented: $failed) {}
    }

    private func remember(_ link: GoalLink?) {
        if let hosted {
            // Remember the correction privately before attempting to clear
            // a hosted override. A network rejection leaves that override
            // in place and the user can retry without losing the rule.
            do {
                let generation: UUID?
                if case .goal(let pillar) = link { generation = goals.generation(for: pillar) } else { generation = nil }
                try QuarterGoals.correct(title, to: link, in: context.container, expectedGoalGeneration: generation)
            } catch { failed = true; return }
            Task {
                if link != nil, goals.pillarAssignment(for: itemID) != nil,
                   !(await hosted.setQuarterGoalAssignment(itemID: itemID, link: nil, goals: goals)) { failed = true }
                await hosted.syncNow()
            }
        } else {
            do { try QuarterGoals.correct(title, to: link, clearingOverride: link == nil ? nil : itemID, in: context.container) }
            catch { failed = true }
        }
    }

    private func choice(_ link: GoalLink?) -> some View {
        Button {
            if let hosted {
                Task { if !(await hosted.setQuarterGoalAssignment(itemID: itemID, link: link, goals: goals)) { failed = true } }
            } else {
                do { try QuarterGoals.assign(link, to: itemID, in: context.container) }
                catch { failed = true }
            }
        } label: {
            let label = link.map(goals.displayLine) ?? "Automatic"
            if goals.pillarAssignment(for: itemID) == link {
                Label(label, systemImage: "checkmark")
            } else {
                Text(label)
            }
        }
    }
}

private struct GoalEdit: Identifiable {
    let id = UUID()
    let original: QuarterGoal?
    var group: GoalPillar
    var version: String? = nil
}

struct QuarterGoalEditor: View {
    @Environment(\.hostedGoalsWorkspace) private var hosted
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Environment(\.anchorTheme) private var theme
    let original: QuarterGoal?
    let expectedVersion: String?
    @State private var pillar: Pillar
    @State private var submitting = false
    @Environment(\.quarterGoals) private var goals
    @State private var group: GoalPillar
    @State private var line: String
    @State private var confirmingDelete = false
    @State private var message: String?

    init(original: QuarterGoal?, group: GoalPillar, expectedVersion: String? = nil) {
        self.original = original
        self.expectedVersion = expectedVersion
        _pillar = State(initialValue: original?.pillar ?? .custom())
        _group = State(initialValue: group)
        _line = State(initialValue: original?.line ?? "")
    }

    private func available(_ target: GoalPillar) -> Bool {
        original?.resolvedGroup == target || goals.canAdd(to: target)
    }

    private var draft: QuarterGoal {
        let title = trimmed(line)
        return original?.editing(line: title, group: group)
            ?? QuarterGoal(pillar, name: title, outcome: title, group: group)
    }

    private var valid: Bool {
        let title = trimmed(line)
        return !title.isEmpty && !title.contains(where: \.isNewline) && title.utf16.count <= 240 && available(group) && goals.conflictingGoal(for: draft) == nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.md) {
            Text(original == nil ? "Add goal" : "Edit goal").font(AnchorTypography.sectionTitle)
            Picker("Pillar", selection: $group) {
                ForEach(GoalPillar.allCases, id: \.self) { target in
                    Text(available(target) ? target.title : target.title + " (full)")
                        .tag(target).disabled(!available(target))
                }
            }
            TextField("What do you want to achieve?", text: $line)
                .lineLimit(1).accessibilityLabel("Goal")
            if draft.title != draft.outcome {
                Text("Tag: " + draft.title).font(.caption).foregroundStyle(theme.textSecondary)
            }
            if let other = goals.conflictingGoal(for: draft) {
                Text("This goal or tag is already used by “\(other.line)” in \(other.resolvedGroup.title).")
                    .font(.caption).foregroundStyle(theme.caution)
            } else if trimmed(line).utf16.count > 240 {
                Text("Use 240 characters or fewer.").font(.caption).foregroundStyle(theme.caution)
            }
            if let message { Text(message).font(.callout).foregroundStyle(theme.caution) }
            HStack {
                if original != nil {
                    Button("Delete goal", role: .destructive) { confirmingDelete = true }
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!valid)
            }
        }
        .disabled(submitting)
        .textFieldStyle(.roundedBorder).padding(Space.lg)
        #if os(macOS)
        .frame(width: 480)
        #endif
        .alert("Delete this goal?", isPresented: $confirmingDelete) {
            Button("Delete goal", role: .destructive) {
                guard let original else { return }
                if let hosted {
                    guard let expectedVersion else { message = "Refresh this goal and try again."; return }
                    submit(hosted, fields: ["action": "delete_quarter_goal", "pillarID": original.pillar.hostedToken,
                                            "expectedVersion": expectedVersion])
                } else {
                    change {
                        try QuarterGoals.preserveTags(for: original, in: context.container, includeItems: true)
                        try QuarterGoals.delete(original, in: context.container)
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Activities and their pillar tags will stay in your planner.")
        }
    }

    private func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func save() {
        guard valid else { return }
        let goal = draft
        if let hosted {
            guard original == nil || expectedVersion != nil else { message = "Refresh this goal and try again."; return }
            submit(hosted, fields: [
                "action": "save_quarter_goal", "pillarID": pillar.hostedToken, "name": goal.name as Any? ?? NSNull(),
                "outcome": goal.outcome, "commitment": goal.commitment, "group": group.rawValue,
                "expectedVersion": expectedVersion as Any? ?? NSNull(),
            ])
        } else {
            change {
                if let original, original.resolvedGroup != goal.resolvedGroup {
                    try QuarterGoals.preserveTags(for: original, in: context.container, includeItems: true)
                }
                try QuarterGoals.commit(goal, replacing: original, in: context.container)
            }
        }
    }

    private func submit(_ hosted: AnchorHostedNativeWorkspace, fields: [String: Any]) {
        guard !submitting else { return }
        submitting = true
        let arguments = fields.merging(["quarter": "2027Q1", "requestId": UUID().uuidString.lowercased(), "confirm": true]) { a, _ in a }
        Task {
            if let original, fields["action"] as? String == "delete_quarter_goal" || original.resolvedGroup != group {
                do {
                    try QuarterGoals.preserveTags(for: original, in: context.container, includeItems: false)
                    for id in goals.legacyItems(for: original) {
                        guard await hosted.setQuarterGoalAssignment(itemID: id, link: .pillar(original.resolvedGroup), goals: goals, preserving: original)
                        else { throw QuarterGoals.EditError.changed }
                    }
                } catch {
                    submitting = false
                    message = "Couldn’t preserve the pillar tags. Sync and try again."
                    return
                }
            }
            let success = await hosted.semantic(name: "anchor_hosted_execute", arguments: arguments, confirmed: true)
            submitting = false
            if success { dismiss() } else { message = "Couldn’t save the hosted goal. Refresh and try again." }
        }
    }

    private func change(_ write: () throws -> Void) {
        do {
            try write()
            dismiss()
        } catch QuarterGoals.EditError.duplicate {
            message = "You already have a goal with this name."
        } catch QuarterGoals.EditError.full {
            message = "This pillar already has three goals."
        } catch QuarterGoals.EditError.changed {
            message = "This goal changed. Close and reopen it to see the latest version."
        } catch QuarterGoals.EditError.invalid {
            message = "Choose a different goal."
        } catch {
            message = "Couldn’t save changes. Try again."
        }
    }
}

private struct GoalActivity: Identifiable {
    let id = UUID()
    let title: String
    let source: String
    let date: Date
    var itemID: UUID?
    var complete = false
}

struct GoalsScreen: View {
    @Environment(\.hostedGoalsWorkspace) private var hosted
    @Environment(\.goalSuggestions) private var suggestions
    @Environment(\.quarterGoals) private var goals
    @Environment(\.modelContext) private var context
    @Environment(\.anchorTheme) private var theme
    @Environment(\.anchorWorkspaceMaxWidth) private var width
    @Environment(\.dynamicTypeSize) private var type
    @Query(sort: \PlanBlock.plannedStart) private var plans: [PlanBlock]
    @Query(sort: \FocusSession.startedAt) private var sessions: [FocusSession]
    @State private var editor: GoalEdit?
    @State private var importing = false
    @State private var failed = false
    @State private var review = false
    @State private var settingFailed = false
    @State private var needsReview = false
    @State private var date = Date()
    @State private var saved: [GoalActivity] = []
    @State private var notice = false

    private var week: DateInterval {
        var calendar = Calendar.current
        calendar.firstWeekday = 2
        return calendar.dateInterval(of: .weekOfYear, for: date)!
    }

    var body: some View {
        GeometryReader { proxy in
            let wide = proxy.size.width >= 760 && !type.isAccessibilitySize
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Space.md) {
                    HStack {
                        VStack(alignment: .leading) {
                            Text("Q1 2027  /  March 31").font(.caption.weight(.semibold)).foregroundStyle(theme.textSecondary)
                            Text(review ? "Weekly review" : "Goals").font(AnchorTypography.pageTitle)
                        }
                        Spacer()
                        Button(review ? "Back to goals" : "Weekly review") {
                            if review { date = Date() }
                            review.toggle()
                            needsReview = false
                        }.buttonStyle(QuietButtonStyle(expands: false))
                    }
                    if notice { Text("Some activity could not be loaded.").foregroundStyle(theme.caution) }
                    CalendarActuals(blocks: visible, sessions: sessions, allBlocks: plans) { data in
                        if review {
                            reviewHeader
                            activityList(data)
                        } else {
                            overview(data, wide: wide)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(Space.md).frame(maxWidth: max(width, 1040)).frame(maxWidth: .infinity)
            }
        }
        .background(theme.canvas)
        .task(id: week.start) { reload() }
        .onReceive(NotificationCenter.default.publisher(for: .dailyChecklistChanged)) { _ in reload() }
        .onReceive(NotificationCenter.default.publisher(for: .threeThingsChanged)) { _ in reload() }
        .task(id: saved.map(\.title) + goals.modelContext) {
            guard let suggestions else { return }
            for item in saved where item.itemID.flatMap({ goals.pillarAssignment(for: $0) }) == nil {
                guard !Task.isCancelled else { return }
                await suggestions.request(item.title, in: goals)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
            if !review { date = Date() }
            reload()
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSPersistentStoreRemoteChange).receive(on: RunLoop.main)) { _ in reload() }
        .sheet(item: $editor) { edit in
            QuarterGoalEditor(original: edit.original, group: edit.group, expectedVersion: edit.version)
                .environment(\.quarterGoals, goals)
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
            guard case .success(let url) = result else { return }
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            do {
                let imported = try JSONDecoder().decode([QuarterGoal].self, from: Data(contentsOf: url))
                guard !imported.isEmpty, Set(imported.map(\.pillar)).count == imported.count else { failed = true; return }
                if let hosted {
                    let values: [[String: Any]] = imported.map {
                        ["pillarID": $0.pillar.hostedToken, "name": $0.name as Any? ?? NSNull(),
                         "outcome": $0.outcome, "commitment": $0.commitment, "group": $0.resolvedGroup.rawValue]
                    }
                    Task {
                        if !(await hosted.semantic(name: "anchor_hosted_execute", arguments: [
                            "action": "import_quarter_goals", "quarter": "2027Q1",
                            "requestId": UUID().uuidString.lowercased(), "confirm": true, "goals": values,
                        ], confirmed: true)) { failed = true }
                    }
                } else {
                    try QuarterGoals.save(imported, in: context.container, onlyIfEmpty: true)
                }
            } catch { failed = true }
        }
        .alert("Couldn’t update automatic review", isPresented: $settingFailed) {}
        .alert("Couldn’t save goals", isPresented: $failed) {}
    }

    private func resolve(_ title: String) -> GoalLink {
        suggestions?.link(title, in: goals) ?? goals.resolved(title)
    }

    @ViewBuilder private func overview(_ data: CalendarActualData, wide: Bool) -> some View {
        let entries = data.entries + data.ongoing.filter { !data.recordedIDs.contains($0.id) }
        let period = DateInterval(start: week.start, end: max(week.start, min(Date(), week.end)))
        let times = AnalyticsEngine().goalTime(entries, in: period, link: resolve)
        let titles = Set(entries.filter { $0.start < period.end && $0.end > period.start }.map(\.title))
        VStack(alignment: .leading, spacing: Space.md) {
            if goals.isEmpty {
                Button("Import goals", systemImage: "square.and.arrow.down") { importing = true }
            }
            if data.available {
                timeSummary(times, wide: wide)
            }
            ForEach(GoalPillar.allCases, id: \.self) { group in
                pillarCard(group, times: times, available: data.available)
            }
        }
        .task(id: titles.sorted() + goals.modelContext) {
            guard let suggestions else { return }
            for title in titles {
                guard !Task.isCancelled else { return }
                await suggestions.request(title, in: goals)
            }
        }
    }

    private func timeSummary(_ times: [GoalLink: TimeInterval], wide: Bool) -> some View {
        let total = times.values.reduce(0, +)
        let linked = GoalPillar.allCases.reduce(0.0) { $0 + times[.pillar($1), default: 0] }
        let keys = GoalPillar.allCases.map(GoalLink.pillar) + [.unrelated, .review]
        return VStack(alignment: .leading, spacing: Space.sm) {
            HStack {
                Text("This week").font(AnchorTypography.sectionTitle)
                Spacer()
                Text(total > 0 ? "\(Format.duration(total)) recorded" : "No recorded time")
                    .font(.callout).foregroundStyle(theme.textSecondary)
            }
            if total > 0 {
                GeometryReader { proxy in
                    HStack(spacing: 0) {
                        ForEach(keys, id: \.self) { key in
                            segmentColor(key).frame(width: proxy.size.width * (times[key, default: 0] / total))
                        }
                    }
                }.frame(height: 10).clipShape(Capsule()).accessibilityHidden(true)
                let layout = wide ? AnyLayout(HStackLayout(spacing: Space.lg)) : AnyLayout(VStackLayout(alignment: .leading, spacing: Space.xs))
                layout {
                    Text("\(Format.duration(linked)) tagged · \((linked / total).formatted(.percent.precision(.fractionLength(0))))").bold()
                    Text("\(times[.unrelated].map(Format.duration) ?? "0m") untagged").foregroundStyle(theme.textSecondary)
                    if let pending = times[.review] {
                        Text("\(Format.duration(pending)) needs review").foregroundStyle(theme.caution)
                    }
                }.font(.callout).monospacedDigit()
            }
        }
        .padding(Space.md).background(theme.surface, in: RoundedRectangle(cornerRadius: 12))
    }

    private func segmentColor(_ link: GoalLink) -> Color {
        switch link {
        case .goal(let pillar): goals[pillar].resolvedGroup.color
        case .pillar(let group): group.color
        case .unrelated: theme.textTertiary.opacity(0.45)
        case .review: theme.caution
        }
    }

    private func pillarCard(_ group: GoalPillar, times: [GoalLink: TimeInterval], available: Bool) -> some View {
        let ids = goals.ids(in: group)
        let duration = times[.pillar(group), default: 0]
        return VStack(alignment: .leading, spacing: Space.sm) {
            HStack(spacing: Space.sm) {
                Circle().fill(group.color).frame(width: 9, height: 9)
                Text(group.title).font(AnchorTypography.sectionTitle)
                Text("\(ids.count)/\(GoalPillar.limit)").font(.caption).foregroundStyle(theme.textSecondary)
                Spacer(minLength: 0)
                if available && duration > 0 {
                    Text(Format.duration(duration)).monospacedDigit().font(.callout.weight(.semibold))
                }
                if goals.canAdd(to: group) {
                    Button {
                        editor = GoalEdit(original: nil, group: group)
                    } label: {
                        Image(systemName: "plus").frame(width: 32, height: 32).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Add goal to " + group.title)
                    .accessibilityIdentifier("anchor.goals.add." + group.rawValue)
                    .help("Add goal to " + group.title)
                }
            }
            ForEach(ids, id: \.self) { id in
                let goal = goals[id]
                Divider()
                Button {
                    editor = GoalEdit(original: goal, group: group, version: hosted?.version(kind: "quarterGoal", id: "2027Q1/" + id.hostedToken))
                } label: {
                    HStack {
                        Text(goal.line).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: "pencil").foregroundStyle(theme.textSecondary)
                    }
                    .padding(.vertical, Space.xs).contentShape(Rectangle())
                }.buttonStyle(.plain).help(goal.line)
            }
            linkedItems(group)
        }
        .padding(Space.md).background(theme.surface, in: RoundedRectangle(cornerRadius: 12))
    }

    private var visible: [PlanBlock] { CalendarBlockVisibility().filter(plans) }

    private var reviewHeader: some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            Toggle("Automatically mark unmatched items “Untagged”", isOn: Binding(
                get: { goals.automaticReview },
                set: { enabled in
                    if let hosted {
                        let version = hosted.version(kind: "quarterGoalPreference", id: "automaticReview")
                        Task {
                            if !(await hosted.semantic(name: "anchor_hosted_execute", arguments: [
                                "action": "set_quarter_goal_review", "quarter": "2027Q1", "enabled": enabled,
                                "requestId": UUID().uuidString.lowercased(), "confirm": true,
                                "expectedVersion": version as Any? ?? NSNull(),
                            ], confirmed: true)) { settingFailed = true }
                        }
                    } else {
                        do { try QuarterGoals.setAutomaticReview(enabled, in: context.container) }
                        catch { settingFailed = true }
                    }
                }
            )).toggleStyle(.switch).font(.callout)
            HStack {
                Button("Previous week", systemImage: "chevron.left") { date = week.start.addingTimeInterval(-1) }.labelStyle(.iconOnly)
                Text(week.start, format: .dateTime.month().day().year())
                Button("Next week", systemImage: "chevron.right") { date = week.end }.labelStyle(.iconOnly)
                Spacer()
                Toggle("Needs review", isOn: $needsReview).toggleStyle(.button)
            }
            Divider()
        }
    }

    private func link(_ row: GoalActivity) -> GoalLink {
        if let id = row.itemID, let assignment = goals.pillarAssignment(for: id) { return assignment }
        return resolve(row.title)
    }

    @ViewBuilder private func linkedItems(_ pillar: GoalPillar) -> some View {
        let items = saved.filter { link($0) == .pillar(pillar) }.sorted { $0.date > $1.date }
        if !items.isEmpty {
            DisclosureGroup {
                ForEach(items) { row in
                    activityRow(row)
                }
            } label: {
                Text("\(items.filter(\.complete).count) of \(items.count) done this week")
                    .font(AnchorTypography.label).foregroundStyle(theme.textSecondary)
            }
        }
    }

    @ViewBuilder private func activityList(_ data: CalendarActualData) -> some View {
        let rows = activities(data)
        LazyVStack(alignment: .leading, spacing: Space.sm) {
            if !data.available { Text("Recorded time unavailable") }
            if rows.isEmpty { Text(needsReview ? "Nothing to review" : "No activity this week").foregroundStyle(theme.textSecondary) }
            ForEach(rows) { row in
                activityRow(row)
            }
        }
    }

    private func activityRow(_ row: GoalActivity) -> some View {
        HStack {
            if row.itemID != nil {
                Image(systemName: row.complete ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(row.complete ? theme.positive : theme.textSecondary)
                    .accessibilityLabel(row.complete ? "Done" : "Open")
            }
            VStack(alignment: .leading) {
                Text(row.title)
                Text(row.source + " · " + row.date.formatted(.dateTime.weekday().month().day()))
                    .font(.caption).foregroundStyle(theme.textSecondary)
            }
            Spacer()
            if let id = row.itemID {
                GoalItemMenu(title: row.title, itemID: id)
            } else {
                titleMenu(row)
            }
        }.padding(.vertical, Space.xxs)
    }

    private func titleMenu(_ row: GoalActivity) -> some View {
        Menu {
            ForEach(GoalPillar.allCases, id: \.self) { pillar in
                Button(pillar.title) { assign(row.title, .pillar(pillar)) }
            }
            Section("All items with this title") {
                Button("Untagged") { assign(row.title, .unrelated) }
                Button("Needs review") { assign(row.title, .review) }
                Button("Use automatic tag") { assign(row.title, nil) }
            }
        } label: {
            HStack {
                Image(systemName: goals.isManual(row.title) ? "person" : "wand.and.stars")
                GoalBadge(row.title).frame(maxWidth: 122)
            }
        }.fixedSize()
        #if os(macOS)
        .menuStyle(.borderlessButton)
        #endif
    }

    private func assign(_ title: String, _ link: GoalLink?) {
        do {
            let generation: UUID?
            if case .goal(let pillar) = link { generation = goals.generation(for: pillar) } else { generation = nil }
            try QuarterGoals.correct(title, to: link, in: context.container, expectedGoalGeneration: generation)
            if let hosted { Task { await hosted.syncNow() } }
        } catch { failed = true }
    }

    private func activities(_ data: CalendarActualData) -> [GoalActivity] {
        let period = week
        var result = saved
        for plan in visible where !plan.isUnplannedTimeLog && period.contains(plan.plannedStart) {
            result.append(.init(title: plan.title, source: plan.externalEventKey == nil ? "Schedule" : "Calendar", date: plan.plannedStart))
        }
        let focusIDs = Set(sessions.map(\.id))
        let linkedIDs = Set(plans.filter { $0.sessionID.map(focusIDs.contains) == true }.map(\.id))
        let detached = Set(data.entries.filter { !linkedIDs.contains($0.id) }.compactMap(\.sourceSessionID))
        for entry in data.entries + data.ongoing where period.contains(entry.start) &&
            !focusIDs.contains(entry.id) && !linkedIDs.contains(entry.id) {
            result.append(.init(title: entry.title, source: "Recorded", date: entry.start))
        }
        for session in sessions where period.contains(session.startedAt) && !detached.contains(session.id) {
            let title = session.intent.isEmpty ? session.goal?.title ?? "Focus session" : session.intent
            result.append(.init(title: title, source: "Focus", date: session.startedAt))
        }
        return result.filter { !needsReview || link($0) == .review }.sorted { $0.date > $1.date }
    }

    private func reload() {
        notice = false
        var rows: [GoalActivity] = []
        do {
            for day in try ThreeThingsStore(container: context.container).history(in: week) where week.contains(day.date) {
                for thing in day.priorities.things.values {
                    rows.append(.init(title: thing.title, source: "Three Things", date: day.date, itemID: thing.id, complete: thing.isDone))
                }
            }
        } catch { notice = true }
        if let url = context.plannerSidecarURL {
            do {
                let list = try DailyChecklistStore(storeURL: url, container: context.plannerModelContainer).loadAvailable().checklist
                if week.contains(Date()) {
                    let today = DailyChecklist.dateKey(for: Date())
                    for item in list.items where !item.isLogged(on: today) {
                        rows.append(.init(title: item.title, source: "Checklist", date: Calendar.current.startOfDay(for: Date()), itemID: item.id))
                    }
                }
                for day in list.history(in: week).days where week.contains(day.date) {
                    for item in day.items {
                        let complete = item.isChecked || item.number != nil || (item.kind == .text && item.text != nil)
                        if complete || !Calendar.current.isDateInToday(day.date) || !list.items.contains(where: { $0.id == item.id }) {
                            rows.append(.init(title: item.title, source: "Checklist", date: day.date,
                                              itemID: item.id, complete: complete))
                        }
                    }
                }
            } catch { notice = true }
        }
        saved = rows
    }
}
#endif
