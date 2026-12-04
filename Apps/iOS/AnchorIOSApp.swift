import ActivityKit
import AnchorCore
import AnchorUI
import SwiftData
import SwiftUI
import UIKit

/// The iOS app. Same screens, same store, native shell.
@main
struct AnchorIOSApp: App {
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
            .onChange(of: access.isUnlocked, initial: true) { _, unlocked in
                if unlocked {
                    if world == nil { world = makeAnchorAppWorld() }
                } else {
                    world = nil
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
    }
}
