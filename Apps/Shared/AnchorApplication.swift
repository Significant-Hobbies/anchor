import AnchorUI
import Foundation

@MainActor
func makeAnchorAccountAccess(mode: AnchorAccountAccess.Mode) -> AnchorAccountAccess {
    #if ANCHOR_LOCAL_ONLY && DEBUG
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
