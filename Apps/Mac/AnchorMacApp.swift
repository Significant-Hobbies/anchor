import AnchorCore
import AnchorUI
import AppKit
import SwiftData
import SwiftUI

/// The Mac app: a normal window plus a menu-bar presence, because the whole
/// point is that the timer stays reachable while you work in something else.
@main
struct AnchorMacApp: App {
    @State private var access = makeAnchorAccountAccess(mode: AnchorAccountAccess.macMode)
    @State private var world: AnchorAppWorld?
    @State private var authorityDecision: AnchorHostedStartupGate.Decision?
    @State private var authorityTask: Task<Void, Never>?
    @State private var authorityGeneration = UUID()
    @State private var hostedWorkspace: AnchorHostedNativeWorkspace?
    @State private var showHostedMigration = false
    @State private var preparingHosted = false
    @State private var sourceStoppedForHosted = false
    @Environment(\.openWindow) private var openWindow
    @Environment(\.scenePhase) private var scenePhase

    init() {
        AnchorSystemDiagnostics.start()
    }

    /// Raise the main window from the menu bar. Activation is explicit because a
    /// menu-bar app is not frontmost when the panel is showing.
    private func openMainWindow() {
        openWindow(id: "main")
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    private var unlockedWorld: AnchorAppWorld? { access.isUnlocked && !preparingHosted ? world : nil }

    var body: some Scene {
        // Identified so the menu-bar panel can raise it with `openWindow(id:)`.
        Window("Anchor", id: "main") {
            AnchorAccountGate(access: access) {
                if let world = unlockedWorld {
                    AnchorProductRoot(world: world)
                        .modelContainer(world.container)
                        .anchorQualifiedHostedMigration {showHostedMigration=true}
                        .task {
                            NSApplication.shared.registerForRemoteNotifications()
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
            .frame(minWidth: 720, minHeight: 560)
        }
        .defaultSize(width: 1_000, height: 720)
        .onChange(of: access.isUnlocked, initial: true) { _, _ in reconcileWorld() }
        .onChange(of: scenePhase, initial: true) { _, _ in reconcileWorld() }
        .commands {
            AnchorNavigationCommands(
                navigation: unlockedWorld?.navigation,
                openMainWindow: openMainWindow
            )

            CommandMenu("Focus") {
                Button("Lock a Distraction") {
                    unlockedWorld?.controller.beginManualCapture()
                }
                .keyboardShortcut("l", modifiers: [.command, .shift])
                .disabled(unlockedWorld?.controller.hasSession != true)

                Divider()

                Button(unlockedWorld?.controller.isPaused == true ? "Resume Session" : "Pause Session") {
                    if let controller = unlockedWorld?.controller {
                        controller.isPaused ? controller.resume() : controller.pause()
                    }
                }
                .keyboardShortcut("p", modifiers: [.command, .shift])
                .disabled(unlockedWorld?.controller.hasSession != true)

                Button("End Session") {
                    unlockedWorld?.controller.end(reason: .endedEarly)
                }
                .keyboardShortcut(".", modifiers: .command)
                .disabled(unlockedWorld?.controller.hasSession != true)
            }
        }

        // The same compact surface as a detachable floating window, for people
        // whose menu bar is already full — and it keeps the mini UI reachable
        // when the menu-bar item is hidden behind the overflow chevron.
        Window("Mini Timer", id: "compact") {
            compactPanel()
        }
        .windowResizability(.contentSize)
        .defaultPosition(.topTrailing)
        .keyboardShortcut("0", modifiers: .command)

        MenuBarExtra {
            compactPanel(onQuit: { NSApplication.shared.terminate(nil) })
        } label: {
            MenuBarLabel(controller: unlockedWorld?.controller)
        }
        .menuBarExtraStyle(.window)
    }

    private func reconcileWorld() {
        if access.isUnlocked {
            if world == nil, hostedWorkspace == nil, authorityTask == nil { startAuthorityCheck() }
            world?.updateRenewalActivity(scenePhase)
        } else {
            authorityGeneration = UUID()
            authorityTask?.cancel(); authorityTask = nil; authorityDecision = nil
            hostedWorkspace?.suspend();hostedWorkspace=nil
            world?.suspendConnectedAccess()
            world = nil
        }
    }

    private func startAuthorityCheck() {
        guard access.isUnlocked, world == nil, hostedWorkspace == nil, authorityTask == nil else { return }
        authorityDecision = nil
        let generation = UUID(); authorityGeneration = generation
        authorityTask = Task { @MainActor in
            let decision = await inspectAnchorStartupAuthority()
            guard authorityGeneration == generation, !Task.isCancelled, access.isUnlocked else { return }
            authorityTask = nil; authorityDecision = decision
            if decision == .direct {
                world = makeAnchorAppWorld()
                world?.updateRenewalActivity(scenePhase)
            } else if decision == .hosted {hostedWorkspace=AnchorHostedNativeWorkspace()}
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

    @ViewBuilder
    private func compactPanel(onQuit: (() -> Void)? = nil) -> some View {
        if let world = unlockedWorld {
            CompactPanel(controller: world.controller, onOpenWindow: openMainWindow, onQuit: onQuit)
                .anchorAppearance()
                .modelContainer(world.container)
        } else {
            VStack(spacing: Space.sm) {
                Button(access.isUnlocked ? "Open Anchor journal" : "Sign in to Anchor", action: openMainWindow)
                if let onQuit {
                    Button("Quit Anchor", action: onQuit)
                }
            }
            .padding(Space.md)
        }
    }
}

private struct AnchorNavigationCommands: Commands {
    let navigation: AnchorNavigationModel?
    let openMainWindow: () -> Void

    var body: some Commands {
        CommandMenu("Navigate") {
            Button("Focus timer") { route(to: .focus) }
                .keyboardShortcut("1", modifiers: .command)
                .disabled(navigation == nil)
            Button("Today") { route(to: .today) }
                .keyboardShortcut("2", modifiers: .command)
                .disabled(navigation == nil)
            Button("Schedule") { route(to: .schedule) }
                .keyboardShortcut("3", modifiers: .command)
                .disabled(navigation == nil)
            Button("Goals") { route(to: .goals) }
                .keyboardShortcut("5", modifiers: .command)
                .disabled(navigation == nil)
            Button("Analysis") { route(to: .history) }
                .keyboardShortcut("4", modifiers: .command)
                .disabled(navigation == nil)
        }

        CommandGroup(replacing: .appSettings) {
            Button("Settings…") {
                guard let navigation else { return }
                navigation.showSettings()
                openMainWindow()
            }
                .keyboardShortcut(",", modifiers: .command)
            .disabled(navigation == nil)
        }
    }

    private func route(to tab: AnchorTab) {
        guard let navigation else { return }
        navigation.select(tab)
        openMainWindow()
    }
}

/// What sits in the menu bar. Shows the countdown while running so you never
/// have to switch windows to know where you are.
struct MenuBarLabel: View {
    let controller: FocusController?

    var body: some View {
        if let controller, controller.hasSession {
            let seconds = controller.session?.account.isOpenEnded == true
                ? controller.elapsed
                : controller.remaining
            HStack(spacing: 4) {
                anchorMark
                if controller.isPaused {
                    Image(systemName: "pause.fill")
                        .font(.system(size: 8, weight: .bold))
                }
                Text(Format.clock(seconds)).monospacedDigit()
            }
            .accessibilityLabel(controller.isPaused ? "Anchor paused, \(Format.clock(seconds))" : "Anchor running, \(Format.clock(seconds))")
        } else {
            anchorMark
                .accessibilityLabel("Anchor")
        }
    }

    private var anchorMark: some View {
        Image("MenuBarIcon")
            .resizable()
            .renderingMode(.template)
            .scaledToFit()
            .frame(width: 16, height: 16)
    }
}
