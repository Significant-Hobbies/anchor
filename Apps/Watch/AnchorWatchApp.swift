import AnchorCore
import AnchorUI
import SwiftData
import SwiftUI
import WatchKit

/// The watch app. Shares the same CloudKit-backed store as the phone and Mac,
/// so a session started anywhere is the session you see here.
@main
struct AnchorWatchApp: App {
    @State private var world: AnchorWatchWorld

    init() {
        _world = State(initialValue: AnchorWatchWorld())
    }

    var body: some Scene {
        WindowGroup {
            WatchRootView(controller: world.controller)
                .anchorAppearance()
                .task {
                    WKApplication.shared().registerForRemoteNotifications()
                }
        }
        .modelContainer(world.container)
    }
}

@MainActor
@Observable
final class AnchorWatchWorld {
    let container: ModelContainer
    let controller: FocusController
    private let recoveryCheckpoint: AnchorRecoveryCheckpoint?

    init() {
        #if ANCHOR_LOCAL_ONLY
        let (container, kind) = AnchorStore.makeLocalResilientContainer()
        #else
        let (container, kind) = AnchorStore.makeResilientContainer()
        #endif
        self.container = container
        if kind == .persistent, let url = container.configurations.first?.url {
            recoveryCheckpoint = AnchorRecoveryCheckpoint(container: container, storeURL: url)
        } else {
            recoveryCheckpoint = nil
        }
        if DemoData.isRequested {
            DemoData.seedIfNeeded(into: container.mainContext)
        }
        // watchOS has no `SystemLanguageModel`, so tagging here is rule-based by
        // construction. The phone or Mac refines it after the store syncs.
        self.controller = FocusController(
            context: container.mainContext,
            tagger: TaggingService(allowsOnDeviceModel: false),
            completionNotifier: SystemSessionCompletionNotifier()
        )
    }
}
