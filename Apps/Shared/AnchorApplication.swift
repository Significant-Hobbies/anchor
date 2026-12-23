import AnchorCore
import AnchorUI
import Foundation
import SwiftUI

@MainActor
func makeAnchorAccountAccess(mode: AnchorAccountAccess.Mode) -> AnchorAccountAccess {
    #if ANCHOR_LOCAL_ONLY
    let showSignIn = ProcessInfo.processInfo.environment["ANCHOR_TEST_APPLE_GATE"] == "1"
    return .localDevelopment(mode: mode, showSignIn: showSignIn)
    #else
    return AnchorAccountAccess(mode: mode)
    #endif
}

#if !os(watchOS)
/// Build configuration is app-target state, so this tiny shared factory keeps
/// DebugLocal persistence behavior identical without duplicating app worlds.
@MainActor
func makeAnchorAppWorld() -> AnchorAppWorld {
    #if ANCHOR_LOCAL_ONLY
    AnchorAppWorld(persistenceMode: .localOnly)
    #else
    AnchorAppWorld(persistenceMode: .automatic)
    #endif
}
#endif

/// DebugLocal deliberately has no iCloud entitlement. Signed applications
/// establish the account-scoped authority before opening a writable store.
@MainActor
func inspectAnchorStartupAuthority() async -> AnchorHostedStartupGate.Decision {
    #if ANCHOR_LOCAL_ONLY
    if ProcessInfo.processInfo.environment["ANCHOR_HOSTED_FIXTURE"] == "1" {return .hosted}
    return .direct
    #else
    if DemoData.isRequested || CloudKitSchemaSeed.isRequested { return .direct }
    return await AnchorHostedStartupGate.inspectCurrentAccount()
    #endif
}

struct AnchorStartupAuthorityStatus: View {
    let decision: AnchorHostedStartupGate.Decision?
    let retry: () -> Void

    var body: some View {
        VStack(spacing: Space.sm) {
            if decision == nil {
                ProgressView()
                Text("Checking your Anchor journal")
            } else {
                Image(systemName: "icloud.slash")
                    .font(.title)
                    .foregroundStyle(.secondary)
                #if os(watchOS)
                Text(decision == .hosted ? "Use your iPhone or Mac for the hosted journal. Watch sync is unavailable." : "Connect to iCloud to check your journal")
                    .multilineTextAlignment(.center)
                #else
                Text(decision == .hosted ? "Connect this device to your hosted Anchor journal" : "Connect to iCloud to check your journal")
                    .multilineTextAlignment(.center)
                #endif
                Button("Try again", action: retry)
            }
        }
        .padding(Space.lg)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

#if !os(watchOS)
extension View {
    /// Public releases keep the migration entry dormant until the private
    /// authority and native qualification have been completed.
    @MainActor func anchorQualifiedHostedMigration(_ request: @escaping @MainActor @Sendable () -> Void) -> some View {
        #if ANCHOR_HOSTED_QUALIFICATION
        anchorHostedMigrationRequest(request)
        #else
        self
        #endif
    }
}
#endif
