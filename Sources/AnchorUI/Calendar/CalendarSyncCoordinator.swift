#if os(macOS) || os(iOS)
import AnchorCore
import AuthenticationServices
import Foundation
import SwiftData
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Drives the browser half of the OAuth flow. Injectable so tests (and
/// previews) can complete the flow without opening Safari.
public protocol GoogleAuthSessionRunner: Sendable {
    func authenticate(url: URL, callbackScheme: String) async throws -> URL
}

/// A connected Google account: stable identity plus the owner's calendar
/// selection. Persisted as JSON in UserDefaults — device-local like the
/// Reminders settings, never in the CloudKit schema.
public struct ConnectedGoogleAccount: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var email: String
    public var displayName: String
    public var selectedCalendarIDs: [String]

    public init(id: String, email: String, displayName: String, selectedCalendarIDs: [String] = []) {
        self.id = id
        self.email = email
        self.displayName = displayName
        self.selectedCalendarIDs = selectedCalendarIDs
    }
}

/// Bridges the pure `CalendarSyncService` to the app's SwiftData store, the
/// browser OAuth flow, and device settings. Accounts and selections live in
/// UserDefaults; refresh tokens live in Keychain via `GoogleCredentialStore`.
@MainActor
public final class CalendarSyncCoordinator: NSObject, ObservableObject {
    public static let accountsKey = "anchor.calendar.accounts"
    public static let disconnectedAccountsKey = "anchor.calendar.disconnected-accounts"
    public static let lastSyncKey = "anchor.calendar.last-sync"

    @Published public private(set) var accounts: [ConnectedGoogleAccount] = []
    @Published public private(set) var availableCalendars: [String: [GoogleCalendarInfo]] = [:]
    @Published public private(set) var status: String?
    @Published public private(set) var connectionIssue: String?
    @Published public private(set) var reconnectAccounts: Set<String> = []
    @Published public private(set) var calendarListIssues: [String: String] = [:]
    @Published public private(set) var isConnecting = false

    private let authRunner: any GoogleAuthSessionRunner
    private let tokenClient: GoogleTokenClient
    private let calendarStore: any GoogleCalendarStoreProtocol
    private let credentialStore: any GoogleCredentialStore
    private let service: CalendarSyncService
    private let clientID: String
    private var calendarListRequests: [String: UUID] = [:]
    private var isSyncing = false
    private var syncWaiters: [CheckedContinuation<Void, Never>] = []

    public override init() {
        let store = URLSessionGoogleCalendarStore()
        authRunner = ASWebAuthSessionRunner()
        tokenClient = GoogleTokenClient()
        calendarStore = store
        #if canImport(Security)
        if let bundleID = Bundle.main.bundleIdentifier, bundleID.hasPrefix("com.significanthobbies.anchor.local") {
            credentialStore = KeychainGoogleCredentialStore(service: bundleID + ".google-calendar")
        } else {
            credentialStore = KeychainGoogleCredentialStore()
        }
        #else
        credentialStore = UnconfiguredCredentialStore()
        #endif
        service = CalendarSyncService(store: store)
        clientID = GoogleCalendarConfig.clientID()
        super.init()
        loadAppleSelection()
        accounts = Self.loadAccounts()
    }

    /// Injectable seam for tests and previews.
    public init(
        authRunner: any GoogleAuthSessionRunner,
        tokenClient: GoogleTokenClient,
        calendarStore: any GoogleCalendarStoreProtocol,
        credentialStore: any GoogleCredentialStore,
        defaults: UserDefaults = .standard,
        clientID: String = GoogleCalendarConfig.clientID(),
        hostedWorkspace: AnchorHostedNativeWorkspace? = nil
    ) {
        self.authRunner = authRunner
        self.tokenClient = tokenClient
        self.calendarStore = calendarStore
        self.credentialStore = credentialStore
        self.defaults = defaults
        self.clientID = clientID
        self.hostedWorkspace = hostedWorkspace
        service = CalendarSyncService(store: calendarStore)
        super.init()
        loadAppleSelection()
        accounts = Self.loadAccounts(defaults: defaults)
    }

    private var defaults: UserDefaults = .standard
    private var hostedWorkspace: AnchorHostedNativeWorkspace?
    private var syntheticCalendarFixture = false
    @Published public private(set) var publisher: AnchorHostedNativeWorkspace.CalendarPublisherStatus?
    @Published public private(set) var publisherMessage: String?
    @Published public private(set) var previews: [GoogleCalendarEvent] = []
    private var previewBySource: [String: [GoogleCalendarEvent]] = [:]
    private var hostedRefreshGeneration = UUID()
    private var hostedPreviewActive = true
    private static let googleSelectionRevisionKey = "anchor.calendar.selection-revision"
    private static let appleSelectionRevisionKey = "anchor.apple-calendar.selection-revision"
    public func resumeHostedPreview() { hostedPreviewActive = true; refreshHostedSelections() }
    public func refreshHostedSelections() {
        guard isHosted else { return }
        loadAppleSelection()
        let stored = Self.loadAccounts(defaults: defaults)
        if accounts != stored { accounts = stored }
        let apple = (previewBySource["apple"] ?? []).filter { appleSelection?.contains($0.calendarID) == true }
        let google = (previewBySource["google"] ?? []).filter { event in
            stored.contains { $0.id == event.accountID && $0.selectedCalendarIDs.contains(event.calendarID) }
        }
        if apple != previewBySource["apple"] ?? [] { replacePreview(source: "apple", events: apple) }
        if google != previewBySource["google"] ?? [] { replacePreview(source: "google", events: google) }
    }
    private func isHostedRefreshCurrent(_ generation: UUID) -> Bool {
        !isHosted || hostedPreviewActive && hostedRefreshGeneration == generation
    }
    public func clearHostedPreview() {
        guard isHosted else { return }
        hostedPreviewActive = false
        hostedRefreshGeneration = UUID()
        previewBySource = [:]
        previews = []
        publisher = nil
        publisherMessage = nil
    }
    public var isHosted: Bool { hostedWorkspace != nil }
    var hostedCalendarIDs: Set<UUID> { hostedWorkspace?.calendarBlockIDs ?? [] }

    public convenience init(hosted workspace: AnchorHostedNativeWorkspace) {
        self.init()
        hostedWorkspace = workspace
        #if DEBUG
        let environment = ProcessInfo.processInfo.environment
        if environment["ANCHOR_HOSTED_FIXTURE"] == "1", environment["ANCHOR_HOSTED_CALENDAR_FIXTURE"] == "1",
           let fixtureDefaults = UserDefaults(suiteName: "anchor.hosted.calendar.synthetic.fixture") {
            syntheticCalendarFixture = true
            defaults = fixtureDefaults
            accounts = []
            appleStore = HostedCalendarPreviewFixture()
            selectAppleCalendars(["fixture-calendar"])
        }
        #endif
    }

    public func refreshPublisher() async {
        guard let workspace = hostedWorkspace, hostedPreviewActive else { return }
        let generation = hostedRefreshGeneration
        do {
            let result = try await workspace.calendarPublisherStatus()
            guard isHostedRefreshCurrent(generation) else { return }
            publisher = result; publisherMessage = nil
        } catch { if isHostedRefreshCurrent(generation) { publisherMessage = "Shared calendar access is unavailable. Local previews remain available." } }
    }

    public func claimPublisher(context: ModelContext) async {
        guard let workspace = hostedWorkspace, hostedPreviewActive else { return }
        let generation = hostedRefreshGeneration
        do {
            let result = try await workspace.claimCalendarPublisher(confirmed: true)
            guard isHostedRefreshCurrent(generation) else { return }
            publisher = result; publisherMessage = nil
            _ = await sync(context: context, window: CalendarSyncPolicy.syncWindow(now: Date()))
        } catch { if isHostedRefreshCurrent(generation) { publisherMessage = error.localizedDescription } }
    }

    public func releasePublisher() async {
        guard let workspace = hostedWorkspace, hostedPreviewActive else { return }
        let generation = hostedRefreshGeneration
        do {
            let result = try await workspace.releaseCalendarPublisher(confirmed: true)
            guard isHostedRefreshCurrent(generation) else { return }
            publisher = result; publisherMessage = nil
        } catch { if isHostedRefreshCurrent(generation) { publisherMessage = error.localizedDescription } }
    }

    private func replacePreview(source: String, events: [GoogleCalendarEvent]) {
        previewBySource[source] = events.filter { !$0.isAllDay && !$0.isCancelled }
        previews = previewBySource.values.flatMap { $0 }.sorted { $0.start < $1.start }
    }

    /// A complete fetched window replaces just that window and its exact
    /// selected sources. Foreground rolling refresh cannot erase another
    /// visible historical/future day; cancelled keys remove their preview.
    private func mergePreview(source: String, events: [GoogleCalendarEvent], window: DateInterval,
                              fetched: [String: Set<String>]) {
        let seen = Set(events.map(\.linkKey))
        let retained = (previewBySource[source] ?? []).filter { event in
            !seen.contains(event.linkKey) && !(fetched[event.accountID]?.contains(event.calendarID) == true
                && event.start < window.end && event.end > window.start)
        }
        replacePreview(source: source, events: retained + events)
    }

    func selectedEvents(day: Date) -> [GoogleCalendarEvent] {
        guard let interval = Calendar.current.dateInterval(of: .day, for: day) else { return [] }
        let selectedApple = defaults.data(forKey: Self.appleSelectionKey).flatMap { try? JSONDecoder().decode(Set<String>.self, from: $0) } ?? []
        let selectedGoogle = Self.loadAccounts(defaults: defaults)
        return previews.filter { event in
            guard event.start < interval.end, event.end > interval.start else { return false }
            if event.accountID == AppleCalendarStore.account { return selectedApple.contains(event.calendarID) }
            return selectedGoogle.contains { $0.id == event.accountID && $0.selectedCalendarIDs.contains(event.calendarID) }
        }
    }

    public func preview(day: Date) -> [GoogleCalendarEvent] {
        let dayEvents = selectedEvents(day: day)
        return Self.uniquePreviews(hostedWorkspace?.unrepresentedCalendarEvents(dayEvents, publisher: publisher) ?? dayEvents)
    }

    // Combine identical display slots only. Reconciliation still sees every provider key.
    static func uniquePreviews(_ events: [GoogleCalendarEvent]) -> [GoogleCalendarEvent] {
        struct Slot: Hashable {
            let title: String
            let start: Date
            let end: Date
        }
        var seen = Set<Slot>()
        return events.filter { event in
            let title = event.title.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return seen.insert(Slot(title: title, start: event.start, end: event.end)).inserted
        }
    }

    public var isConfigured: Bool { !syntheticCalendarFixture && !clientID.isEmpty }
    @Published private(set) var appleRefreshedAt: Date?
    @Published private(set) var googleRefreshedAt: Date?
    public var lastSyncedAt: Date? { defaults.object(forKey: Self.lastSyncKey) as? Date }

    static let appleSelectionKey = "anchor.apple-calendar.selection"
    @Published private(set) var appleSelection: Set<String>?
    @Published private(set) var appleChoices: [AppleCalendarChoice] = []
    @Published private(set) var appleStatus: String?
    @Published private(set) var requestingAppleAccess = false
    lazy var appleStore: any AppleCalendarReading = AppleCalendarStore()
    private var appleRevision = UUID()

    private func loadAppleSelection() {
        let ids = defaults.data(forKey: Self.appleSelectionKey).flatMap { try? JSONDecoder().decode(Set<String>.self, from: $0) }
        if ids != appleSelection {
            appleRevision = UUID()
            appleSelection = ids
        }
    }

    var availableSelection: Set<String>? {
        guard let selection = appleSelection, !appleChoices.isEmpty else { return nil }
        let available = selection.intersection(appleChoices.map(\.id))
        return available == selection ? nil : available
    }

    func selectAppleCalendars(_ ids: Set<String>) {
        appleRevision = UUID()
        appleSelection = ids
        defaults.set(try? JSONEncoder().encode(ids), forKey: Self.appleSelectionKey)
        defaults.set(UUID().uuidString, forKey: Self.appleSelectionRevisionKey)
        if isHosted { replacePreview(source: "apple", events: []) }
        appleStatus = ids.isEmpty ? "Choose a calendar to import its timed events." : nil
    }

    func setAppleCalendarSelected(_ id: String, selected: Bool) {
        loadAppleSelection()
        var updated = appleSelection ?? []
        if selected { updated.insert(id) } else { updated.remove(id) }
        selectAppleCalendars(updated)
    }

    func clearUnavailableAppleCalendars() {
        loadAppleSelection()
        if let retained = availableSelection { selectAppleCalendars(retained) }
    }

    func connectApple(context: ModelContext) async {
        guard !requestingAppleAccess else { return }
        requestingAppleAccess = true
        defer { requestingAppleAccess = false }
        do {
            guard try await appleStore.authorize() else { throw AppleCalendarError.denied }
            loadAppleSelection()
            selectAppleCalendars(appleSelection ?? [])
            await syncApple(context: context)
        } catch AppleCalendarError.denied {
            appleStatus = "Allow calendar access for Anchor in Settings to continue."
        } catch {
            appleStatus = "Apple Calendar is unavailable. Try again later."
        }
    }

    var hasCalendarSelection: Bool {
        appleSelection?.isEmpty == false || accounts.contains { !$0.selectedCalendarIDs.isEmpty }
    }

    @discardableResult
    func syncApple(context: ModelContext, window: DateInterval = CalendarSyncPolicy.syncWindow(now: Date()), publish: Bool = true) async -> String? {
        // Other windows can change this device's selection during a fetch.
        if isHosted { refreshHostedSelections() } else { loadAppleSelection() }
        let hostedGeneration = hostedRefreshGeneration
        guard let selection = appleSelection, !Task.isCancelled, isHostedRefreshCurrent(hostedGeneration) else { return nil }
        let revision = appleRevision
        let persistedRevision = defaults.string(forKey: Self.appleSelectionRevisionKey)
        let batch: AppleCalendarBatch
        do {
            batch = try await appleStore.read(selection: selection, window: window)
        } catch {
            guard appleRevision == revision, isHostedRefreshCurrent(hostedGeneration), !Task.isCancelled else { return nil }
            appleChoices = []
            appleStatus = (error as? AppleCalendarError) == .denied
                ? "Allow calendar access for Anchor in Settings to continue."
                : "Couldn’t read calendars. Previous entries were kept."
            return selection.isEmpty ? nil : appleStatus
        }
        loadAppleSelection()
        guard appleRevision == revision, isHostedRefreshCurrent(hostedGeneration), !Task.isCancelled,
              !isHosted || persistedRevision == defaults.string(forKey: Self.appleSelectionRevisionKey) else { return nil }
        if appleChoices != batch.choices { appleChoices = batch.choices }
        guard !batch.fetched.isEmpty else {
            appleStatus = batch.choices.isEmpty ? "No calendars available on this device." :
                (selection.isEmpty ? "Choose a calendar to import its timed events." : "Selected calendars are unavailable. Previous entries were kept.")
            return selection.isEmpty ? nil : appleStatus
        }
        if let workspace = hostedWorkspace {
            guard !context.hasChanges else { return "Save your planner changes before syncing." }
            guard batch.identityComplete else {
                appleStatus = "Calendar identity is ambiguous. Previous entries and previews were kept."
                return appleStatus
            }
            mergePreview(source: "apple", events: batch.events, window: window,
                fetched: [AppleCalendarStore.account: batch.fetched.intersection(selection)])
            if !selection.isEmpty, selection.isSubset(of: batch.fetched) { appleRefreshedAt = Date() }
            guard publish else { return nil }
            do {
                let observed = try await workspace.calendarPublisherStatus()
                guard isHostedRefreshCurrent(hostedGeneration) else { return nil }
                publisher = observed
                let shared = try await workspace.reconcileHostedCalendar(events: batch.events,
                    fetchedCalendars: [AppleCalendarStore.account: batch.fetched.intersection(selection)], window: window,
                    availableAppleCalendars: Set(batch.choices.map(\.id)), isCurrent: { [weak self] in
                        guard let self else { return false }
                        self.loadAppleSelection()
                        return self.appleRevision == revision && self.isHostedRefreshCurrent(hostedGeneration)
                            && self.defaults.string(forKey: Self.appleSelectionRevisionKey) == persistedRevision && !Task.isCancelled
                    })
                guard isHostedRefreshCurrent(hostedGeneration) else { return nil }
                appleStatus = shared ? "Shared calendar refreshed." : "Preview on this device."
                return nil
            } catch { guard isHostedRefreshCurrent(hostedGeneration) else { return nil }; appleStatus = error.localizedDescription; return appleStatus }
        }
        guard !context.hasChanges else {
            appleStatus = "Save your planner changes before syncing."
            return selection.isEmpty ? nil : appleStatus
        }
        do {
            let blocks = try context.fetch(FetchDescriptor<PlanBlock>(predicate: #Predicate { $0.externalEventKey != nil }))
                .filter { $0.externalEventKey.flatMap(GoogleCalendarEvent.linkedCalendar)?.accountID == AppleCalendarStore.account }
            let removed = try context.fetch(FetchDescriptor<RemovedCalendarOccurrence>())
            let plan = CalendarSyncPolicy.plan(
                events: batch.events, blocks: blocks.map { $0.snapshot() }, window: window,
                fetchedCalendars: [AppleCalendarStore.account: batch.fetched.intersection(selection)],
                removedEventKeys: Set(removed.map(\.eventKey))
            )
            var report = CalendarSyncReport(syncedAt: Date())
            report.creations = plan.creations
            report.updates = plan.updates
            report.deletions = plan.deletions
            report.detachments = plan.detachments
            try apply(report: report, to: blocks, context: context)
            appleStatus = batch.fetched == selection
                ? "Updated \(report.syncedAt.formatted(date: .omitted, time: .shortened))"
                : "Some calendars are unavailable. Previous entries were kept."
            return batch.fetched == selection ? nil : appleStatus
        } catch {
            context.rollback()
            appleStatus = "Couldn’t save Apple Calendar events. Try again."
            return appleStatus
        }
    }

    // MARK: - Connect / disconnect

    /// Runs the OAuth flow: browser sign-in, code exchange, identity lookup,
    /// calendar list. Connecting the same Google identity again refreshes its
    /// credentials and calendar list without duplicating the account.
    @discardableResult
    public func connect(reconnecting expected: ConnectedGoogleAccount? = nil) async -> Bool {
        guard isConfigured else {
            connectionIssue = "Google sign-in is not configured in this build yet."
            return false
        }
        guard !isConnecting else { return false }
        connectionIssue = nil
        isConnecting = true
        defer { isConnecting = false }
        do {
            let request = try GoogleCalendarConfig.makeAuthorizationRequest(clientID: clientID)
            let callback = try await authRunner.authenticate(
                url: request.url,
                callbackScheme: GoogleCalendarConfig.callbackScheme(clientID: clientID)
            )
            let code = try GoogleCalendarConfig.authorizationCode(
                fromCallback: callback,
                expectedState: request.state
            )
            let tokens = try await tokenClient.exchange(
                code: code,
                verifier: request.verifier,
                redirectURI: request.redirectURI,
                clientID: clientID
            )
            guard let refreshToken = tokens.refreshToken else {
                throw GoogleCalendarError.missingRefreshToken
            }
            let identity: GoogleAccountIdentity
            if let decoded = tokens.idToken.flatMap(GoogleIDToken.identity(from:)) {
                identity = decoded
            } else {
                identity = try await calendarStore.accountIdentity(accessToken: tokens.accessToken)
            }
            if let expected, expected.id != identity.id {
                connectionIssue = "Choose \(expected.email.isEmpty ? expected.displayName : expected.email) in Google to reconnect this calendar."
                return false
            }
            let calendars: [GoogleCalendarInfo]
            do {
                calendars = try await calendarStore.calendars(accessToken: tokens.accessToken)
            } catch {
                connectionIssue = "Couldn’t load calendars for \(identity.displayName). "
                    + Self.connectionMessage(for: error)
                return false
            }
            if isHosted { accounts = Self.loadAccounts(defaults: defaults) }
            guard expected == nil || accounts.contains(where: { $0.id == identity.id }) else {
                connectionIssue = "This account was removed during sign-in. Add it again to reconnect."
                return false
            }
            try await credentialStore.save(
                GoogleCredentials(
                    accessToken: tokens.accessToken,
                    refreshToken: refreshToken,
                    expiresAt: tokens.expiresAt
                ),
                accountID: identity.id
            )
            calendarListRequests.removeValue(forKey: identity.id)
            calendarListIssues.removeValue(forKey: identity.id)
            availableCalendars[identity.id] = calendars
            if isHosted { accounts = Self.loadAccounts(defaults: defaults) }
            let previous = accounts.first(where: { $0.id == identity.id })
            var account = previous
                ?? ConnectedGoogleAccount(
                    id: identity.id,
                    email: identity.email,
                    displayName: identity.displayName
                )
            account.email = identity.email
            account.displayName = identity.displayName
            let fetchedIDs = Set(calendars.map(\.id))
            account.selectedCalendarIDs = previous?.selectedCalendarIDs.filter { fetchedIDs.contains($0) }
                ?? (isHosted ? [] : calendars.filter(\.isPrimary).map(\.id))
            upsert(account)
            var disconnected = disconnectedAccountIDs
            if disconnected.remove(account.id) != nil { persistDisconnected(disconnected) }
            reconnectAccounts.remove(account.id)
            connectionIssue = nil
            return true
        } catch let error as ASWebAuthenticationSessionError where error.code == .canceledLogin {
            connectionIssue = nil
        } catch {
            connectionIssue = Self.connectionMessage(for: error)
        }
        return false
    }

    private static func connectionMessage(for error: Error) -> String {
        if let googleError = error as? GoogleCalendarError { return googleError.connectionMessage }
        return "Google sign-in could not be completed. Check your connection and try again."
    }

    /// Forget the local account and revoke the grant. Shared block links
    /// remain intact so another connected device does not reimport duplicates.
    public func disconnect(accountID: String, context _: ModelContext, blocks _: [PlanBlock]) async {
        if let credentials = try? await credentialStore.load(accountID: accountID) {
            await tokenClient.revoke(credentials.refreshToken)
        }
        try? await credentialStore.delete(accountID: accountID)
        reconnectAccounts.remove(accountID)
        if isHosted { accounts = Self.loadAccounts(defaults: defaults) }
        accounts.removeAll { $0.id == accountID }
        persistAccounts()
        availableCalendars.removeValue(forKey: accountID)
        calendarListRequests.removeValue(forKey: accountID)
        calendarListIssues.removeValue(forKey: accountID)

        persistDisconnected(disconnectedAccountIDs.union([accountID]))
        if isHosted { replacePreview(source: "google", events: (previewBySource["google"] ?? []).filter { $0.accountID != accountID }) }
        status = "Calendar account disconnected."
    }

    // MARK: - Calendar selection

    public func isCalendarSelected(accountID: String, calendarID: String) -> Bool {
        accounts.first(where: { $0.id == accountID })?.selectedCalendarIDs.contains(calendarID) == true
    }

    public func setCalendarSelected(accountID: String, calendarID: String, selected: Bool) {
        if isHosted { accounts = Self.loadAccounts(defaults: defaults) }
        guard var account = accounts.first(where: { $0.id == accountID }) else { return }
        if selected && !account.selectedCalendarIDs.contains(calendarID) {
            account.selectedCalendarIDs.append(calendarID)
        } else if !selected {
            account.selectedCalendarIDs.removeAll { $0 == calendarID }
        }
        upsert(account)
        if isHosted && !selected { replacePreview(source: "google", events: (previewBySource["google"] ?? []).filter { $0.accountID != accountID || $0.calendarID != calendarID }) }
        if account.selectedCalendarIDs.isEmpty { reconnectAccounts.remove(accountID) }
    }

    /// Refreshes the calendar list for a connected account — used after
    /// connect and by the settings surface on appear.
    public func refreshCalendars(accountID: String) async {
        guard accounts.contains(where: { $0.id == accountID }) else { return }
        let request = UUID()
        calendarListRequests[accountID] = request
        do {
            let token = try await accessToken(for: accountID)
            let calendars = try await calendarStore.calendars(accessToken: token)
            guard calendarListRequests[accountID] == request else { return }
            availableCalendars[accountID] = calendars
            calendarListIssues.removeValue(forKey: accountID)
        } catch {
            guard calendarListRequests[accountID] == request, !Task.isCancelled else { return }
            calendarListIssues[accountID] = "Couldn’t refresh calendars. " + Self.connectionMessage(for: error)
        }
    }

    // MARK: - Sync

    public func sync(context: ModelContext, blocks _: [PlanBlock]) async {
        _ = await sync(context: context, window: CalendarSyncPolicy.syncWindow(now: Date()))
    }

    /// Import the displayed period. Each caller awaits its own period, even when
    /// a rolling import or another window is already in flight.
    @discardableResult
    public func sync(context: ModelContext, window: DateInterval, publish: Bool = true) async -> String? {
        refreshHostedSelections()
        let hostedGeneration = hostedRefreshGeneration
        let googleRevision = defaults.string(forKey: Self.googleSelectionRevisionKey)
        guard isHostedRefreshCurrent(hostedGeneration) else { return nil }
        let appleIssue = await syncApple(context: context, window: window, publish: publish)
        guard !Task.isCancelled, isHostedRefreshCurrent(hostedGeneration),
              !isHosted || googleRevision == defaults.string(forKey: Self.googleSelectionRevisionKey) else { return nil }
        let googleIssue = await syncGoogle(context: context, window: window, hostedGeneration: hostedGeneration, selectionRevision: googleRevision, publish: publish)
        let issues = [appleIssue, googleIssue].compactMap { $0 }
        return issues.isEmpty ? nil : issues.joined(separator: "\n")
    }

    private func syncGoogle(context: ModelContext, window: DateInterval, hostedGeneration: UUID, selectionRevision: String?, publish: Bool) async -> String? {
        if isHosted { accounts = Self.loadAccounts(defaults: defaults) }
        guard accounts.contains(where: { !$0.selectedCalendarIDs.isEmpty }) else { return nil }
        guard isConfigured else {
            return "Direct Google Calendar sync is unavailable in this build. Select your Google calendars under Apple Calendar."
        }
        if isSyncing {
            await withCheckedContinuation { syncWaiters.append($0) }
        }
        isSyncing = true
        defer {
            if syncWaiters.isEmpty { isSyncing = false }
            else { syncWaiters.removeFirst().resume() }
        }
        guard !Task.isCancelled, isHostedRefreshCurrent(hostedGeneration),
              !isHosted || selectionRevision == defaults.string(forKey: Self.googleSelectionRevisionKey) else { return nil }
        if isHosted { accounts = Self.loadAccounts(defaults: defaults) }
        let requested = accounts.filter { !$0.selectedCalendarIDs.isEmpty }
        var syncAccounts: [CalendarSyncAccount] = []
        var expiredAccess: Set<String> = []
        var accessFailures: [String: String] = [:]
        for account in requested {
            do {
                let token = try await accessToken(for: account.id)
                syncAccounts.append(CalendarSyncAccount(
                    id: account.id,
                    accessToken: token,
                    selectedCalendarIDs: Set(account.selectedCalendarIDs)
                ))
            } catch {
                if GoogleCalendarError.requiresReconnect(error, refreshingAccess: true) { expiredAccess.insert(account.id) }
                accessFailures[account.id] = GoogleCalendarError.importMessage(for: error, refreshingAccess: true)
            }
        }

        let batch = await service.fetch(accounts: syncAccounts, window: window)
        guard isHostedRefreshCurrent(hostedGeneration), !Task.isCancelled,
              !isHosted || selectionRevision == defaults.string(forKey: Self.googleSelectionRevisionKey) else { return nil }
        let eligible = Set(requested.filter { accounts.contains($0) }.map(\.id))
        reconnectAccounts = expiredAccess.union(batch.reconnectAccounts).intersection(eligible)
        guard !eligible.isEmpty else { return nil }
        if let workspace = hostedWorkspace {
            guard !context.hasChanges else { return "Save your planner changes before syncing." }
            let snapshot = batch.hostedSnapshot(eligibleAccountIDs: eligible)
            mergePreview(source: "google", events: snapshot.events, window: window, fetched: snapshot.calendars)
            guard publish else { return nil }
            do {
                let observed = try await workspace.calendarPublisherStatus()
                guard isHostedRefreshCurrent(hostedGeneration) else { return nil }
                publisher = observed
                let shared = try await workspace.reconcileHostedCalendar(events: snapshot.events, fetchedCalendars: snapshot.calendars,
                    window: window, isCurrent: { [weak self] in
                        guard let self else { return false }
                        return self.isHostedRefreshCurrent(hostedGeneration)
                            && self.defaults.string(forKey: Self.googleSelectionRevisionKey) == selectionRevision
                            && requested.filter { eligible.contains($0.id) }.allSatisfy(Self.loadAccounts(defaults: self.defaults).contains) && !Task.isCancelled
                    })
                guard isHostedRefreshCurrent(hostedGeneration) else { return nil }
                if accessFailures.isEmpty && snapshot.failures.isEmpty { googleRefreshedAt = Date() }
                status = shared ? "Shared calendars refreshed." : "Preview on this device."
                if !accessFailures.isEmpty || !snapshot.failures.isEmpty { return syncFailure("Some calendars are unavailable. Previous shared entries were kept.") }
                return nil
            } catch { guard isHostedRefreshCurrent(hostedGeneration) else { return nil }; return syncFailure(error.localizedDescription) }
        }
        guard !context.hasChanges else {
            return syncFailure("Calendar import paused while planner edits are being saved. Try again.")
        }

        let report: CalendarSyncReport
        do {
            let linked = FetchDescriptor<PlanBlock>(predicate: #Predicate { $0.externalEventKey != nil })
            let blocks = try context.fetch(linked)
            // Read after the network await so a removal during import also wins.
            let removals = try context.fetch(FetchDescriptor<RemovedCalendarOccurrence>())
            report = batch.reconcile(blocks: blocks.map { $0.snapshot() }, eligibleAccountIDs: eligible,
                                     removedEventKeys: Set(removals.map(\.eventKey)), now: Date())
            let markers = Dictionary(grouping: removals, by: \.eventKey)
            let stale = blocks.filter { block in block.externalEventKey.map { markers[$0] != nil } ?? false }
            for (key, copies) in Dictionary(grouping: stale, by: { $0.externalEventKey! }) {
                RemovedCalendarOccurrence.remember(key: key, blockIDs: copies.map(\.id),
                                                   existing: markers[key] ?? [], in: context)
            }
            try apply(report: report, to: blocks, context: context)
        } catch {
            context.rollback()
            return syncFailure("Anchor could not save the calendar import. Try again.")
        }

        let failures = accessFailures.merging(report.failureReasons) { _, reason in reason }
        let details = requested.compactMap { account -> String? in
            guard eligible.contains(account.id), let reason = failures[account.id] else { return nil }
            let label = account.email.isEmpty ? account.displayName : account.email
            return "\(label) — \(reason)"
        }
        if details.count < eligible.count { defaults.set(report.syncedAt, forKey: Self.lastSyncKey) }
        if !details.isEmpty {
            return syncFailure((details + ["Previously imported entries were kept."]).joined(separator: "\n"))
        }
        if report.creations.isEmpty && report.updates.isEmpty && report.deletions.isEmpty && report.detachments.isEmpty {
            status = "Calendars are up to date."
        } else {
            status = "Imported \(report.creations.count) event\(report.creations.count == 1 ? "" : "s") from Google Calendar."
        }
        return nil
    }

    private func syncFailure(_ message: String) -> String {
        status = message
        return message
    }

    private func apply(report: CalendarSyncReport, to blocks: [PlanBlock], context: ModelContext) throws {
        let byID = Dictionary(blocks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for event in report.creations {
            context.insert(PlanBlock(
                title: event.title,
                plannedStart: event.start,
                plannedSeconds: max(60, Int(event.end.timeIntervalSince(event.start))),
                kind: .commitment,
                flexibility: .fixed
            ).withExternalEventKey(event.linkKey))
        }
        for update in report.updates {
            guard let block = byID[update.blockID] else { continue }
            block.title = update.event.title
            block.plannedStart = update.event.start
            block.plannedSeconds = max(60, Int(update.event.end.timeIntervalSince(update.event.start)))
            block.updatedAt = report.syncedAt
        }
        for blockID in report.deletions {
            if let block = byID[blockID] { context.delete(block) }
        }
        for blockID in report.detachments {
            byID[blockID]?.externalEventKey = nil
        }
        if context.hasChanges { try context.save() }
    }

    // MARK: - Tokens and persistence

    private func accessToken(for accountID: String) async throws -> String {
        guard let credentials = try await credentialStore.load(accountID: accountID) else {
            throw GoogleCalendarError.missingRefreshToken
        }
        guard credentials.isExpired() else { return credentials.accessToken }
        let tokens = try await tokenClient.refresh(
            credentials.refreshToken,
            clientID: clientID
        )
        let updated = GoogleCredentials(
            accessToken: tokens.accessToken,
            refreshToken: tokens.refreshToken ?? credentials.refreshToken,
            expiresAt: tokens.expiresAt
        )
        try await credentialStore.save(updated, accountID: accountID)
        return updated.accessToken
    }

    private func upsert(_ account: ConnectedGoogleAccount) {
        if isHosted { accounts = Self.loadAccounts(defaults: defaults) }
        if let index = accounts.firstIndex(where: { $0.id == account.id }) {
            accounts[index] = account
        } else {
            accounts.append(account)
        }
        persistAccounts()
    }

    private var disconnectedAccountIDs: Set<String> {
        guard let data = defaults.data(forKey: Self.disconnectedAccountsKey) else { return [] }
        return (try? JSONDecoder().decode(Set<String>.self, from: data)) ?? []
    }

    private func persistDisconnected(_ ids: Set<String>) {
        defaults.set(try? JSONEncoder().encode(ids), forKey: Self.disconnectedAccountsKey)
    }

    private func persistAccounts() {
        guard let data = try? JSONEncoder().encode(accounts) else { return }
        defaults.set(data, forKey: Self.accountsKey)
        defaults.set(UUID().uuidString, forKey: Self.googleSelectionRevisionKey)
    }

    private static func loadAccounts(defaults: UserDefaults = .standard) -> [ConnectedGoogleAccount] {
        guard let data = defaults.data(forKey: accountsKey),
              let accounts = try? JSONDecoder().decode([ConnectedGoogleAccount].self, from: data)
        else { return [] }
        return accounts
    }
}

private extension PlanBlock {
    func withExternalEventKey(_ key: String) -> PlanBlock {
        externalEventKey = key
        return self
    }
}

/// Fallback for platforms without Security — satisfies the seam but stores
/// nothing, so connect always reports failure rather than pretending.
private struct UnconfiguredCredentialStore: GoogleCredentialStore {
    func load(accountID _: String) async throws -> GoogleCredentials? { nil }
    func save(_: GoogleCredentials, accountID _: String) async throws {
        throw GoogleCalendarError.keychain(status: 0)
    }
    func delete(accountID _: String) async throws {}
}

/// The real browser flow. Mirrors the Hub sign-in pattern: ephemeral-cookie
/// off so the Google account chooser is available, presentation anchor from
/// the front window.
private final class ASWebAuthSessionRunner: NSObject,
    GoogleAuthSessionRunner,
    ASWebAuthenticationPresentationContextProviding,
    @unchecked Sendable
{
    private var session: ASWebAuthenticationSession?

    func authenticate(url: URL, callbackScheme: String) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            // The completion handler may run on Safari's XPC executor — keep
            // it nonisolated; resuming the continuation is thread-safe.
            let completion: ASWebAuthenticationSession.CompletionHandler = { callbackURL, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let callbackURL {
                    continuation.resume(returning: callbackURL)
                } else {
                    continuation.resume(throwing: GoogleCalendarError.invalidResponse)
                }
            }
            let session = ASWebAuthenticationSession(
                url: url,
                callbackURLScheme: callbackScheme,
                completionHandler: completion
            )
            session.presentationContextProvider = self
            session.prefersEphemeralWebBrowserSession = false
            self.session = session
            guard session.start() else {
                self.session = nil
                continuation.resume(throwing: GoogleCalendarError.invalidResponse)
                return
            }
        }
    }

    func presentationAnchor(for _: ASWebAuthenticationSession) -> ASPresentationAnchor {
        #if os(iOS)
        return UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow) ?? ASPresentationAnchor()
        #elseif os(macOS)
        return NSApplication.shared.keyWindow ?? NSWindow()
        #endif
    }
}
#endif
