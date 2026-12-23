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
    @State private var authorityDecision: AnchorHostedStartupGate.Decision?
    @State private var authorityTask: Task<Void, Never>?
    @State private var authorityGeneration = UUID()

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
                } else {
                    AnchorStartupAuthorityStatus(decision: authorityDecision, retry: startAuthorityCheck)
                }
            }
            .onChange(of: access.isUnlocked, initial: true) { _, unlocked in
                if unlocked { startAuthorityCheck() }
                else {
                    authorityGeneration = UUID()
                    authorityTask?.cancel(); authorityTask = nil; authorityDecision = nil
                    world = nil
                }
            }
        }
    }

    private func startAuthorityCheck() {
        guard access.isUnlocked, world == nil, authorityTask == nil else { return }
        authorityDecision = nil
        let generation = UUID(); authorityGeneration = generation
        authorityTask = Task { @MainActor in
            let decision = await inspectAnchorStartupAuthority()
            guard authorityGeneration == generation, !Task.isCancelled, access.isUnlocked else { return }
            authorityTask = nil; authorityDecision = decision
            if decision == .direct { world = AnchorWatchWorld() }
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
