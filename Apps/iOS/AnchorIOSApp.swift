import ActivityKit
import AnchorCore
import AnchorUI
import SwiftData
import SwiftUI
import UIKit

/// The iOS app. Same screens, same store, native shell.
@main
struct AnchorIOSApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var access = makeAnchorAccountAccess(mode: .appleSignIn)
    @State private var world: AnchorAppWorld?

    var body: some Scene {
        WindowGroup {
            AnchorAccountGate(access: access) {
                if let world {
                    AnchorProductRoot(world: world)
                        .modelContainer(world.container)
                        .task {
                            UIApplication.shared.registerForRemoteNotifications()
                        }
                }
            }
            .task(id: access.isUnlocked) {
                guard !access.isUnlocked else { return }
                for activity in Activity<FocusActivityAttributes>.activities {
                    guard !Task.isCancelled else { return }
                    await activity.end(nil, dismissalPolicy: .immediate)
                }
            }
        }
        .onChange(of: access.isUnlocked, initial: true) { _, _ in reconcileWorld() }
        .onChange(of: scenePhase, initial: true) { _, _ in reconcileWorld() }
    }

    private func reconcileWorld() {
        guard access.isUnlocked else {
            world?.suspendConnectedAccess()
            world = nil
            return
        }
        if world == nil, scenePhase == .active {
            // Opening SwiftData can hold a SQLite lock across an immediate Home or
            // lock-screen transition. Give the open time to finish before suspension.
            let assertion = StoreLaunchAssertion()
            defer { assertion.end() }
            world = makeAnchorAppWorld()
        }
        world?.updateRenewalActivity(scenePhase)
    }
}

@MainActor
private final class StoreLaunchAssertion {
    private var identifier: UIBackgroundTaskIdentifier = .invalid

    init() {
        identifier = UIApplication.shared.beginBackgroundTask(withName: "Open Anchor planner") { [weak self] in
            self?.end()
        }
    }

    func end() {
        guard identifier != .invalid else { return }
        let task = identifier
        identifier = .invalid
        UIApplication.shared.endBackgroundTask(task)
    }
}
