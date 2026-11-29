import AnchorCore
import MetricKit

final class AnchorSystemDiagnostics: NSObject, MXMetricManagerSubscriber {
    @MainActor private static let subscriber = AnchorSystemDiagnostics()

    @MainActor
    static func start() {
        guard !DemoData.isRequested, !CloudKitSchemaSeed.isRequested else { return }
        _ = subscriber
    }

    private override init() {
        super.init()
        let manager = MXMetricManager.shared
        manager.add(self)
        didReceive(manager.pastDiagnosticPayloads)
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        let summaries = payloads.compactMap { payload -> AnchorDiagnostics.SystemEntry? in
            let crashes = payload.crashDiagnostics ?? []
            let hangs = payload.hangDiagnostics ?? []
            guard !crashes.isEmpty || !hangs.isEmpty else { return nil }
            return .init(
                periodEnd: payload.timeStampEnd,
                crashes: crashes.count,
                signals: crashes.compactMap { $0.signal?.intValue },
                hangMilliseconds: hangs.map { Int($0.hangDuration.converted(to: .milliseconds).value) }
            )
        }
        guard !summaries.isEmpty else { return }
        Task { @MainActor in AnchorDiagnostics.shared.addSystemEntries(summaries) }
    }
}
