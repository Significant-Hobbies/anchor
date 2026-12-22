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
    @State private var authorityDecision: AnchorHostedStartupGate.Decision?
    @State private var authorityTask: Task<Void, Never>?
    @State private var authorityGeneration = UUID()
    @State private var hostedWorkspace: AnchorHostedNativeWorkspace?
    @State private var showHostedMigration = false
    @State private var preparingHosted = false
    @State private var sourceStoppedForHosted = false

    var body: some Scene {
        WindowGroup {
            AnchorAccountGate(access: access) {
                if let world, !preparingHosted {
                    AnchorProductRoot(world: world)
                        .modelContainer(world.container)
                        .anchorQualifiedHostedMigration {showHostedMigration=true}
                        .task {
                            UIApplication.shared.registerForRemoteNotifications()
                        }
                } else if let hostedWorkspace {
                    AnchorHostedWorkspaceView(workspace:hostedWorkspace,onDirectRestore:resumeOriginalSource)
                } else {
                    AnchorStartupAuthorityStatus(decision: authorityDecision, retry: startAuthorityCheck)
                }
            }
            .sheet(isPresented:$showHostedMigration) {
                AnchorHostedMigrationConsentView(sourceReady:world?.canPrepareHostedMigration == true,prepare:prepareHostedSource)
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
            authorityGeneration = UUID()
            authorityTask?.cancel(); authorityTask = nil; authorityDecision = nil
            hostedWorkspace?.suspend();hostedWorkspace=nil
            world?.suspendConnectedAccess()
            world = nil
            return
        }
        if world == nil, hostedWorkspace == nil, scenePhase == .active, authorityTask == nil { startAuthorityCheck() }
        world?.updateRenewalActivity(scenePhase)
    }

    private func startAuthorityCheck() {
        guard access.isUnlocked, scenePhase == .active, world == nil, hostedWorkspace == nil, authorityTask == nil else { return }
        authorityDecision = nil
        let generation = UUID(); authorityGeneration = generation
        authorityTask = Task { @MainActor in
            let decision = await inspectAnchorStartupAuthority()
            guard authorityGeneration == generation, !Task.isCancelled, access.isUnlocked else { return }
            authorityTask = nil; authorityDecision = decision
            if decision == .hosted {hostedWorkspace=AnchorHostedNativeWorkspace();return}
            guard decision == .direct, scenePhase == .active else { return }
            // Give the synchronous SQLite open time to finish before suspension.
            let assertion = StoreLaunchAssertion()
            defer { assertion.end() }
            world = makeAnchorAppWorld()
            world?.updateRenewalActivity(scenePhase)
        }
    }
    private func prepareHostedSource(ticket:String) async throws {
        guard world?.canPrepareHostedMigration == true else {throw CocoaError(.fileWriteUnknown)}
        preparingHosted=true
        let hosted=AnchorHostedNativeWorkspace()
        let connected=await hosted.enrollMigratingSource(ticket:ticket,confirmed:true,freezeSource:{ deviceID in
            guard let source=world,source.canPrepareHostedMigration else {throw CocoaError(.fileWriteUnknown)}
            try source.prepareHostedMigrationSource();sourceStoppedForHosted=true
            try await hosted.prepareSourceDraft(source:source.container,verifiedDeviceID:deviceID,confirmed:true,otherDevicesQuiesced:true)
            world=nil;hostedWorkspace=hosted;authorityDecision = .hosted
        })
        preparingHosted=false
        if !connected && world != nil {
            if sourceStoppedForHosted {world=nil;authorityDecision=nil;startAuthorityCheck()}
            sourceStoppedForHosted=false
            throw CocoaError(.fileWriteUnknown)
        }
        sourceStoppedForHosted=false
        // A lost finish after the local fence leaves the hosted recovery UI
        // reachable. Never reopen the ordinary iCloud source speculatively.
    }

    private func resumeOriginalSource() {
        hostedWorkspace=nil;authorityDecision=nil;startAuthorityCheck()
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
