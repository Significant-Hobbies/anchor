import Foundation

/// Elapsed time within each category. Different categories can overlap, so
/// their rows aren't summed to produce a claim about hours in the day.
public struct ScheduleDrift {
    public struct Row: Identifiable {
        public let id: String
        public let plans, actuals: [DayLedgerEntry]
        public let planned, recorded: TimeInterval
        public let starts: [TimeInterval]
        public let missing: Int
        public let added: TimeInterval
        public let recovered: TimeInterval
        public var delta: TimeInterval? {
            missing == 0 && !plans.isEmpty ? recorded - planned : nil
        }
    }

    public let rows: [Row]
    public let plans, actuals: [DayLedgerEntry]

    public static func category(_ title: String) -> String {
        let words = Set(title.lowercased().split { !$0.isLetter })
        if !words.isDisjoint(with: ["study", "studying", "course", "learning"]) { return "Study" }
        if !words.isDisjoint(with: ["resume", "applications", "jobs"]) { return "Career" }
        return ActivityCategory.suggestion(for: title).rawValue.capitalized
    }

    public init(_ comparison: DayLedgerComparison, period: DateInterval) {
        let plans = comparison.plans
        let actuals = comparison.actuals
        self.plans = plans
        self.actuals = actuals
        let groupedPlans = Dictionary(grouping: plans) { Self.category($0.title) }
        let groupedActuals = Dictionary(grouping: actuals) { Self.category($0.title) }
        let links = Dictionary(grouping: actuals) { $0.sourcePlanID ?? $0.id }
        let planIDs = Set(plans.map(\.id))
        func duration(_ entries: [DayLedgerEntry]) -> Double {
            var end = period.start
            var seconds = 0.0
            for item in entries.sorted(by: { $0.start < $1.start }) {
                seconds += max(0, min(item.end, period.end).timeIntervalSince(max(end, item.start)))
                end = max(end, item.end)
            }
            return seconds
        }
        rows = Set(groupedPlans.keys).union(groupedActuals.keys).map { name in
            let scheduled = groupedPlans[name] ?? []
            let logged = groupedActuals[name] ?? []
            var starts: [Double] = []
            var recovered = 0.0
            var missing = 0
            for plan in scheduled {
                guard let linked = links[plan.id], let first = linked.first else {
                    missing += 1
                    continue
                }
                if period.contains(plan.start) && period.contains(first.start) {
                    starts.append(first.start.timeIntervalSince(plan.start))
                }
                let same = linked.filter { Self.category($0.title) == name }
                let inside = same.map { entry -> DayLedgerEntry in
                    var copy = entry
                    copy.start = max(plan.start, entry.start)
                    copy.end = min(plan.end, entry.end)
                    return copy
                }
                let later = same.map { entry -> DayLedgerEntry in
                    var copy = entry
                    copy.start = max(plan.end, entry.start)
                    return copy
                }
                recovered += min(max(0, plan.seconds(in: period) - duration(inside)), duration(later))
            }
            return Row(id: name, plans: scheduled, actuals: logged, planned: duration(scheduled),
                       recorded: duration(logged), starts: starts, missing: missing,
                       added: duration(logged.filter { $0.sourcePlanID == nil && !planIDs.contains($0.id) }),
                       recovered: recovered)
        }.sorted { $0.planned == $1.planned ? $0.id < $1.id : $0.planned > $1.planned }
    }
}
