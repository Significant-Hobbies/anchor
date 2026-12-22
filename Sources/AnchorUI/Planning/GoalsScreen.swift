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
        let base = goals.link(title)
        guard base == .review, !goals.isManual(title),
              outcomes == Pillar.allCases.map({ goals[$0].outcome }) else { return base }
        return results[title] ?? base
    }

    func request(_ title: String, in goals: QuarterGoals) async {
        guard !goals.isEmpty, goals.link(title) == .review, !goals.isManual(title),
              TaggingService.availability.isAvailable else { return }
        latest = goals
        let current = Pillar.allCases.map { goals[$0].outcome }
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
}

extension Pillar {
    var chartColor: Color {
        switch self {
        case .pay: Color(red: 0.61, green: 0.73, blue: 1)
        case .learning: Color(red: 0.74, green: 0.65, blue: 1)
        case .fitness: Color(red: 0.45, green: 0.86, blue: 0.69)
        case .relationships: Color(red: 1, green: 0.61, blue: 0.75)
        case .personal: Color(red: 0.96, green: 0.75, blue: 0.47)
        }
    }
}

struct GoalBadge: View {
    @Environment(\.quarterGoals) private var goals
    @Environment(\.anchorTheme) private var theme
    @Environment(\.goalSuggestions) private var suggestions
    let title: String
    var pillar: Pillar?

    init(_ title: String, pillar: Pillar? = nil) {
        self.title = title
        self.pillar = pillar
    }

    private var link: GoalLink { pillar.map(GoalLink.goal) ?? suggestions?.link(title, in: goals) ?? goals.link(title) }

    @Environment(\.colorScheme) private var scheme

    private var tint: Color {
        if scheme == .dark, case .goal(let goal) = link { return goal.chartColor }
        return fallbackTint
    }

    private var fallbackTint: Color {
        switch link {
        case .goal(.pay): theme.accent
        case .goal(.learning): .purple
        case .goal(.fitness): theme.positive
        case .goal(.relationships): .pink
        case .goal(.personal): theme.caution
        case .unrelated, .review: theme.textSecondary
        }
    }

    var body: some View {
        Text(link.label).font(.caption.weight(.semibold)).lineLimit(1)
            .padding(.horizontal, 7).padding(.vertical, 3)
            .foregroundStyle(tint).background(tint.opacity(0.12), in: .rect(cornerRadius: 6))
            .help(link.label)
            .task(id: [title] + Pillar.allCases.map { goals[$0].outcome }) {
                guard pillar == nil, let suggestions, !goals.isEmpty,
                      goals.link(title) == .review, !goals.isManual(title) else { return }
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled else { return }
                Task { await suggestions.request(title, in: goals) }
            }
    }
}

private struct GoalActivity: Identifiable {
    let id = UUID()
    let title: String
    let source: String
    let date: Date
}

struct GoalsScreen: View {
    @Environment(\.goalSuggestions) private var suggestions
    @Environment(\.quarterGoals) private var goals
    @Environment(\.modelContext) private var context
    @Environment(\.anchorTheme) private var theme
    @Environment(\.anchorWorkspaceMaxWidth) private var width
    @Environment(\.dynamicTypeSize) private var type
    @Query(sort: \PlanBlock.plannedStart) private var plans: [PlanBlock]
    @Query(sort: \FocusSession.startedAt) private var sessions: [FocusSession]
    @State private var editor: Pillar?
    @State private var draft = QuarterGoal(.pay)
    @State private var importing = false
    @State private var failed = false
    @State private var review = false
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
                    if !review {
                        if goals.isEmpty {
                            Button("Import goals", systemImage: "square.and.arrow.down") { importing = true }
                        }
                        if wide {
                            HStack {
                                Text("Pillar").frame(width: 132, alignment: .leading)
                                Text("Outcome by March 31").frame(maxWidth: .infinity, alignment: .leading)
                                Text("Weekly commitment").frame(width: 242, alignment: .leading)
                            }.font(AnchorTypography.label).foregroundStyle(theme.textSecondary)
                        }
                        ForEach(Pillar.allCases, id: \.self) { pillar in
                            Divider()
                            Button {
                                draft = goals[pillar]
                                editor = pillar
                            } label: {
                                goalRow(goals[pillar], wide: wide)
                            }.buttonStyle(.plain)
                        }
                        Divider()
                    }
                    reviewHeader
                    if notice { Text("Some activity could not be loaded.").foregroundStyle(theme.caution) }
                    CalendarActuals(blocks: visible, sessions: sessions, allBlocks: plans) { data in
                        activityList(data)
                    }
                }
                .padding(Space.md).frame(maxWidth: max(width, 1040)).frame(maxWidth: .infinity)
            }
        }
        .background(theme.canvas)
        .task(id: week.start) { reload() }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
            if !review { date = Date() }
            reload()
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSPersistentStoreRemoteChange).receive(on: RunLoop.main)) { _ in reload() }
        .sheet(isPresented: Binding(get: { editor != nil }, set: { if !$0 { editor = nil } })) {
            VStack(alignment: .leading, spacing: Space.md) {
                Text(draft.pillar.rawValue).font(AnchorTypography.sectionTitle)
                Text("Outcome by March 31")
                TextField("Outcome", text: $draft.outcome, axis: .vertical).lineLimit(2...8)
                Text("Weekly commitment")
                TextField("Commitment", text: $draft.commitment, axis: .vertical).lineLimit(2...6)
                HStack {
                    Button("Cancel") { editor = nil }
                    Spacer()
                    Button("Save") {
                        do {
                            try QuarterGoals.save([draft], in: context.container)
                            editor = nil
                        } catch { failed = true }
                    }.keyboardShortcut(.defaultAction)
                }
            }
            .textFieldStyle(.roundedBorder).padding(Space.lg)
            #if os(macOS)
            .frame(width: 460)
            #endif
            .alert("Couldn’t save changes", isPresented: $failed) {}
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
            guard case .success(let url) = result else { return }
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            do {
                let imported = try JSONDecoder().decode([QuarterGoal].self, from: Data(contentsOf: url))
                guard imported.count == 5, Set(imported.map(\.pillar)).count == 5 else { failed = true; return }
                try QuarterGoals.save(imported, in: context.container, onlyIfEmpty: true)
            } catch { failed = true }
        }
        .alert("Couldn’t save goals", isPresented: $failed) {}
    }

    private func goalRow(_ goal: QuarterGoal, wide: Bool) -> some View {
        let layout = wide ? AnyLayout(HStackLayout()) : AnyLayout(VStackLayout(alignment: .leading))
        return layout {
            GoalBadge("", pillar: goal.pillar).frame(width: wide ? 132 : nil, alignment: .leading)
            Text(goal.outcome.isEmpty ? "Add outcome" : goal.outcome)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack {
                if !wide { Image(systemName: "repeat") }
                Text(goal.commitment.isEmpty ? "Add weekly commitment" : goal.commitment)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.caption)
            }.foregroundStyle(theme.textSecondary).frame(width: wide ? 242 : nil, alignment: .leading)
        }
        .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
        .padding(.vertical, Space.xs).contentShape(Rectangle())
    }

    private var visible: [PlanBlock] { CalendarBlockVisibility().filter(plans) }

    private var reviewHeader: some View {
        HStack {
            if review {
                Button("Previous week", systemImage: "chevron.left") { date = week.start.addingTimeInterval(-1) }.labelStyle(.iconOnly)
                Text(week.start, format: .dateTime.month().day().year())
                Button("Next week", systemImage: "chevron.right") { date = week.end }.labelStyle(.iconOnly)
            } else {
                Text("This week").font(AnchorTypography.sectionTitle)
            }
            Spacer()
            Toggle("Needs review", isOn: $needsReview).toggleStyle(.button)
        }
    }

    @ViewBuilder private func activityList(_ data: CalendarActualData) -> some View {
        let rows = activities(data)
        LazyVStack(alignment: .leading, spacing: Space.sm) {
            if !data.available { Text("Recorded time unavailable") }
            if rows.isEmpty { Text(needsReview ? "Nothing to review" : "No activity this week").foregroundStyle(theme.textSecondary) }
            ForEach(Array(rows.prefix(review ? rows.count : 8))) { row in
                HStack {
                    VStack(alignment: .leading) {
                        Text(row.title)
                        Text(row.source + " · " + row.date.formatted(.dateTime.weekday().month().day()))
                            .font(.caption).foregroundStyle(theme.textSecondary)
                    }
                    Spacer()
                    Menu {
                        Section("All items with this title") {
                            ForEach(Pillar.allCases, id: \.self) { pillar in
                                Button(pillar.rawValue) { assign(row.title, .goal(pillar)) }
                            }
                            Button("No goal") { assign(row.title, .unrelated) }
                            Button("Needs review") { assign(row.title, .review) }
                            Button("Use automatic tag") { assign(row.title, nil) }
                        }
                    } label: {
                        HStack {
                            Image(systemName: goals.isManual(row.title) ? "person" : "wand.and.stars")
                            GoalBadge(row.title)
                        }
                    }.fixedSize()
                    #if os(macOS)
                    .menuStyle(.borderlessButton)
                    #endif
                }.padding(.vertical, Space.xxs)
            }
        }
    }

    private func assign(_ title: String, _ link: GoalLink?) {
        do { try QuarterGoals.correct(title, to: link, in: context.container) }
        catch { failed = true }
    }

    private func activities(_ data: CalendarActualData) -> [GoalActivity] {
        let period = week
        var result = saved
        for plan in visible where !plan.isUnplannedTimeLog && period.contains(plan.plannedStart) {
            result.append(.init(title: plan.title, source: plan.externalEventKey == nil ? "Schedule" : "Calendar", date: plan.plannedStart))
        }
        let focusIDs = Set(sessions.map(\.id))
        let linkedIDs = Set(plans.filter { $0.sessionID.map(focusIDs.contains) == true }.map(\.id))
        for entry in data.entries + data.ongoing where period.contains(entry.start) &&
            !focusIDs.contains(entry.id) && !linkedIDs.contains(entry.id) {
            result.append(.init(title: entry.title, source: "Recorded", date: entry.start))
        }
        for session in sessions where period.contains(session.startedAt) {
            let title = session.intent.isEmpty ? session.goal?.title ?? "Focus" : session.intent
            result.append(.init(title: title, source: "Focus", date: session.startedAt))
        }
        return result.filter { !needsReview || (suggestions?.link($0.title, in: goals) ?? goals.link($0.title)) == .review }.sorted { $0.date > $1.date }
    }

    private func reload() {
        notice = false
        var rows: [GoalActivity] = []
        do {
            for day in try ThreeThingsStore(container: context.container).history(in: week) where week.contains(day.date) {
                for thing in day.priorities.things.values {
                    rows.append(.init(title: thing.title, source: "Three Things", date: day.date))
                }
            }
        } catch { notice = true }
        if let url = context.plannerSidecarURL {
            do {
                let list = try DailyChecklistStore(storeURL: url, container: context.plannerModelContainer).loadAvailable().checklist
                if week.contains(Date()) {
                    let today = DailyChecklist.dateKey(for: Date())
                    for item in list.items where !item.isLogged(on: today) {
                        rows.append(.init(title: item.title, source: "Checklist · Open", date: Calendar.current.startOfDay(for: Date())))
                    }
                }
                for day in list.history(in: week).days where week.contains(day.date) {
                    for item in day.items { rows.append(.init(title: item.title, source: "Checklist", date: day.date)) }
                }
            } catch { notice = true }
        }
        saved = rows
    }
}
#endif
