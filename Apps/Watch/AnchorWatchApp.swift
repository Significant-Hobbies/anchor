import AnchorCore
import AnchorUI
import CloudKit
import SwiftData
import SwiftUI
import WatchKit

/// The watch app. Shares the same CloudKit-backed store as the phone and Mac,
/// so a session started anywhere is the session you see here.
@main
struct AnchorWatchApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var access = makeAnchorAccountAccess(mode: .iCloud)
    @State private var world: AnchorWatchWorld?
    @State private var hostedTimer: AnchorHostedWatchTimer?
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
                } else if let hostedTimer {
                    HostedWatchRootView(timer: hostedTimer).anchorTheme()
                } else {
                    AnchorStartupAuthorityStatus(decision: authorityDecision, retry: startAuthorityCheck)
                }
            }
            .onChange(of: access.isUnlocked, initial: true) { _, unlocked in
                if unlocked, scenePhase == .active { startAuthorityCheck() }
                else { closeWorlds() }
            }
            .onChange(of: scenePhase, initial: true) { _, phase in
                if phase == .active, access.isUnlocked { startAuthorityCheck() }
                else if phase == .background {
                    // Recheck the owner-scoped marker BEFORE reopening any
                    // old Watch CloudKit writer on the next foreground visit.
                    authorityGeneration = UUID()
                    authorityTask?.cancel(); authorityTask = nil
                    world = nil
                    hostedTimer?.suspend()
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .CKAccountChanged)) { _ in
                closeWorlds()
                Task {
                    await access.refresh()
                    if scenePhase == .active, access.isUnlocked { startAuthorityCheck() }
                }
            }
        }
    }

    private func closeWorlds() {
        authorityGeneration = UUID()
        authorityTask?.cancel(); authorityTask = nil; authorityDecision = nil
        world = nil
        hostedTimer?.suspend(); hostedTimer = nil
    }

    private func startAuthorityCheck() {
        guard access.isUnlocked, scenePhase == .active, world == nil, hostedTimer == nil, authorityTask == nil else { return }
        authorityDecision = nil
        let generation = UUID(); authorityGeneration = generation
        authorityTask = Task { @MainActor in
            let decision = await inspectAnchorStartupAuthority()
            guard authorityGeneration == generation, !Task.isCancelled, access.isUnlocked else { return }
            authorityTask = nil; authorityDecision = decision
            if decision == .direct { world = AnchorWatchWorld() }
            else if decision == .hosted {
                #if ANCHOR_LOCAL_ONLY
                if let fixture = ProcessInfo.processInfo.environment["ANCHOR_WATCH_TIMER_FIXTURE"] {
                    hostedTimer = AnchorHostedWatchTimer.syntheticFixture(fixture)
                } else { hostedTimer = AnchorHostedWatchTimer() }
                #else
                hostedTimer = AnchorHostedWatchTimer()
                #endif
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
