// Mac and iPhone screens. The watch is a genuinely different shape — no
// file exporter, no pasteboard, no keyboard shortcuts — so it gets its own
// views in Watch/ rather than a pile of size guards in these.
#if !os(watchOS)
import AnchorCore
import Charts
import CoreData
import SwiftData
import SwiftUI

/// Compare the plan with what happened and follow up on interruptions.
public struct AnalyticsScreen: View {
    @Environment(\.anchorWorkspaceMaxWidth) private var workspaceMaxWidth
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.anchorTheme) private var theme
    @Environment(\.modelContext) private var context
    @Environment(\.scenePhase) private var scenePhase
    @ScaledMetric(relativeTo: .caption) private var comparisonDeltaWidth: CGFloat = 48
    @Query(sort: \FocusSession.startedAt, order: .reverse) private var sessions: [FocusSession]
    @Query(sort: \PlanBlock.plannedStart) private var plans: [PlanBlock]
    @Query(sort: \DivergenceEvent.occurredAt) private var divergences: [DivergenceEvent]
    private var calendarVisibility = CalendarBlockVisibility()
    @Query(sort: \MachineActivityDay.day, order: .reverse) private var machineDays: [MachineActivityDay]

    @State private var range: Range = .month
    @State private var page: Page = .overview
    @State private var historyScope: ActivityHistoryScope = .all
    @State private var priorityDays: [ThreeThingsHistoryDay]?
    @State private var priorityNotice: String?
    @State private var priorityHistoryRange: Range?

    private enum Page {
        case overview, history, checklist, focusTrends
    }
    @State private var summary: String?
    @State private var isSummarising = false
    @State private var exporting: ExportFormat?

    public init() {}

    public enum Range: String, CaseIterable, Identifiable {
        case week, month, all
        public var id: String { rawValue }

        var label: String {
            switch self {
            case .week: "7 days"
            case .month: "30 days"
            case .all: "All time"
            }
        }

        var days: Int? {
            switch self {
            case .week: 7
            case .month: 30
            case .all: nil
            }
        }
    }

    private var engine: AnalyticsEngine { AnalyticsEngine() }

    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    private var tileMinimumWidth: CGFloat { sizeClass == .compact ? 148 : 190 }
    private var focusPageLabel: String { sizeClass == .compact ? "Focus" : "Focus trends" }
    #else
    private var tileMinimumWidth: CGFloat { 190 }
    private var focusPageLabel: String { "Focus trends" }
    #endif

    private var periodStart: Date {
        guard let days = range.days else { return .distantPast }
        let calendar = Calendar.current
        let start = calendar.date(byAdding: .day, value: 1 - days, to: calendar.startOfDay(for: Date()))
        return start.map { calendar.startOfDay(for: $0) } ?? .distantPast
    }

    private var checklistChartDays: Int { range.days ?? 30 }

    private var records: [SessionRecord] {
        let all = sessions.map { $0.snapshot() }
        let cutoff = periodStart
        return all.filter { $0.startedAt >= cutoff }
    }

    private func exportData(_ format: ExportFormat) -> Data {
        guard format == .workbook else { return format.makeData(from: records) }
        let cutoff = periodStart
        let dayPlan = calendarVisibility.filter(plans).filter { $0.plannedEnd > cutoff }.map { $0.snapshot() }
        let changes = divergences.filter { $0.occurredAt >= cutoff }.map { $0.snapshot() }
        return format.makeData(from: records, plans: dayPlan, divergences: changes)
    }

    private var previousRecords: [SessionRecord] {
        let currentStart = periodStart
        guard let days = range.days,
              let previousStart = Calendar.current.date(byAdding: .day, value: -days, to: currentStart)
        else { return [] }
        return sessions.map { $0.snapshot() }.filter {
            $0.startedAt >= previousStart && $0.startedAt < currentStart
        }
    }

    private var machineRecords: [MachineActivityRecord] {
        let all = machineDays.map { $0.snapshot() }
        let cutoff = periodStart
        return all.filter { $0.day >= cutoff }
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Space.md) {
                #if os(macOS)
                Text("Analysis").font(AnchorTypography.pageTitle)
                #endif

                header

                switch page {
                case .overview:
                    overview
                case .history:
                    activityHistory
                case .checklist:
                    ChecklistInsightsView(periodStart: periodStart, chartDays: checklistChartDays)
                case .focusTrends:
                    focusTrends(records)
                }
            }
            .padding(Space.lg)
            .frame(maxWidth: workspaceMaxWidth, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(theme.canvas)
        .task(id: range) {
            if scenePhase != .background { loadPriorityHistory() }
        }
        .onChange(of: scenePhase) { previous, phase in
            if phase == .active || (previous == .background && phase == .inactive) {
                loadPriorityHistory()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
            if scenePhase == .active { loadPriorityHistory() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .threeThingsChanged)) { _ in
            if scenePhase == .active { loadPriorityHistory() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSPersistentStoreRemoteChange).receive(on: RunLoop.main)) { _ in
            if scenePhase == .active { loadPriorityHistory() }
        }
        .fileExporter(
            isPresented: Binding(get: { exporting != nil }, set: { if !$0 { exporting = nil } }),
            document: exporting.map { ExportDocument(data: exportData($0), contentType: $0.contentType) },
            contentType: exporting?.contentType ?? .json,
            defaultFilename: exporting?.defaultFileName()
        ) { _ in
            exporting = nil
        }
    }

    private var header: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Space.sm) {
                pagePicker.fixedSize()
                Spacer(minLength: 0)
                historyControls
            }
            VStack(alignment: .leading, spacing: Space.sm) {
                pagePicker
                historyControls
            }
        }
    }

    private var pagePicker: some View {
        Picker("Analysis view", selection: $page) {
            Text("Overview").tag(Page.overview)
            Text("History").tag(Page.history)
            Text("Checklist").tag(Page.checklist)
            Text(focusPageLabel).accessibilityLabel("Focus trends").tag(Page.focusTrends)
        }
        .labelsHidden()
        .pickerStyle(.segmented)
        .frame(maxWidth: 390)
    }

    private var historyControls: some View {
        HStack(spacing: Space.xs) {
            Picker("Date range", selection: $range) {
                ForEach(Range.allCases) { option in
                    Text(option.label).tag(option)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .onChange(of: range) { summary = nil }

            if (page == .overview || page == .focusTrends) && !records.isEmpty {
                Menu("Export", systemImage: "square.and.arrow.up") {
                    ForEach(ExportFormat.allCases) { format in
                        Button(format.label, systemImage: format.symbolName) { exporting = format }
                    }
                }
                .labelStyle(.iconOnly)
                .accessibilityLabel("Export history")
                .accessibilityIdentifier("anchor.analysis.export")
            }
        }
        .fixedSize()
    }

    private var overview: some View {
        let visible = calendarVisibility.filter(plans)
        return CalendarActuals(blocks: visible, sessions: sessions, allBlocks: plans) { data in
            VStack(alignment: .leading, spacing: Space.lg) {
                if data.available {
                    let now = Date()
                    let comparison = DayLedgerComparison(
                        period: DateInterval(start: periodStart, end: now),
                        plans: visible.filter { !$0.isUnplannedTimeLog }.map { DayLedgerEntry(plan: $0) },
                        actuals: data.entries,
                        finishedBy: now,
                        matches: { $0.atMinutePrecision.matches($1.atMinutePrecision) }
                    )
                    Card {
                        if comparison.plans.isEmpty && comparison.actuals.isEmpty {
                            VStack(alignment: .leading, spacing: Space.xxs) {
                                Text("Plan vs. actual").font(AnchorTypography.sectionTitle)
                                Text("Your finished time blocks will appear here.")
                                    .font(.subheadline)
                                    .foregroundStyle(theme.textSecondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        } else {
                            LedgerSummary(data: comparison, title: "Plan vs. actual")
                        }
                    }
                }
                let layout = workspaceMaxWidth >= 880 && !typeSize.isAccessibilitySize
                    ? AnyLayout(HStackLayout(alignment: .top, spacing: Space.md))
                    : AnyLayout(VStackLayout(alignment: .leading, spacing: Space.md))
                layout {
                    ThreeThingsInsights(days: displayedPriorityDays, notice: displayedPriorityNotice,
                                        periodStart: periodStart, monthly: range == .all) {
                        historyScope = .threeThings
                        page = .history
                    }
                    ChecklistInsightsView(periodStart: periodStart, chartDays: checklistChartDays) { page = .checklist }
                }
                VStack(alignment: .leading, spacing: Space.sm) {
                    Text("Interruptions").font(AnchorTypography.sectionTitle)
                    InterruptionLog(since: periodStart)
                }
                ObservedHabitsCard(entries: data.entries, blocks: visible, days: range.days)
            }
        }
    }

    private var activityHistory: some View {
        let visible = calendarVisibility.filter(plans)
        return CalendarActuals(blocks: visible, sessions: sessions, allBlocks: plans) { data in
            ActivityHistoryView(
                scope: $historyScope,
                periodStart: periodStart,
                priorities: displayedPriorityDays,
                prioritiesNotice: displayedPriorityNotice,
                plans: visible.map { $0.snapshot() },
                actuals: data.entries,
                changes: divergences.map { $0.snapshot() },
                sessions: records
            )
        }
    }

    private var displayedPriorityDays: [ThreeThingsHistoryDay]? {
        priorityHistoryRange == range ? priorityDays : nil
    }

    private var displayedPriorityNotice: String? {
        priorityHistoryRange == range ? priorityNotice : nil
    }

    private func loadPriorityHistory() {
        if priorityHistoryRange != range { priorityDays = nil }
        priorityHistoryRange = range
        guard context.plannerModelContainer != nil || DemoData.isRequested else {
            priorityNotice = "Three Things history is unavailable in the temporary planner."
            return
        }
        let now = Date()
        do {
            let store = ThreeThingsStore(container: context.container)
            priorityDays = try store.history(in: DateInterval(start: min(periodStart, now), end: now))
            priorityNotice = nil
        } catch {
            priorityNotice = "Couldn’t refresh Three Things history."
        }
    }

    @ViewBuilder
    private func focusTrends(_ records: [SessionRecord]) -> some View {
        if records.isEmpty {
            Text("Timed sessions will appear here after you use Focus.")
                .font(.subheadline)
                .foregroundStyle(theme.textSecondary)
        } else {
            let overview = engine.overview(records)
            tiles(overview)
            dailyChart(records)
            periodComparison(records, previous: previousRecords)
            machinePresenceCard(machineRecords)
            summaryCard(records)
            sessionPatterns(overview)
            workTable(title: "Projects", subtitle: "Time, completion, and interruption load", stats: engine.byProject(records))
            workTable(title: "Tags", subtitle: "Compare the contexts you chose across projects", stats: engine.byTag(records))
            distractionLeaderboard(records)
            distractionTiming(records)
            originSplit(records)
            hourChart(records)
            weekdayChart(records)
            goalTable(records)
        }
    }

    private func periodComparison(_ records: [SessionRecord], previous: [SessionRecord]) -> some View {
        let current = engine.overview(records)
        let prior = engine.overview(previous)
        return Card {
            VStack(alignment: .leading, spacing: Space.sm) {
                SectionHeader("Compared with the prior period", subtitle: range == .all ? "Choose 7 or 30 days to compare" : "Same-length period immediately before this one")
                if range == .all {
                    Text("Period comparison is available for 7- and 30-day views.")
                        .font(.footnote)
                        .foregroundStyle(theme.textSecondary)
                } else if previous.isEmpty {
                    Text("No sessions in the prior period yet.")
                        .font(.footnote)
                        .foregroundStyle(theme.textSecondary)
                } else {
                    comparisonRow("Focused time", current: current.focusedSeconds, previous: prior.focusedSeconds, format: Format.duration)
                    comparisonRow("Sessions", current: Double(current.sessionCount), previous: Double(prior.sessionCount)) { "\(Int($0.rounded()))" }
                    comparisonRow("Sessions run to plan", current: current.completionRate, previous: prior.completionRate, format: Format.percent)
                    comparisonRow("Interruptions / hour", current: current.interruptionsPerHour, previous: prior.interruptionsPerHour) { String(format: "%.1f", $0) }
                }
            }
        }
    }

    private func comparisonRow(
        _ label: String,
        current: Double,
        previous: Double,
        format: (Double) -> String
    ) -> some View {
        let delta = previous == 0 ? nil : (current - previous) / abs(previous)
        return HStack {
            Text(label).font(AnchorTypography.detail).foregroundStyle(theme.textSecondary)
            Spacer()
            Text(format(current))
                .font(AnchorTypography.control.monospacedDigit())
                .foregroundStyle(theme.textPrimary)
            Text(delta.map { String(format: "%+.0f%%", $0 * 100) } ?? "new")
                .font(.system(.caption, design: .rounded).weight(.semibold))
                .foregroundStyle(theme.textTertiary)
                .fixedSize(horizontal: true, vertical: false)
                .frame(minWidth: comparisonDeltaWidth, alignment: .trailing)
        }
    }

    @ViewBuilder
    private func machinePresenceCard(_ records: [MachineActivityRecord]) -> some View {
        #if os(macOS)
        let presence = engine.machinePresence(records)
        Card {
            VStack(alignment: .leading, spacing: Space.sm) {
                SectionHeader("Active versus logged", subtitle: "Keyboard/mouse presence only — no app or window tracking")
                if presence.activeSeconds < 1 {
                    Text("Anchor starts collecting privacy-safe activity totals while it runs in the menu bar.")
                        .font(.footnote)
                        .foregroundStyle(theme.textSecondary)
                } else {
                    HStack(spacing: Space.lg) {
                        presenceMetric("Machine active", Format.duration(presence.activeSeconds), theme.textPrimary)
                        presenceMetric("Logged", Format.duration(presence.trackedSeconds), theme.positive)
                        presenceMetric("Untracked", Format.duration(presence.untrackedSeconds), theme.caution)
                    }
                    ProportionBar(fraction: presence.trackedRate, tint: theme.positive)
                    Text("\(Format.percent(presence.trackedRate)) of active computer time had a running Anchor session.")
                        .font(.caption)
                        .foregroundStyle(theme.textTertiary)
                }
            }
        }
        #endif
    }

    private func presenceMetric(_ label: String, _ value: String, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value).font(.system(.headline, design: .rounded).weight(.semibold)).foregroundStyle(color)
            Text(label).font(.caption).foregroundStyle(theme.textTertiary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func sessionPatterns(_ overview: AnalyticsEngine.Overview) -> some View {
        Card {
            VStack(alignment: .leading, spacing: Space.sm) {
                SectionHeader("Session depth", subtitle: "Whether the time was protected, not merely recorded")
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), spacing: Space.sm)], spacing: Space.sm) {
                    presenceMetric("Uninterrupted", Format.percent(overview.uninterruptedRate), theme.positive)
                    presenceMetric("45m+ sessions", "\(overview.deepSessionCount)", theme.accent)
                    presenceMetric("Abandoned", "\(overview.abandonedCount)", theme.negative)
                }
            }
        }
    }

    private func sessionCountLabel(_ count: Int) -> String {
        count == 1 ? "1 session" : "\(count) sessions"
    }

    private func interruptionCountLabel(_ count: Int) -> String {
        count == 1 ? "1 interruption" : "\(count) interruptions"
    }

    // MARK: Headline

    private func tiles(_ overview: AnalyticsEngine.Overview) -> some View {
        // One minimum can't serve both: 190 gives three even columns at the Mac's
        // 820pt content cap, but on a phone it leaves room for only one, turning
        // six tiles into a full-screen-tall stack. Compact gets 148, which fits two.
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: tileMinimumWidth), spacing: Space.sm)],
            spacing: Space.sm
        ) {
            StatTile(
                label: "Focused",
                value: Format.duration(overview.focusedSeconds),
                detail: sessionCountLabel(overview.sessionCount),
                symbol: "hourglass"
            )
            StatTile(
                label: "Ran to plan",
                value: Format.percent(overview.completionRate),
                detail: "\(overview.completedCount) of \(sessionCountLabel(overview.sessionCount))",
                symbol: "checkmark.seal",
                tint: theme.positive
            )
            StatTile(
                label: "Interruptions",
                value: String(format: "%.1f", overview.interruptionsPerHour),
                detail: "per focused hour · \(overview.distractionCount) total",
                symbol: "bolt.horizontal",
                tint: theme.caution
            )
            StatTile(
                label: "Recovered",
                value: Format.percent(overview.recoveryRate),
                detail: "parked, then kept going",
                symbol: "arrow.uturn.backward",
                tint: theme.accent
            )
            StatTile(
                label: "Longest",
                value: Format.duration(overview.longestSessionSeconds),
                detail: "single focused session",
                symbol: "arrow.up.right"
            )
            StatTile(
                label: "Typical session",
                value: Format.duration(overview.medianSessionSeconds),
                detail: "median length",
                symbol: "timer"
            )
        }
    }

    /// On-device summary. Absent rather than fabricated when the model is unavailable.
    @ViewBuilder
    private func summaryCard(_ records: [SessionRecord]) -> some View {
        Card {
            VStack(alignment: .leading, spacing: Space.xs) {
                SectionHeader("In a sentence", subtitle: "Written on-device by Apple Intelligence")

                if let summary {
                    Text(summary)
                        .font(.callout)
                        .foregroundStyle(theme.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if isSummarising {
                    HStack(spacing: Space.xs) {
                        ProgressView().controlSize(.small)
                        Text("Reading your \(range.label.lowercased())…")
                            .font(.subheadline)
                            .foregroundStyle(theme.textSecondary)
                    }
                } else {
                    let availability = TaggingService.availability
                    if availability.isAvailable {
                        Button("summarise this period") {
                            Task { await summarise(records) }
                        }
                        .buttonStyle(QuietButtonStyle(expands: false))
                    } else {
                        Text(availability.explanation)
                            .font(.footnote)
                            .foregroundStyle(theme.textTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    private func summarise(_ records: [SessionRecord]) async {
        isSummarising = true
        defer { isSummarising = false }
        summary = await TaggingService().summarise(engine.brief(records))
    }

    // MARK: Charts

    private func dailyChart(_ records: [SessionRecord]) -> some View {
        let start = Calendar.current.date(
            byAdding: .day,
            value: -((range.days ?? 30) - 1),
            to: Date()
        ) ?? Date()
        let buckets = engine.byDay(
            records,
            from: range.days == nil ? (records.map(\.startedAt).min() ?? Date()) : start,
            to: Date()
        )

        // Two units on one plot: hours as bars, interruption counts as a line.
        // Swift Charts has a single y-scale, so the line is mapped onto the hours
        // axis and the trailing axis is labelled with the inverse — which keeps
        // the shapes comparable without either series lying about its magnitude.
        let maxHours = max(0.5, buckets.map { $0.focusedSeconds / 3600 }.max() ?? 1)
        let maxBreaks = max(1, Double(buckets.map(\.distractionCount).max() ?? 1))
        let breakScale = maxHours / maxBreaks

        return Card {
            VStack(alignment: .leading, spacing: Space.sm) {
                SectionHeader(
                    "Focus and interruptions by day",
                    subtitle: "Hours focused against the number of times you were pulled away"
                )
                Chart {
                    ForEach(buckets) { bucket in
                        BarMark(
                            x: .value("Day", bucket.day, unit: .day),
                            y: .value("Hours", bucket.focusedSeconds / 3600)
                        )
                        .foregroundStyle(theme.accent.gradient)
                        .cornerRadius(3)
                    }
                    ForEach(buckets) { bucket in
                        LineMark(
                            x: .value("Day", bucket.day, unit: .day),
                            y: .value("Interruptions", Double(bucket.distractionCount) * breakScale)
                        )
                        .foregroundStyle(theme.negative)
                        .lineStyle(StrokeStyle(lineWidth: 2))
                        .interpolationMethod(.catmullRom)
                        .symbol {
                            Circle()
                                .fill(theme.negative)
                                .frame(width: 5, height: 5)
                        }
                    }
                }
                .chartYAxis {
                    AxisMarks(position: .leading) { value in
                        AxisGridLine().foregroundStyle(theme.hairline)
                        AxisValueLabel {
                            if let hours = value.as(Double.self) {
                                Text("\(Int(hours))h").foregroundStyle(theme.textTertiary)
                            }
                        }
                    }
                    AxisMarks(position: .trailing) { value in
                        AxisValueLabel {
                            if let scaled = value.as(Double.self) {
                                Text("\(Int((scaled / breakScale).rounded()))")
                                    .foregroundStyle(theme.negative.opacity(0.75))
                            }
                        }
                    }
                }
                .chartXAxis {
                    AxisMarks(values: .automatic(desiredCount: 5)) { _ in
                        AxisValueLabel(format: .dateTime.month(.abbreviated).day())
                            .foregroundStyle(theme.textTertiary)
                    }
                }
                .frame(height: 190)

                HStack(spacing: Space.md) {
                    legendDot(theme.accent, "Hours focused")
                    legendDot(theme.negative, "Interruptions")
                }
            }
        }
    }

    private func distractionLeaderboard(_ records: [SessionRecord]) -> some View {
        let stats = engine.byDistractionKind(records)
        let maximum = Double(stats.first?.count ?? 1)

        return Card {
            VStack(alignment: .leading, spacing: Space.sm) {
                SectionHeader(
                    "What interrupts you",
                    subtitle: "Ranked by how often, marked by how often it wins"
                )
                if stats.isEmpty {
                    Text("No interruptions captured in this period.")
                        .font(.subheadline)
                        .foregroundStyle(theme.textSecondary)
                } else {
                    ForEach(stats.prefix(8)) { stat in
                        HStack(spacing: Space.sm) {
                            KindGlyph(stat.kind, size: 30)
                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    Text(stat.kind.label)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(theme.textPrimary)
                                    Spacer()
                                    Text("\(stat.count)")
                                        .font(.system(.subheadline, design: .rounded).weight(.semibold))
                                        .monospacedDigit()
                                        .foregroundStyle(theme.textPrimary)
                                }
                                ProportionBar(
                                    fraction: Double(stat.count) / max(1, maximum),
                                    tint: theme.color(for: stat.kind)
                                )
                                HStack(spacing: Space.xs) {
                                    Text(stat.origin.label)
                                    if stat.brokeSessionCount > 0 {
                                        Text("· ended \(stat.brokeSessionCount) session\(stat.brokeSessionCount == 1 ? "" : "s")")
                                            .foregroundStyle(theme.negative)
                                    }
                                    Text("· typically \(Format.duration(stat.medianOffsetSeconds)) in")
                                }
                                .font(.caption)
                                .foregroundStyle(theme.textTertiary)
                            }
                        }
                    }
                }
            }
        }
    }

    private func originSplit(_ records: [SessionRecord]) -> some View {
        let split = engine.byOrigin(records)
        let total = max(1, split.reduce(0) { $0 + $1.count })

        return Card {
            VStack(alignment: .leading, spacing: Space.sm) {
                SectionHeader(
                    "Where it comes from",
                    subtitle: "External is a settings problem. Internal is a habit."
                )
                if split.isEmpty {
                    Text("Nothing captured yet.")
                        .font(.subheadline)
                        .foregroundStyle(theme.textSecondary)
                } else {
                    // A single stacked bar reads faster than a pie for two or three parts.
                    GeometryReader { proxy in
                        HStack(spacing: 2) {
                            ForEach(split, id: \.origin) { entry in
                                RoundedRectangle(cornerRadius: 4)
                                    .fill(theme.color(for: entry.origin).gradient)
                                    .frame(width: max(4, proxy.size.width * Double(entry.count) / Double(total)))
                            }
                        }
                    }
                    .frame(height: 18)

                    FlowRow(spacing: Space.sm) {
                        ForEach(split, id: \.origin) { entry in
                            HStack(spacing: Space.xxs) {
                                Circle()
                                    .fill(theme.color(for: entry.origin))
                                    .frame(width: 7, height: 7)
                                Text("\(entry.origin.label) · \(Format.percent(Double(entry.count) / Double(total)))")
                                    .font(.caption)
                                    .foregroundStyle(theme.textSecondary)
                            }
                        }
                    }
                }
            }
        }
    }

    private func hourChart(_ records: [SessionRecord]) -> some View {
        let buckets = engine.byHour(records).filter { $0.focusedSeconds > 0 || $0.distractionCount > 0 }

        return Card {
            VStack(alignment: .leading, spacing: Space.sm) {
                SectionHeader("When you focus", subtitle: "Hours focused against interruptions taken")
                if buckets.isEmpty {
                    Text("Not enough data yet.")
                        .font(.subheadline)
                        .foregroundStyle(theme.textSecondary)
                } else {
                    let maxHours = max(0.5, buckets.map { $0.focusedSeconds / 3600 }.max() ?? 1)
                    let maxBreaks = max(1, Double(buckets.map(\.distractionCount).max() ?? 1))
                    let breakScale = maxHours / maxBreaks

                    Chart {
                        ForEach(buckets) { bucket in
                            BarMark(
                                x: .value("Hour", bucket.hour),
                                y: .value("Hours focused", bucket.focusedSeconds / 3600)
                            )
                            .foregroundStyle(theme.accent.opacity(0.85))
                            .cornerRadius(3)
                        }
                        ForEach(buckets) { bucket in
                            LineMark(
                                x: .value("Hour", bucket.hour),
                                y: .value("Interruptions", Double(bucket.distractionCount) * breakScale)
                            )
                            .foregroundStyle(theme.negative)
                            .lineStyle(StrokeStyle(lineWidth: 2))
                            .interpolationMethod(.catmullRom)
                            .symbol {
                                Circle()
                                    .fill(theme.negative)
                                    .frame(width: 5, height: 5)
                            }
                        }
                    }
                    .chartYAxis {
                        AxisMarks(position: .leading) { value in
                            AxisGridLine().foregroundStyle(theme.hairline)
                            AxisValueLabel {
                                if let hours = value.as(Double.self) {
                                    Text("\(Int(hours))h").foregroundStyle(theme.textTertiary)
                                }
                            }
                        }
                        AxisMarks(position: .trailing) { value in
                            AxisValueLabel {
                                if let scaled = value.as(Double.self) {
                                    Text("\(Int((scaled / breakScale).rounded()))")
                                        .foregroundStyle(theme.negative.opacity(0.75))
                                }
                            }
                        }
                    }
                    .chartXAxis {
                        AxisMarks(values: .stride(by: 3)) { value in
                            AxisValueLabel {
                                if let hour = value.as(Int.self) {
                                    Text(Format.hour(hour)).foregroundStyle(theme.textTertiary)
                                }
                            }
                        }
                    }
                    .frame(height: 170)

                    HStack(spacing: Space.md) {
                        legendDot(theme.accent, "Focused hours")
                        legendDot(theme.negative, "Interruptions")
                    }
                }
            }
        }
    }

    private func weekdayChart(_ records: [SessionRecord]) -> some View {
        let buckets = engine.byWeekday(records)
        return Card {
            VStack(alignment: .leading, spacing: Space.sm) {
                SectionHeader("Weekday rhythm", subtitle: "Which days reliably hold focused work")
                Chart(buckets) { bucket in
                    BarMark(
                        x: .value("Weekday", weekdayLabel(bucket.weekday)),
                        y: .value("Focused hours", bucket.focusedSeconds / 3600)
                    )
                    .foregroundStyle(theme.accent.gradient)
                    .cornerRadius(3)
                }
                .chartYAxis {
                    AxisMarks { value in
                        AxisGridLine().foregroundStyle(theme.hairline)
                        AxisValueLabel {
                            if let hours = value.as(Double.self) {
                                Text("\(Int(hours))h").foregroundStyle(theme.textTertiary)
                            }
                        }
                    }
                }
                .frame(height: 150)
            }
        }
    }

    private func weekdayLabel(_ weekday: Int) -> String {
        let symbols = Calendar.current.shortWeekdaySymbols
        guard symbols.indices.contains(weekday - 1) else { return "?" }
        return symbols[weekday - 1]
    }

    private func legendDot(_ color: Color, _ label: String) -> some View {
        HStack(spacing: Space.xxs) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(label).font(.caption).foregroundStyle(theme.textSecondary)
        }
    }

    private func goalTable(_ records: [SessionRecord]) -> some View {
        let goals = engine.byGoal(records).prefix(6)
        let maximum = goals.first?.focusedSeconds ?? 1

        return Card {
            VStack(alignment: .leading, spacing: Space.sm) {
                SectionHeader("Where the hours went", subtitle: "Grouped by goal")
                ForEach(Array(goals.enumerated()), id: \.element.id) { index, stat in
                    HStack(spacing: Space.sm) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(stat.title)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(theme.textPrimary)
                                    .lineLimit(1)
                                if let theme = stat.theme {
                                    Chip(theme.label, symbol: theme.symbolName)
                                        .font(.caption)
                                }
                                Spacer()
                                Text(Format.duration(stat.focusedSeconds))
                                    .font(.system(.subheadline, design: .rounded).weight(.semibold))
                                    .monospacedDigit()
                                    .foregroundStyle(theme.textPrimary)
                            }
                            ProportionBar(
                                fraction: stat.focusedSeconds / max(1, maximum),
                                tint: AnchorTheme.tint(index)
                            )
                            Text("\(sessionCountLabel(stat.sessionCount)) · \(interruptionCountLabel(stat.distractionCount))")
                                .font(.caption)
                                .foregroundStyle(theme.textTertiary)
                        }
                    }
                }
            }
        }
    }

    private func workTable(
        title: String,
        subtitle: String,
        stats: [AnalyticsEngine.WorkStat]
    ) -> some View {
        let shown = Array(stats.prefix(8))
        let maximum = shown.first?.focusedSeconds ?? 1
        return Card {
            VStack(alignment: .leading, spacing: Space.sm) {
                SectionHeader(title, subtitle: subtitle)
                if shown.isEmpty {
                    Text("No \(title.lowercased()) used in this period.")
                        .font(.footnote)
                        .foregroundStyle(theme.textSecondary)
                } else {
                    ForEach(Array(shown.enumerated()), id: \.element.id) { index, stat in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(stat.label)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(theme.textPrimary)
                                    .lineLimit(1)
                                Spacer()
                                Text(Format.duration(stat.focusedSeconds))
                                    .font(.system(.subheadline, design: .rounded).weight(.semibold))
                                    .foregroundStyle(theme.textPrimary)
                            }
                            ProportionBar(
                                fraction: stat.focusedSeconds / max(1, maximum),
                                tint: AnchorTheme.tint(index)
                            )
                            Text(
                                "\(sessionCountLabel(stat.sessionCount)) · \(Format.percent(stat.completionRate)) completed · \(String(format: "%.1f", stat.interruptionsPerHour))/h"
                            )
                            .font(.caption)
                            .foregroundStyle(theme.textTertiary)
                        }
                    }
                }
            }
        }
    }

    private func distractionTiming(_ records: [SessionRecord]) -> some View {
        let phases = engine.distractionTiming(records)
        let maximum = max(1, phases.map(\.count).max() ?? 1)
        return Card {
            VStack(alignment: .leading, spacing: Space.sm) {
                SectionHeader("When focus breaks", subtitle: "Early, middle, or final third of the planned session")
                HStack(alignment: .bottom, spacing: Space.sm) {
                    ForEach(phases) { phase in
                        VStack(spacing: Space.xxs) {
                            Text("\(phase.count)")
                                .font(.system(.callout, design: .rounded).weight(.semibold))
                                .foregroundStyle(theme.textPrimary)
                            RoundedRectangle(cornerRadius: 4)
                                .fill(theme.caution.gradient)
                                .frame(height: max(6, 70 * Double(phase.count) / Double(maximum)))
                            Text(phase.phase.label)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(theme.textSecondary)
                            if phase.brokeSessionCount > 0 {
                                Text("\(phase.brokeSessionCount) ended")
                                    .font(.caption2)
                                    .foregroundStyle(theme.negative)
                            }
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
            }
        }
    }

}
#endif
