import AnchorCore
import AnchorUI
import SwiftData
import SwiftUI
import WatchKit

/// The watch app. Shares the same CloudKit-backed store as the phone and Mac,
/// so a session started anywhere is the session you see here.
@main
struct AnchorWatchApp: App {
    @State private var access = makeAnchorAccountAccess(mode: .iCloud)
    @State private var world: AnchorWatchWorld?

    var body: some Scene {
        WindowGroup {
            AnchorAccountGate(access: access) {
                if let world {
                    WatchRootView(controller: world.controller)
                        .anchorAppearance()
                        .modelContainer(world.container)
                        .task {
                            WKApplication.shared().registerForRemoteNotifications()
                        }
                }
            }
            .onChange(of: access.isUnlocked, initial: true) { _, unlocked in
                if unlocked {
                    if world == nil { world = AnchorWatchWorld() }
                } else {
                    world = nil
                }
            }
        }
    }
}

@MainActor
@Observable
final class AnchorWatchWorld {
    let container: ModelContainer
    let controller: FocusController

    init() {
        #if ANCHOR_LOCAL_ONLY
        let (container, _) = AnchorStore.makeLocalResilientContainer()
        #else
        let (container, _) = AnchorStore.makeResilientContainer()
        #endif
        self.container = container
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
