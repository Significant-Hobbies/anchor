#if !os(watchOS)
import AnchorCore
import CloudKit
import Combine
import Foundation
import Observation
import PersonalSyncKit
import SwiftData
import SwiftUI

#if os(macOS)
import CoreGraphics
import UserNotifications
#endif

/// The one process-lifetime world used by both the Mac and iPhone shells.
/// Platform differences are injected here; product state and screens stay shared.
@MainActor
@Observable
public final class AnchorAppWorld {
    public enum PersistenceMode: Sendable {
        case automatic
        case localOnly
    }

    public let container: ModelContainer
    let notifier: SystemSessionCompletionNotifier
    public let controller: FocusController
    public let storeKind: AnchorStore.StoreKind
    fileprivate let iCloudStatus: AnchorICloudSyncStatus?
    public let deviceCommands: AnchorDeviceCommands?
    public let iCloudRenewal: ICloudDeviceRenewalController?
    let deviceExecution: AnchorDeviceExecutionAccess?
    public let navigation: AnchorNavigationModel
    fileprivate let remindersCoordinator: RemindersSyncCoordinator
    @ObservationIgnored private var renewalPhase: ScenePhase = .background
    @ObservationIgnored private var renewalTask: Task<Void, Never>?
    @ObservationIgnored private var renewalAccountEvents: AnyCancellable?

    #if os(macOS)
    private let machineActivityMonitor: MachineActivityMonitor
    @ObservationIgnored private var deviceCommandPollTask: Task<Void, Never>?
    @ObservationIgnored private var backgroundPlannerReminderTask: Task<Void, Never>?
    #endif

    public init(persistenceMode: PersistenceMode = .automatic) {
        let result: (container: ModelContainer, kind: AnchorStore.StoreKind)
        switch persistenceMode {
        case .automatic:
            result = AnchorStore.makeResilientContainer()
        case .localOnly:
            result = AnchorStore.makeLocalResilientContainer()
        }

        container = result.container
        storeKind = result.kind
        iCloudStatus = result.kind == .persistent && !CloudKitSchemaSeed.isRequested ? AnchorICloudSyncStatus() : nil
        navigation = AnchorNavigationModel(
            selectedTab: DemoData.initialTab.flatMap(AnchorTab.demoValue) ?? .today
        )
        if CloudKitSchemaSeed.isRequested, result.kind == .localOnly,
           let seedURL = CloudKitSchemaSeed.storeURL(),
           seedURL == result.container.configurations.first?.url {
            do {
                try CloudKitSchemaSeed.seedIfNeeded(into: result.container.mainContext)
            } catch {
                fatalError("Anchor could not save its CloudKit schema seed: \(error)")
            }
        } else if DemoData.isRequested {
            DemoData.seedIfNeeded(into: result.container.mainContext)
        }

        let notifier = SystemSessionCompletionNotifier()
        self.notifier = notifier
        #if os(iOS)
        let focusController = FocusController(
            context: result.container.mainContext,
            completionNotifier: notifier,
            liveActivityCoordinator: ActivityKitLiveActivityCoordinator()
        )
        #else
        let focusController = FocusController(
            context: result.container.mainContext,
            completionNotifier: notifier
        )
        #endif
        controller = focusController
        let reminders = RemindersSyncCoordinator()
        remindersCoordinator = reminders
        let privateICloudAvailable = result.kind == .persistent && !CloudKitSchemaSeed.isRequested && !DemoData.isRequested
        let commands = privateICloudAvailable
            ? AnchorDeviceCommands(context: result.container.mainContext, controller: focusController,
                                   linkedReminderMutation: { [weak reminders] block, mutation in
                guard let reminders else { throw RemindersSyncError.accessDenied }
                try reminders.prepareLinkedMutation(block, mutation: mutation)
            }) : nil
        deviceCommands = commands
        iCloudRenewal = privateICloudAvailable ? ICloudDeviceRenewalController(product: .anchor) : nil
        deviceExecution = commands.map { AnchorDeviceExecutionAccess(commands: $0) }

        #if os(macOS)
        machineActivityMonitor = MachineActivityMonitor(
            context: result.container.mainContext,
            controller: focusController
        )
        if deviceCommands != nil {
            deviceCommandPollTask = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    guard let commands = self?.deviceCommands else { return }
                    await commands.syncNow()
                    try? await Task.sleep(for: .seconds(20))
                }
            }
        }
        if storeKind != .inMemory, !CloudKitSchemaSeed.isRequested,
           PlannerStartReminder.allowsSystemScheduling() {
            backgroundPlannerReminderTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(60))
                    guard let self else { return }
                    self.refreshBackgroundPlannerReminders()
                }
            }
        }
        #endif
        if iCloudRenewal != nil {
            renewalAccountEvents = NotificationCenter.default.publisher(for: .CKAccountChanged)
                .receive(on: RunLoop.main)
                .sink { [weak self] _ in self?.renewalAccountChanged() }
        }
    }

    deinit {
        renewalTask?.cancel()
        #if os(macOS)
        deviceCommandPollTask?.cancel()
        #endif
    }

    /// The App passes its aggregate scene phase. One inactive iPad window
    /// must not cancel an enrollment in another active window.
    public func updateRenewalActivity(_ phase: ScenePhase) {
        renewalPhase = phase
        #if os(macOS)
        deviceExecution?.updateReachability(true)
        #else
        deviceExecution?.updateReachability(phase == .active)
        #endif
        if phase == .background {
            stopRenewal()
        } else if phase == .active, renewalTask == nil {
            startRenewal()
        }
    }

    private func startRenewal() {
        guard let renewal = iCloudRenewal else { return }
        renewalTask = Task { @MainActor [weak self] in
            // Let a cancelled operation finish writing its recovery state.
            while renewal.isBusy && !Task.isCancelled { try? await Task.sleep(for: .milliseconds(100)) }
            guard !Task.isCancelled else { return }
            await renewal.refreshStatus()
            while !Task.isCancelled, self != nil {
                if self?.renewalPhase == .active,
                   renewal.status.state == .enrolled || renewal.status.state == .pendingEnrollment {
                    await renewal.renewIfNeeded(minimumInterval: 900)
                }
                try? await Task.sleep(for: .seconds(600))
            }
        }
    }

    private func stopRenewal() {
        renewalTask?.cancel()
        renewalTask = nil
        iCloudRenewal?.cancelCurrentOperation()
    }

    private func renewalAccountChanged() {
        deviceExecution?.accountChanged()
        stopRenewal()
        if renewalPhase == .active { startRenewal() }
    }

    public var canPrepareHostedMigration: Bool {
        storeKind == .persistent && !DemoData.isRequested && !CloudKitSchemaSeed.isRequested &&
            iCloudStatus?.canPrepareHostedMigration == true && !controller.hasSession && !controller.isCapturing && !controller.hasCaptureDraft && !container.mainContext.hasChanges
    }

    public func prepareHostedMigrationSource() throws {
        guard canPrepareHostedMigration else {throw CocoaError(.fileWriteUnknown)}
        suspendConnectedAccess()
        #if os(macOS)
        machineActivityMonitor.stop()
        backgroundPlannerReminderTask?.cancel()
        backgroundPlannerReminderTask=nil
        #endif
    }

    public func suspendConnectedAccess() {
        deviceCommands?.suspend()
        deviceExecution?.suspend()
        renewalPhase = .background
        stopRenewal()
        #if os(macOS)
        deviceCommandPollTask?.cancel()
        #endif
    }

    fileprivate func importPlannerData() {
        guard storeKind != .inMemory, !CloudKitSchemaSeed.isRequested,
              let url = container.configurations.first?.url else { return }
        let defaults = UserDefaults.standard
        // Each screen retries its own store and can report a specific read error.
        _ = try? DailyChecklistStore(storeURL: url, container: container).loadAvailable()
        _ = try? DayLedgerStore(storeURL: url, container: container).load()
        _ = try? PlannerCheckInStore(storeURL: url, container: container).load()
        let legacy: [PlannerContinuityPreferences.Setting: Double?] = [
            .timetableHourHeight: defaults.object(forKey: "anchor.calendar.hour-height") as? Double,
            .timetableGridMinutes: (defaults.object(forKey: TimetableStep.preferenceKey) as? Int).map(Double.init),
            .plannerReminderLeadMinutes: (defaults.object(forKey: PlannerStartReminder.leadKey) as? Int).map(Double.init)
        ]
        try? PlannerContinuityPreferences.importLegacy(legacy.compactMapValues { $0 }, into: container)
    }

    #if os(macOS)
    /// The menu-bar process can outlive every planner window.
    private func refreshBackgroundPlannerReminders() {
        let context = container.mainContext
        guard let blocks = try? context.fetch(FetchDescriptor<PlanBlock>()),
              let templates = try? context.fetch(FetchDescriptor<ScheduleTemplate>()),
              let removals = try? context.fetch(FetchDescriptor<RemovedCalendarOccurrence>()) else { return }
        let defaults = UserDefaults.standard
        let visible = CalendarBlockVisibility.filter(
            blocks, accountsData: defaults.data(forKey: CalendarSyncCoordinator.accountsKey) ?? Data(),
            disconnectedData: defaults.data(forKey: CalendarSyncCoordinator.disconnectedAccountsKey) ?? Data(),
            appleData: defaults.data(forKey: CalendarSyncCoordinator.appleSelectionKey) ?? Data(),
            removed: Set(removals.map(\.eventKey))
        )
        let preferences = (try? context.fetch(PlannerContinuityPreferences.descriptor)) ?? []
        let lead = PlannerContinuityPreferences.value(.plannerReminderLeadMinutes, in: preferences).flatMap { Int(exactly: $0) }
            ?? defaults.object(forKey: PlannerStartReminder.leadKey) as? Int ?? PlannerStartReminder.defaultLead
        let entries = lead < 0 ? [] : PlannerStartReminder.upcoming(blocks: visible, templates: templates, removed: Set(removals.map(\.eventKey)))
        notifier.reconcileStartReminders(PlannerReminderUpdate(entries: entries, leadMinutes: lead), canRequestPermission: false)
    }
    #endif
}

/// The identical product root used by the Mac and iPhone WindowGroups.
public struct AnchorProductRoot: View {
    @Environment(\.scenePhase) private var scenePhase
    private let world: AnchorAppWorld

    public init(world: AnchorAppWorld) {
        self.world = world
    }

    public var body: some View {
        RootView(
            controller: world.controller,
            storeKind: world.storeKind,
            navigation: world.navigation,
            notifier: world.notifier,
            remindersCoordinator: world.remindersCoordinator
        )
            .anchorAppearance()
            .environment(world.iCloudStatus)
            .environment(world.deviceCommands)
            .environment(world.iCloudRenewal)
            .environment(world.deviceExecution)
            .task {
                world.importPlannerData()
            }
            .task(id: scenePhase) {
                if scenePhase == .active { await world.iCloudStatus?.refreshAccount() }
            }
            #if os(iOS)
            .task(id: scenePhase) {
                guard scenePhase == .active, let commands = world.deviceCommands else { return }
                while !Task.isCancelled {
                    await commands.syncNow()
                    try? await Task.sleep(for: .seconds(20))
                }
            }
            #endif

    }
}

/// Process-lifetime navigation shared by the app window and native Mac menus.
/// Keeping it outside focused values means commands still work from the mini
/// timer and can restore a closed main window at the requested destination.
@MainActor
@Observable
public final class AnchorNavigationModel {
    public var selectedTab: AnchorTab
    public var showsSettings = false

    public init(selectedTab: AnchorTab = .today) {
        self.selectedTab = selectedTab
    }

    public func select(_ tab: AnchorTab) {
        selectedTab = tab
        showsSettings = false
    }

    public func showSettings() {
        showsSettings = true
    }
}

#if os(macOS)
/// A deliberately low-resolution presence monitor. It reads only how many
/// seconds have passed since any keyboard or mouse event; it never sees the
/// event, key, app, window, website, or pointer location.
@MainActor
private final class MachineActivityMonitor {
    private weak var controller: FocusController?
    private let recorder: MachineActivityRecorder
    private var task: Task<Void, Never>?
    private var untrackedActiveSince: Date?
    private var lastReminderAt: Date?

    init(context: ModelContext, controller: FocusController) {
        self.controller = controller
        recorder = MachineActivityRecorder(context: context)
        task = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                self?.sample()
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    deinit { task?.cancel() }
    func stop() {task?.cancel();task=nil}

    private func sample(at timestamp: Date = Date()) {
        guard let controller else { return }
        let idleSeconds = CGEventSource.secondsSinceLastEventType(
            .combinedSessionState,
            eventType: .null
        )
        recorder.observe(idleSeconds: idleSeconds, isTracking: controller.isRunning, at: timestamp)
        controller.observeMachineIdle(seconds: idleSeconds, at: timestamp)

        let isActivelyUntracked = idleSeconds < 60 && !controller.isRunning
        guard isActivelyUntracked else {
            untrackedActiveSince = nil
            return
        }
        if untrackedActiveSince == nil { untrackedActiveSince = timestamp }
        guard let untrackedActiveSince,
              timestamp.timeIntervalSince(untrackedActiveSince) >= 5 * 60,
              lastReminderAt.map({ timestamp.timeIntervalSince($0) >= 30 * 60 }) ?? true
        else { return }

        lastReminderAt = timestamp
        notifyUntrackedTime()
    }

    private func notifyUntrackedTime() {
        Task {
            let center = UNUserNotificationCenter.current()
            do {
                let allowed = try await center.requestAuthorization(options: [.alert, .sound])
                guard allowed, !Task.isCancelled else { return }
                let content = UNMutableNotificationContent()
                content.title = "Active time isn’t being logged"
                content.body = "Start an Anchor session if this work should be paid."
                content.sound = .default
                let request = UNNotificationRequest(
                    identifier: "anchor.machine-activity.untracked",
                    content: content,
                    trigger: nil
                )
                try await center.add(request)
            } catch {
                // Presence reminders are supplementary and permission may be denied.
            }
        }
    }
}
#endif
#endif
