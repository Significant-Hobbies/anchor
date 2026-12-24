import Foundation
import SwiftData
import Testing

@testable import AnchorCore
@testable import AnchorUI

@MainActor
@Suite("Calendar sync coordinator")
struct CalendarCoordinatorTests {
    @Test func removingAnImportedOccurrenceHidesItsMirrorAndPreservesHistory() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "schedule.store")
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let event = GoogleCalendarEvent(accountID: AppleCalendarStore.account, calendarID: "team", eventID: "1",
            title: "Standup", start: start, end: start.addingTimeInterval(1800))
        var google = event
        google.accountID = "google"
        google.eventID = "2"
        var later = event
        later.start.addTimeInterval(86400)
        later.end.addTimeInterval(86400)
        later.eventID = "3"
        let events = [event, google, later]
        let id = UUID()
        do {
            let container = try AnchorStore.makeContainer(kind: .localOnly, url: url)
            let edited = PlanBlock(id: id, title: "Moved standup", plannedStart: start.addingTimeInterval(600), plannedSeconds: 600)
            edited.actualStartedAt = start
            edited.actualEndedAt = event.end
            container.mainContext.insert(edited)
            try container.mainContext.save()
            let keys = CalendarBlockVisibility.removalKeys(for: edited, preview: false, mappedKey: event.linkKey,
                events: events, plans: [edited])
            #expect(keys == [CalendarBlockVisibility.marker(id), event.linkKey, google.linkKey])
            try CalendarBlockVisibility.remember(keys, in: container)
            try CalendarBlockVisibility.remember(keys, in: container)
        }
        let reopened = try AnchorStore.makeContainer(kind: .localOnly, url: url)
        let markers = try reopened.mainContext.fetch(FetchDescriptor<RemovedCalendarOccurrence>())
        #expect(markers.count == 3)
        let removed = Set(markers.map(\.eventKey))
        let plans = try reopened.mainContext.fetch(FetchDescriptor<PlanBlock>())
        #expect(plans.first?.actualStartedAt == start && plans.first?.actualEndedAt == event.end)
        #expect(CalendarBlockVisibility.filter(plans, accounts: [], disconnected: [], removed: removed).isEmpty)
        let visible = CalendarBlockVisibility.previews(events, excluding: removed)
        #expect(visible.map(\.externalEventKey) == [later.linkKey])
    }

    @Test func removingAPreviewUsesOccurrenceIdentityRatherThanTransientUUID() throws {
        let start = Date()
        let event = GoogleCalendarEvent(accountID: AppleCalendarStore.account, calendarID: "home", eventID: "1",
            title: "Review", start: start, end: start.addingTimeInterval(1800))
        var other = event
        other.eventID = "another"
        let block = try #require(CalendarBlockVisibility.previews([event], excluding: []).first)
        let keys = CalendarBlockVisibility.removalKeys(for: block, preview: true, mappedKey: nil,
                                                       events: [event, other], plans: [])
        #expect(keys == [event.linkKey])
        #expect(CalendarBlockVisibility.previews([event, other], excluding: keys).map(\.externalEventKey) == [other.linkKey])
    }

    @Test func editingAPreviewCreatesOnePlanAndKeepsSourceIdentifiersPrivate() throws {
        let container = try AnchorStore.makeContainer(kind: .inMemory)
        let context = container.mainContext
        let start = Calendar.current.startOfDay(for: Date())
        let event = GoogleCalendarEvent(accountID: "apple-eventkit", calendarID: "home", eventID: "provider-only-id",
            title: "Meeting", start: start, end: start.addingTimeInterval(1800))
        let block = try #require(CalendarBlockVisibility.previews([event], excluding: []).first)
        var draft = PlanDraft(block: block, expectedVersion: nil)
        draft.previewKeys = [event.linkKey]
        draft.title = "Planning"
        draft.start = start.addingTimeInterval(600)
        #expect(draft.arguments == nil)
        try draft.savePreview(in: container)
        #expect(throws: CocoaError.self) { try draft.savePreview(in: container) }
        let plans = try context.fetch(FetchDescriptor<PlanBlock>())
        #expect(plans.count == 1 && plans.first?.title == "Planning" && plans.first?.plannedStart == draft.start)
        #expect(plans.first?.externalEventKey == nil && event.title == "Meeting")
        let keys = Set(try context.fetch(FetchDescriptor<RemovedCalendarOccurrence>()).map(\.eventKey))
        #expect(CalendarBlockVisibility.previews([event], excluding: keys).isEmpty)
        #expect(CalendarBlockVisibility.previews([event], excluding: [CalendarBlockVisibility.editedKey(event.linkKey)]).isEmpty)
        var linked = PlanDraft(block: block, expectedVersion: "original")
        linked.calendarOverride = true
        linked.sourceKeys = [event.linkKey]
        let args = try #require(linked.arguments)
        #expect(args["calendarOverride"] as? Bool == true && args["expectedVersion"] as? String == "original")
        #expect(args["id"] as? String == block.id.uuidString.lowercased())
        let wire = try JSONSerialization.data(withJSONObject: args)
        #expect(!String(decoding: wire, as: UTF8.self).contains("provider-only-id"))
    }

    @Test func nextIncludesOnlyVisibleUnrepresentedPreviews() {
        let now = Calendar.current.startOfDay(for: Date())
        let meeting = GoogleCalendarEvent(accountID: "apple-eventkit", calendarID: "a", eventID: "1",
            title: "Standup", start: now.addingTimeInterval(3600), end: now.addingTimeInterval(5400))
        let later = PlanBlock(title: "Lunch", plannedStart: now.addingTimeInterval(7200), plannedSeconds: 1800)
        let previews = CalendarBlockVisibility.previews([meeting], excluding: [])
        let all = [later] + CalendarBlockVisibility.additional(previews, alongside: [later], imported: [])
        #expect(ScheduledFocusResolver().nextAppointment(from: all.map { $0.snapshot() }, recorded: [], now: now)?.title == "Standup")
        #expect(CalendarBlockVisibility.previews([meeting], excluding: [meeting.linkKey]).isEmpty)
        let imported = PlanBlock(title: "Standup", plannedStart: meeting.start, plannedSeconds: 600)
        #expect(CalendarBlockVisibility.additional(previews, alongside: [imported], imported: [imported.id]).isEmpty)
    }

    @Test func repeatedPreviewsAreOneSlotWithoutMergingDifferentMeetings() {
        let start = Date()
        let apple = GoogleCalendarEvent(accountID: "apple-eventkit", calendarID: "a", eventID: "1",
            title: "Games & TV", start: start, end: start.addingTimeInterval(400_000))
        var google = apple
        google.accountID = "google"
        google.title = " games & TV "
        var other = apple
        other.title = "Other"
        var later = google
        later.start.addTimeInterval(60)
        #expect(CalendarSyncCoordinator.uniquePreviews([apple, google, other, later]) == [apple, other, later])
    }

    @Test func nativeScheduleMoveRetainsReminderAndRecordsDrift() throws {
        let container = try AnchorStore.makeContainer(kind: .inMemory)
        let context = container.mainContext
        let start = Date()
        let block = PlanBlock(title: "Walk", plannedStart: start, plannedSeconds: 900)
        block.reminderExternalIdentifier = "local-only"
        context.insert(block)
        try context.save()
        let moved = start.addingTimeInterval(600)
        #expect(AnchorHostedNativeWorkspace.persistScheduleMove(block, start: moved, seconds: 1200, context: context))
        let fresh = ModelContext(container)
        let saved = try #require(fresh.fetch(FetchDescriptor<PlanBlock>()).first)
        #expect(saved.reminderExternalIdentifier == "local-only")
        #expect(saved.plannedStart == moved)
        #expect(saved.plannedSeconds == 1200)
        #expect(try fresh.fetch(FetchDescriptor<DivergenceEvent>()).map(\.blockID) == [block.id])
        block.externalEventKey = "calendar"
        try context.save()
        #expect(!AnchorHostedNativeWorkspace.persistScheduleMove(block, start: start, seconds: 600, context: context))
        #expect(block.plannedStart == moved)
    }

    private let clientID = "test.apps.googleusercontent.com"

    private func makeCoordinator(
        defaults: UserDefaults,
        http: StubGoogleHTTP = StubGoogleHTTP(),
        store: FixtureCalendarStore = FixtureCalendarStore(),
        credentials: InMemoryCredentialStore = InMemoryCredentialStore(),
        runner: FakeAuthRunner = FakeAuthRunner(),
        clientID: String? = nil,
        hostedWorkspace: AnchorHostedNativeWorkspace? = nil
    ) -> CalendarSyncCoordinator {
        CalendarSyncCoordinator(
            authRunner: runner,
            tokenClient: GoogleTokenClient(http: http),
            calendarStore: store,
            credentialStore: credentials,
            defaults: defaults,
            clientID: clientID ?? self.clientID, hostedWorkspace: hostedWorkspace
        )
    }

    private func freshDefaults() -> UserDefaults {
        UserDefaults(suiteName: "calendar-tests-\(UUID().uuidString)")!
    }

    private func seedAccount(
        _ account: ConnectedGoogleAccount,
        credentials: GoogleCredentials? = nil,
        into defaults: UserDefaults,
        store: InMemoryCredentialStore
    ) async throws {
        defaults.set(try JSONEncoder().encode([account]), forKey: CalendarSyncCoordinator.accountsKey)
        if let credentials {
            try await store.save(credentials, accountID: account.id)
        }
    }

    private struct AppleFixture: AppleCalendarReading {
        var allowed = true
        var events: [GoogleCalendarEvent] = []
        var available = true
        var beforeRead: (@Sendable () async -> Void)? = nil
        var identityComplete = true
        func authorize() async throws -> Bool {
            guard available else { throw AppleCalendarError.unavailable }
            return allowed
        }
        func read(selection: Set<String>, window: DateInterval) async throws -> AppleCalendarBatch {
            await beforeRead?()
            guard allowed else { throw AppleCalendarError.denied }
            let ids = available ? selection : []
            return AppleCalendarBatch(choices: [.init(id: "home", title: "Home", source: "iCloud")],
                                      fetched: ids, events: events.filter { ids.contains($0.calendarID) }, identityComplete: identityComplete)
        }
    }

    @Test("Hosted Calendar fetch remains a local preview without a verified publisher and never writes planner rows")
    func hostedCalendarPreviewOnly() async throws {
        let container = try AnchorStore.makeContainer(kind: .inMemory)
        let context = container.mainContext
        let coordinator = makeCoordinator(defaults: freshDefaults(), clientID: "", hostedWorkspace: AnchorHostedNativeWorkspace())
        coordinator.selectAppleCalendars(["home"])
        let start = Date.now
        let event = GoogleCalendarEvent(accountID: AppleCalendarStore.account, calendarID: "home", eventID: "synthetic-provider-id",
                                        title: "Synthetic event", start: start, end: start.addingTimeInterval(600))
        coordinator.appleStore = AppleFixture(events: [event])
        _ = await coordinator.syncApple(context: context)
        #expect(coordinator.preview(day: start) == [event])
        #expect(try context.fetchCount(FetchDescriptor<PlanBlock>()) == 0)
        coordinator.selectAppleCalendars([])
        #expect(coordinator.preview(day: start).isEmpty)
        #expect(try context.fetchCount(FetchDescriptor<PlanBlock>()) == 0)
    }

    @Test("Connecting a hosted Google account requires explicit calendar selection")
    func hostedGoogleRequiresSelection() async throws {
        let http = StubGoogleHTTP()
        let payload = "eyJzdWIiOiIxMDgiLCJlbWFpbCI6Im1lQGdtYWlsLmNvbSIsIm5hbWUiOiJNZSJ9"
        http.body = """
        {"access_token":"ya29.a","refresh_token":"1//r","expires_in":3600,"id_token":"h.\(payload).s"}
        """
        let coordinator = makeCoordinator(defaults: freshDefaults(), http: http, hostedWorkspace: AnchorHostedNativeWorkspace())
        #expect(await coordinator.connect())
        #expect(coordinator.accounts.count == 1)
        #expect(coordinator.accounts.first?.selectedCalendarIDs.isEmpty == true)
    }

    @Test("Hosted Google deselect and reselect cannot revive an earlier provider fetch")
    func hostedGoogleSelectionABA() async throws {
        let container = try AnchorStore.makeContainer(kind: .inMemory)
        let context = container.mainContext
        let defaults = freshDefaults(), credentials = InMemoryCredentialStore(), source = FixtureCalendarStore()
        try await seedAccount(.init(id: "108", email: "", displayName: "Fixture", selectedCalendarIDs: ["primary"]),
            credentials: .init(accessToken: "synthetic", refreshToken: "synthetic", expiresAt: .now.addingTimeInterval(3600)),
            into: defaults, store: credentials)
        let now = Date.now, window = DateInterval(start: now.addingTimeInterval(-60), duration: 7200)
        source.eventsByKey["primary"] = [.init(accountID: "108", calendarID: "primary", eventID: "synthetic", title: "Old fetch", start: now, end: now.addingTimeInterval(600))]
        let gate = CalendarRequestGate();source.beforeEvents = { await gate.enter($0) }
        let coordinator = makeCoordinator(defaults: defaults, store: source, credentials: credentials, hostedWorkspace: AnchorHostedNativeWorkspace())
        let fetch = Task { await coordinator.sync(context: context, window: window) }
        await gate.waitForFirstRequest()
        coordinator.setCalendarSelected(accountID: "108", calendarID: "primary", selected: false)
        coordinator.setCalendarSelected(accountID: "108", calendarID: "primary", selected: true)
        await gate.release()
        _ = await fetch.value
        #expect(coordinator.previews.isEmpty)
        #expect(try context.fetchCount(FetchDescriptor<PlanBlock>()) == 0)
    }

    @Test("A backgrounded two-provider refresh cannot repopulate private previews after foreground recovery")
    func hostedBackgroundInvalidatesBothProviders() async throws {
        let container = try AnchorStore.makeContainer(kind: .inMemory)
        let context = container.mainContext
        let defaults = freshDefaults(), credentials = InMemoryCredentialStore(), source = FixtureCalendarStore()
        try await seedAccount(.init(id: "108", email: "", displayName: "Fixture", selectedCalendarIDs: ["primary"]),
            credentials: .init(accessToken: "synthetic", refreshToken: "synthetic", expiresAt: .now.addingTimeInterval(3600)),
            into: defaults, store: credentials)
        let now = Date.now, window = DateInterval(start: now.addingTimeInterval(-60), duration: 7200)
        source.eventsByKey["primary"] = [.init(accountID: "108", calendarID: "primary", eventID: "synthetic", title: "Google fixture", start: now, end: now.addingTimeInterval(600))]
        let coordinator = makeCoordinator(defaults: defaults, store: source, credentials: credentials, hostedWorkspace: AnchorHostedNativeWorkspace())
        coordinator.selectAppleCalendars(["home"])
        let gate = CalendarRequestGate()
        coordinator.appleStore = AppleFixture(events: [.init(accountID: AppleCalendarStore.account, calendarID: "home", eventID: "synthetic", title: "Apple fixture", start: now, end: now.addingTimeInterval(600))], beforeRead: { await gate.enter(window) })
        let fetch = Task { await coordinator.sync(context: context, window: window) }
        await gate.waitForFirstRequest()
        coordinator.clearHostedPreview()
        coordinator.resumeHostedPreview()
        await gate.release()
        _ = await fetch.value
        #expect(coordinator.previews.isEmpty)
        #expect(try context.fetchCount(FetchDescriptor<PlanBlock>()) == 0)
    }

    @Test("Two hosted calendar windows preserve newer deselection and clear stale previews")
    func hostedMultiWindowSelection() async throws {
        let container = try AnchorStore.makeContainer(kind: .inMemory)
        let defaults = freshDefaults(), workspace = AnchorHostedNativeWorkspace()
        let context = container.mainContext
        let credentials = InMemoryCredentialStore()
        try await seedAccount(.init(id: "108", email: "", displayName: "Fixture", selectedCalendarIDs: ["primary", "team"]),
            into: defaults, store: credentials)
        let first = makeCoordinator(defaults: defaults, hostedWorkspace: workspace)
        first.selectAppleCalendars(["home"])
        let second = makeCoordinator(defaults: defaults, hostedWorkspace: workspace)
        let now = Date.now
        first.appleStore = AppleFixture(events: [.init(accountID: AppleCalendarStore.account, calendarID: "home", eventID: "synthetic", title: "Private preview", start: now, end: now.addingTimeInterval(600))])
        _ = await first.syncApple(context: context, publish: false)
        #expect(first.preview(day: now).count == 1)
        second.setAppleCalendarSelected("home", selected: false)
        first.setAppleCalendarSelected("other", selected: true)
        #expect(first.appleSelection == ["other"])
        #expect(first.preview(day: now).isEmpty)
        first.refreshHostedSelections()
        #expect(first.previews.isEmpty)
        second.setCalendarSelected(accountID: "108", calendarID: "primary", selected: false)
        first.setCalendarSelected(accountID: "108", calendarID: "other", selected: true)
        #expect(Set(first.accounts.first?.selectedCalendarIDs ?? []) == ["team", "other"])
    }

    @Test("Rolling local preview refresh retains a different displayed calendar day")
    func hostedPreviewWindows() async throws {
        let container = try AnchorStore.makeContainer(kind: .inMemory)
        let context = container.mainContext
        let coordinator = makeCoordinator(defaults: freshDefaults(), clientID: "", hostedWorkspace: AnchorHostedNativeWorkspace())
        coordinator.selectAppleCalendars(["home"])
        let calendar = Calendar.current, today = calendar.startOfDay(for: .now)
        let future = try #require(calendar.date(byAdding: .day, value: 30, to: today))
        let day = try #require(calendar.dateInterval(of: .day, for: future))
        let later = GoogleCalendarEvent(accountID: AppleCalendarStore.account, calendarID: "home", eventID: "later",
            title: "Distant fixture", start: future.addingTimeInterval(3600), end: future.addingTimeInterval(4200))
        coordinator.appleStore = AppleFixture(events: [later])
        _ = await coordinator.syncApple(context: context, window: day, publish: false)
        coordinator.appleStore = AppleFixture(events: [])
        _ = await coordinator.syncApple(context: context, window: CalendarSyncPolicy.syncWindow(now: today), publish: false)
        #expect(coordinator.preview(day: future) == [later])
        coordinator.appleStore = AppleFixture(events: [], identityComplete: false)
        #expect(await coordinator.syncApple(context: context, window: day, publish: false) != nil)
        #expect(coordinator.preview(day: future) == [later])
        coordinator.appleStore = AppleFixture(events: [])
        _ = await coordinator.syncApple(context: context, window: day, publish: false)
        #expect(coordinator.preview(day: future).isEmpty)
        #expect(try context.fetchCount(FetchDescriptor<PlanBlock>()) == 0)
    }

    @Test("Schedule refresh reports Apple failures and clears them on a successful retry")
    func scheduleRefreshFeedback() async throws {
        let container = try AnchorStore.makeContainer(kind: .inMemory)
        let coordinator = makeCoordinator(defaults: freshDefaults(), clientID: "")
        let window = CalendarSyncPolicy.syncWindow(now: .now)
        coordinator.selectAppleCalendars(["home"])
        coordinator.appleStore = AppleFixture(allowed: false)
        let denied = await coordinator.sync(context: container.mainContext, window: window)
        #expect(denied?.contains("Allow") == true)
        coordinator.appleStore = AppleFixture(available: false)
        let missing = await coordinator.sync(context: container.mainContext, window: window)
        #expect(missing?.contains("unavailable") == true)
        coordinator.appleStore = AppleFixture()
        #expect(await coordinator.sync(context: container.mainContext, window: window) == nil)
    }

    @Test("Schedule never reports full success if a connected Google calendar cannot sync")
    func scheduleUnavailableGoogle() async throws {
        let container = try AnchorStore.makeContainer(kind: .inMemory)
        let defaults = freshDefaults()
        let account = ConnectedGoogleAccount(id: "work", email: "", displayName: "Work", selectedCalendarIDs: ["primary"])
        try await seedAccount(account, into: defaults, store: InMemoryCredentialStore())
        let coordinator = makeCoordinator(defaults: defaults, clientID: "")
        coordinator.selectAppleCalendars(["home"])
        coordinator.appleStore = AppleFixture()
        let issue = await coordinator.sync(context: container.mainContext, window: CalendarSyncPolicy.syncWindow(now: .now))
        #expect(issue?.contains("Google Calendar") == true)
    }

    @Test("Apple access and selection are opt-in even with no Google client")
    func appleOptIn() async throws {
        let container = try AnchorStore.makeContainer(kind: .inMemory)
        let context = ModelContext(container)
        let defaults = freshDefaults()
        let coordinator = makeCoordinator(defaults: defaults, clientID: "")
        coordinator.appleStore = AppleFixture(available: false)
        await coordinator.connectApple(context: context)
        #expect(coordinator.appleStatus?.contains("unavailable") == true)
        coordinator.appleStore = AppleFixture(allowed: false)
        await coordinator.connectApple(context: context)
        #expect(coordinator.appleSelection == nil)
        #expect(coordinator.appleStatus?.contains("Allow") == true)
        coordinator.appleStore = AppleFixture()
        await coordinator.connectApple(context: context)
        #expect(coordinator.appleChoices.map(\.id) == ["home"])
        #expect(coordinator.appleSelection == [])
        coordinator.selectAppleCalendars(["home"])
        let restored = makeCoordinator(defaults: defaults)
        #expect(restored.appleSelection == ["home"])
        #expect(restored.availableSelection == nil)
        coordinator.selectAppleCalendars(["home", "offline"])
        #expect(coordinator.availableSelection == ["home"])
        coordinator.appleStore = AppleFixture(allowed: false)
        await coordinator.syncApple(context: context)
        #expect(coordinator.availableSelection == nil)
        #expect(coordinator.appleSelection == ["home", "offline"])
        #expect(try context.fetchCount(FetchDescriptor<PlanBlock>()) == 0)
    }

    @Test("Apple reimport, recurrence, failed access, unavailability and cancellations")
    func appleRefresh() async throws {
        let container = try AnchorStore.makeContainer(kind: .inMemory)
        let context = ModelContext(container)
        let coordinator = makeCoordinator(defaults: freshDefaults(), clientID: "")
        coordinator.selectAppleCalendars(["home"])
        let start = Date()
        func event(_ offset: Double) -> GoogleCalendarEvent {
            let date = start.addingTimeInterval(offset)
            return GoogleCalendarEvent(accountID: AppleCalendarStore.account, calendarID: "home",
                eventID: AppleCalendarStore.occurrenceID("series", original: date),
                title: "Standup", start: date, end: date.addingTimeInterval(900))
        }
        var allDay = event(30)
        allDay.isAllDay = true
        var first = event(0)
        let next = event(86400)
        coordinator.appleStore = AppleFixture(events: [first, next, allDay])
        await coordinator.sync(context: context, blocks: [])
        let records = FetchDescriptor<PlanBlock>(sortBy: [SortDescriptor(\.plannedStart)])
        let imported = try context.fetch(records)
        #expect(imported.count == 2)
        let original = try #require(imported.first)
        let edited = try #require(imported.last)
        edited.isTemplateOverride = true
        edited.title = "Keep me"
        try context.save()
        first.title = "Renamed"
        coordinator.appleStore = AppleFixture(events: [first, next])
        await coordinator.syncApple(context: context)
        #expect(try context.fetch(records).map(\.id) == imported.map(\.id))
        #expect(original.title == "Renamed")
        coordinator.appleStore = AppleFixture(allowed: false)
        await coordinator.syncApple(context: context)
        coordinator.appleStore = AppleFixture(available: false)
        await coordinator.syncApple(context: context)
        #expect(try context.fetchCount(records) == 2)
        coordinator.appleStore = AppleFixture()
        await coordinator.syncApple(context: context)
        #expect(try context.fetch(records).map(\.title) == ["Keep me"])
    }

    @Test("Apple mirrors do not double Google events, alerts or reminders")
    func appleOverlap() {
        let start = Date()
        func entry(_ account: String, _ id: String) -> PlanBlock {
            let block = PlanBlock(title: "Review", plannedStart: start, plannedSeconds: 900,
                                  kind: .commitment, flexibility: .fixed)
            block.externalEventKey = "\(account)\u{1F}home\u{1F}\(id)"
            return block
        }
        let apple = entry(AppleCalendarStore.account, "apple")
        let google = entry("108", "direct")
        let other = entry("108", "second")
        func visible(_ entries: [PlanBlock], _ selected: Set<String> = ["home"]) -> [UUID] {
            CalendarBlockVisibility.filter(entries, accounts: [], disconnected: [],
                                           appleSelection: selected, removed: []).map(\.id)
        }
        #expect(visible([apple, google]) == [google.id])
        #expect(visible([apple, google, other]) == [google.id, other.id])
        #expect(visible([apple], []) == [])
        apple.state = .completed
        #expect(visible([apple, google], []) == [apple.id])
        google.plannedSeconds = 1800
        #expect(visible([apple, google]).count == 2)
    }

    @Test("Removing a displayed pair suppresses both provider links but not a claimed mirror")
    func removeMirrors() throws {
        let container = try AnchorStore.makeContainer(kind: .inMemory)
        let context = ModelContext(container)
        let start = Date()
        func insert(_ account: String) -> PlanBlock {
            let block = PlanBlock(title: "Walk", plannedStart: start, plannedSeconds: 900,
                                  kind: .commitment, flexibility: .fixed)
            block.externalEventKey = "\(account)\u{1F}home\u{1F}event"
            context.insert(block)
            return block
        }
        let apple = insert(AppleCalendarStore.account)
        let google = insert("108")
        try context.save()
        let key = try #require(google.externalEventKey)
        let defaults = freshDefaults()
        google.isTemplateOverride = true
        try context.save()
        let request = try #require(CalendarEventRemoval(google, context: context, defaults: defaults))
        let mirrorKey = try #require(request.mirrorKey)
        #expect(mirrorKey == apple.externalEventKey)
        defaults.set(try JSONEncoder().encode([String]()), forKey: CalendarSyncCoordinator.appleSelectionKey)
        #expect(CalendarEventRemoval(google, context: context, defaults: defaults)?.mirrorKey == nil)
        let planner = DayPlanService(context: context)
        apple.isTemplateOverride = true
        try context.save()
        #expect(throws: CocoaError.self) { try planner.removeImportedEvent(key: key, mirrorKey: mirrorKey) }
        #expect(try ModelContext(container).fetchCount(FetchDescriptor<PlanBlock>()) == 2)
        apple.isTemplateOverride = false
        try context.save()
        try planner.removeImportedEvent(key: key, mirrorKey: mirrorKey)
        let check = ModelContext(container)
        #expect(try check.fetchCount(FetchDescriptor<PlanBlock>()) == 0)
        let markers = try check.fetch(FetchDescriptor<RemovedCalendarOccurrence>())
        #expect(Set(markers.map(\.eventKey)) == [key, mirrorKey])
    }

    @Test("Connect stores the account, its credentials, and defaults to the primary calendar")
    func connectPersistsAccount() async throws {
        let defaults = freshDefaults()
        let http = StubGoogleHTTP()
        let payload = "eyJzdWIiOiIxMDgiLCJlbWFpbCI6Im1lQGV4YW1wbGUuY29tIiwibmFtZSI6Ik1lIn0"
        http.body = """
        {"access_token":"ya29.a","refresh_token":"1//r","expires_in":3600,"id_token":"h.\(payload).s"}
        """
        let credentials = InMemoryCredentialStore()
        let coordinator = makeCoordinator(defaults: defaults, http: http, credentials: credentials)

        await coordinator.connect()

        let account = try #require(coordinator.accounts.first)
        #expect(account.id == "108")
        #expect(account.email == "me@example.com")
        #expect(account.selectedCalendarIDs == ["primary"])
        #expect(coordinator.availableCalendars["108"]?.count == 2)
        let saved = try await credentials.load(accountID: "108")
        #expect(saved?.refreshToken == "1//r")
    }

    @Test("Adding a work account keeps the personal account and selects the new primary calendar")
    func connectSecondAccount() async throws {
        let defaults = freshDefaults()
        let credentials = InMemoryCredentialStore()
        let personal = ConnectedGoogleAccount(id: "personal", email: "me@example.com", displayName: "Personal", selectedCalendarIDs: ["team"])
        try await seedAccount(personal, into: defaults, store: credentials)
        let http = StubGoogleHTTP()
        http.body = #"{"access_token":"new-session","refresh_token":"new-refresh","expires_in":3600}"#
        let coordinator = makeCoordinator(defaults: defaults, http: http, credentials: credentials)

        await coordinator.connect()

        #expect(coordinator.connectionIssue == nil)
        #expect(coordinator.accounts.first == personal)
        #expect(coordinator.accounts.map(\.id) == ["personal", "108"])
        #expect(coordinator.accounts.last?.selectedCalendarIDs == ["primary"])
        let reopened = makeCoordinator(defaults: defaults, credentials: credentials)
        #expect(reopened.accounts == coordinator.accounts)
    }

    @Test("Account-specific reconnect refuses a different Google identity")
    func reconnectChecksSelectedIdentity() async throws {
        let defaults = freshDefaults()
        let credentials = InMemoryCredentialStore()
        let target = ConnectedGoogleAccount(id: "work", email: "user@example.com", displayName: "Work", selectedCalendarIDs: ["team"])
        try await seedAccount(target, into: defaults, store: credentials)
        let http = StubGoogleHTTP()
        http.body = #"{"access_token":"new","refresh_token":"refresh","expires_in":3600}"#
        let coordinator = makeCoordinator(defaults: defaults, http: http, credentials: credentials)
        await coordinator.connect(reconnecting: target)
        #expect(coordinator.connectionIssue?.contains(target.email) == true)
        #expect(coordinator.accounts == [target])
        #expect(try await credentials.load(accountID: "108") == nil)
    }

    @Test("A failed calendar list preserves selections, credentials, and the sign-in error during background sync")
    func calendarListFailurePreservesReconnect() async throws {
        let defaults = freshDefaults()
        let credentials = InMemoryCredentialStore()
        let saved = GoogleCredentials(accessToken: "saved", refreshToken: "saved-refresh", expiresAt: .distantFuture)
        let account = ConnectedGoogleAccount(id: "108", email: "me@example.com", displayName: "Me", selectedCalendarIDs: ["team"])
        try await seedAccount(account, credentials: saved, into: defaults, store: credentials)
        let source = FixtureCalendarStore()
        source.listCalendars = { _ in throw GoogleCalendarError.api(status: 403, message: "private-provider-detail") }
        let http = StubGoogleHTTP()
        http.body = #"{"access_token":"new-session","refresh_token":"new-refresh","expires_in":3600}"#
        let coordinator = makeCoordinator(defaults: defaults, http: http, store: source, credentials: credentials)

        await coordinator.connect()

        let issue = try #require(coordinator.connectionIssue)
        #expect(issue.contains("load calendars") && !issue.contains("private-provider-detail"))
        #expect(coordinator.accounts == [account])
        #expect(try await credentials.load(accountID: "108") == saved)
        let container = try AnchorStore.makeContainer(kind: .inMemory)
        await coordinator.sync(context: ModelContext(container), blocks: [])
        #expect(coordinator.connectionIssue == issue)
    }

    @Test("An old calendar list refresh cannot overwrite the newer connection or clear calendar selections")
    func staleRefreshAfterReconnect() async throws {
        let defaults = freshDefaults()
        let credentials = InMemoryCredentialStore()
        let account = ConnectedGoogleAccount(id: "108", email: "me@example.com", displayName: "Me", selectedCalendarIDs: ["team"])
        try await seedAccount(account, credentials: GoogleCredentials(accessToken: "old", refreshToken: "r", expiresAt: .distantFuture),
                              into: defaults, store: credentials)
        let gate = CalendarRequestGate()
        let source = FixtureCalendarStore()
        source.listCalendars = { token in
            if token == "old" {
                await gate.pauseFirstRequest()
                return [GoogleCalendarInfo(id: "old", title: "Outdated", isPrimary: false)]
            }
            return [GoogleCalendarInfo(id: "team", title: "Current", isPrimary: true)]
        }
        let http = StubGoogleHTTP()
        http.body = #"{"access_token":"new","refresh_token":"new-refresh","expires_in":3600}"#
        let coordinator = makeCoordinator(defaults: defaults, http: http, store: source, credentials: credentials)
        let oldRefresh = Task { await coordinator.refreshCalendars(accountID: "108") }
        await gate.waitForFirstRequest()
        await coordinator.connect()
        await gate.release()
        await oldRefresh.value

        #expect(coordinator.availableCalendars["108"]?.map(\.id) == ["team"])
        #expect(coordinator.accounts.first?.selectedCalendarIDs == ["team"])
        #expect(coordinator.connectionIssue == nil)
    }

    @Test("Sync imports events as fixed commitment blocks linked to the event")
    func syncCreatesBlocks() async throws {
        let container = try AnchorStore.makeContainer(kind: .inMemory)
        let context = ModelContext(container)
        let defaults = freshDefaults()
        let credentials = InMemoryCredentialStore()
        let store = FixtureCalendarStore()
        store.eventsByKey["primary"] = [
            GoogleCalendarEvent(
                accountID: "108", calendarID: "primary", eventID: "evt-9",
                title: "Design review",
                start: Date().addingTimeInterval(3_600),
                end: Date().addingTimeInterval(5_400)
            )
        ]
        try await seedAccount(
            ConnectedGoogleAccount(id: "108", email: "me@example.com", displayName: "Me", selectedCalendarIDs: ["primary"]),
            credentials: GoogleCredentials(
                accessToken: "ya29.a",
                refreshToken: "1//r",
                expiresAt: Date().addingTimeInterval(3_600)
            ),
            into: defaults,
            store: credentials
        )
        let coordinator = makeCoordinator(defaults: defaults, store: store, credentials: credentials)

        await coordinator.sync(context: context, blocks: [])

        let blocks = try context.fetch(FetchDescriptor<PlanBlock>())
        let block = try #require(blocks.first)
        #expect(blocks.count == 1)
        #expect(block.title == "Design review")
        #expect(block.kind == .commitment)
        #expect(block.flexibility == .fixed)
        #expect(block.externalEventKey == "108\u{1F}primary\u{1F}evt-9")
        coordinator.setCalendarSelected(accountID: "108", calendarID: "primary", selected: false)
        await coordinator.sync(context: context, blocks: blocks)
        #expect(try context.fetch(FetchDescriptor<PlanBlock>()).map(\.id) == [block.id])
        #expect(block.externalEventKey == "108\u{1F}primary\u{1F}evt-9")
        coordinator.setCalendarSelected(accountID: "108", calendarID: "primary", selected: true)
        await coordinator.sync(context: context, blocks: blocks)
        #expect(try context.fetch(FetchDescriptor<PlanBlock>()).map(\.id) == [block.id])
    }

    @Test("Removal wins over an in-flight fetch and a later import from a reopened store")
    func removeDuringImport() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("Calendar.store")
        let container = try AnchorStore.makeContainer(kind: .localOnly, url: url)
        let context = ModelContext(container)
        let start = Date(timeIntervalSince1970: 2_000_000_000)
        let period = DateInterval(start: start, duration: 7 * 86_400)
        let original = GoogleCalendarEvent(accountID: "108", calendarID: "primary", eventID: "series_20330518",
                                          title: "Planning", start: start, end: start.addingTimeInterval(3600))
        var following = original
        following.eventID = "series_20330519"
        following.start = start.addingTimeInterval(86_400)
        following.end = following.start.addingTimeInterval(3600)
        var otherCalendar = original
        otherCalendar.calendarID = "team"
        let defaults = freshDefaults()
        let credentials = InMemoryCredentialStore()
        try await seedAccount(ConnectedGoogleAccount(id: "108", email: "", displayName: "Me", selectedCalendarIDs: ["primary", "team"]),
                              credentials: GoogleCredentials(accessToken: "a", refreshToken: "r", expiresAt: .distantFuture),
                              into: defaults, store: credentials)
        let source = FixtureCalendarStore()
        source.eventsByKey["primary"] = [original, following]
        source.eventsByKey["team"] = [otherCalendar]
        let coordinator = makeCoordinator(defaults: defaults, store: source, credentials: credentials)
        #expect(await coordinator.sync(context: context, window: period) == nil)
        let blocks = try context.fetch(FetchDescriptor<PlanBlock>())
        let item = try #require(blocks.first { $0.externalEventKey == original.linkKey })
        let next = try #require(blocks.first { $0.externalEventKey == following.linkKey })
        let team = try #require(blocks.first { $0.externalEventKey == otherCalendar.linkKey })
        let duplicate = PlanBlock(title: "Earlier imported copy", plannedStart: start, plannedSeconds: 3600)
        duplicate.externalEventKey = original.linkKey
        let authored = PlanBlock(title: "Local plan", plannedStart: start, plannedSeconds: 3600)
        let session = FocusSession(goal: nil, plannedSeconds: 3600, startedAt: start)
        item.sessionID = session.id
        context.insert(duplicate)
        context.insert(authored)
        context.insert(session)
        try context.save()

        let gate = CalendarRequestGate()
        source.beforeEvents = { window in await gate.enter(window) }
        let fetching = Task { await coordinator.sync(context: context, window: period) }
        await gate.waitForFirstRequest()
        let planner = DayPlanService(context: context)
        try planner.removeImportedEvent(key: original.linkKey)
        try planner.removeImportedEvent(key: original.linkKey)
        await gate.release()
        #expect(await fetching.value == nil)

        let reopened = try AnchorStore.makeContainer(kind: .localOnly, url: url)
        let fresh = ModelContext(reopened)
        // Simulate a stale CloudKit copy arriving after the marker.
        let late = PlanBlock(title: "Late duplicate", plannedStart: start, plannedSeconds: 3600)
        late.externalEventKey = original.linkKey
        fresh.insert(late)
        try fresh.save()
        #expect(await coordinator.sync(context: fresh, window: period) == nil)
        #expect(try Set(fresh.fetch(FetchDescriptor<PlanBlock>()).map(\.id)) == [authored.id, next.id, team.id])
        #expect(try fresh.fetch(FetchDescriptor<FocusSession>()).map(\.id) == [session.id])
        let markers = try fresh.fetch(FetchDescriptor<RemovedCalendarOccurrence>())
        #expect(Set(markers.map(\.eventKey)) == [original.linkKey])
        #expect(Set(markers.flatMap(\.removedBlockIDs)) == [item.id.uuidString, duplicate.id.uuidString, late.id.uuidString])
    }

    @Test("Overlapping selected periods wait, reuse existing links, and preserve other dates")
    func selectedPeriodDuringSync() async throws {
        let container = try AnchorStore.makeContainer(kind: .inMemory)
        let context = ModelContext(container)
        let defaults = freshDefaults()
        let credentials = InMemoryCredentialStore()
        try await seedAccount(
            ConnectedGoogleAccount(id: "108", email: "", displayName: "Me", selectedCalendarIDs: ["primary"]),
            credentials: GoogleCredentials(accessToken: "a", refreshToken: "r", expiresAt: .distantFuture),
            into: defaults, store: credentials
        )

        let start = Date(timeIntervalSince1970: 2_000_000_000)
        let week = DateInterval(start: start, duration: 7 * 86_400)
        let month = DateInterval(start: start, duration: 31 * 86_400)
        let gate = CalendarRequestGate()
        let source = FixtureCalendarStore()
        source.beforeEvents = { window in await gate.enter(window) }
        source.eventsByKey["primary"] = [
            GoogleCalendarEvent(accountID: "108", calendarID: "primary", eventID: "week",
                                title: "Week", start: start, end: start.addingTimeInterval(3600)),
            GoogleCalendarEvent(accountID: "108", calendarID: "primary", eventID: "month",
                                title: "Month", start: week.end, end: week.end.addingTimeInterval(3600)),
        ]
        let other = PlanBlock(title: "Another year", plannedStart: start.addingTimeInterval(-365 * 86_400),
                              plannedSeconds: 3600)
        other.externalEventKey = "108\u{1F}primary\u{1F}elsewhere"
        context.insert(other)
        try context.save()

        let coordinator = makeCoordinator(defaults: defaults, store: source, credentials: credentials)
        let first = Task { await coordinator.sync(context: context, window: week) }
        await gate.waitForFirstRequest()
        Task { await gate.release() }
        let second = await coordinator.sync(context: context, window: month)
        #expect(second == nil)
        #expect(await first.value == nil)
        #expect(await gate.windows == [week, month])
        let blocks = try context.fetch(FetchDescriptor<PlanBlock>())
        #expect(blocks.map(\.title).sorted() == ["Another year", "Month", "Week"])
    }

    @Test("Authentication failure for a selected period surfaces an issue and preserves imported entries")
    func selectedPeriodError() async throws {
        let container = try AnchorStore.makeContainer(kind: .inMemory)
        let context = ModelContext(container)
        let defaults = freshDefaults()
        let credentials = InMemoryCredentialStore()
        try await seedAccount(ConnectedGoogleAccount(id: "108", email: "", displayName: "Me", selectedCalendarIDs: ["primary"]),
                              into: defaults, store: credentials)
        let period = DateInterval(start: Date(timeIntervalSince1970: 2_000_000_000), duration: 7 * 86_400)
        let imported = PlanBlock(title: "Saved", plannedStart: period.start, plannedSeconds: 1800)
        imported.externalEventKey = "108\u{1F}primary\u{1F}old"
        context.insert(imported)
        try context.save()
        let coordinator = makeCoordinator(defaults: defaults, credentials: credentials)
        let issue = await coordinator.sync(context: context, window: period)
        #expect(issue != nil && issue == coordinator.status)
        #expect(issue?.contains("Me — ") == true)
        #expect(issue?.contains("Previously imported entries were kept.") == true)
        #expect(coordinator.lastSyncedAt == nil)
        #expect(try context.fetch(FetchDescriptor<PlanBlock>()).map(\.id) == [imported.id])
    }

    @Test("Disconnect hides unclaimed imports locally, keeps shared links, and drops credentials")
    func disconnectCleansUp() async throws {
        let container = try AnchorStore.makeContainer(kind: .inMemory)
        let context = ModelContext(container)
        let defaults = freshDefaults()
        let credentials = InMemoryCredentialStore()
        let http = StubGoogleHTTP()
        let block = PlanBlock(
            title: "Imported meeting",
            plannedStart: Date().addingTimeInterval(3_600),
            plannedSeconds: 1_800,
            kind: .commitment,
            flexibility: .fixed
        )
        block.externalEventKey = "108\u{1F}primary\u{1F}evt-1"
        context.insert(block)
        try context.save()
        try await seedAccount(
            ConnectedGoogleAccount(id: "108", email: "me@example.com", displayName: "Me", selectedCalendarIDs: ["primary"]),
            credentials: GoogleCredentials(
                accessToken: "ya29.a",
                refreshToken: "1//r",
                expiresAt: Date().addingTimeInterval(3_600)
            ),
            into: defaults,
            store: credentials
        )
        let coordinator = makeCoordinator(defaults: defaults, http: http, credentials: credentials)
        let blocks = try context.fetch(FetchDescriptor<PlanBlock>())

        await coordinator.disconnect(accountID: "108", context: context, blocks: blocks)

        #expect(coordinator.accounts.isEmpty)
        #expect(block.externalEventKey == "108\u{1F}primary\u{1F}evt-1")
        let data = try #require(defaults.data(forKey: CalendarSyncCoordinator.disconnectedAccountsKey))
        let disconnected = try JSONDecoder().decode(Set<String>.self, from: data)
        #expect(disconnected == ["108"])
        #expect(CalendarBlockVisibility.filter(blocks, accounts: [], disconnected: disconnected, removed: []).isEmpty)
        let deselected = ConnectedGoogleAccount(id: "108", email: "", displayName: "", selectedCalendarIDs: [])
        #expect(CalendarBlockVisibility.filter(blocks, accounts: [deselected], disconnected: [], removed: []).isEmpty)
        #expect(CalendarBlockVisibility.filter(blocks, accounts: [], disconnected: [], removed: []).count == 1)
        block.state = .completed
        #expect(CalendarBlockVisibility.filter(blocks, accounts: [], disconnected: disconnected, removed: []).count == 1)
        #expect(CalendarBlockVisibility.filter(blocks, accounts: [], disconnected: [], removed: [block.externalEventKey!]).isEmpty)
        #expect(block.title == "Imported meeting")
        #expect(try await credentials.load(accountID: "108") == nil)
        #expect(http.lastRequest?.url?.absoluteString.contains("revoke") == true)
    }
}

private final class InMemoryCredentialStore: GoogleCredentialStore, @unchecked Sendable {
    var storage: [String: GoogleCredentials] = [:]

    func load(accountID: String) async throws -> GoogleCredentials? { storage[accountID] }
    func save(_ credentials: GoogleCredentials, accountID: String) async throws {
        storage[accountID] = credentials
    }
    func delete(accountID: String) async throws { storage.removeValue(forKey: accountID) }
}

private final class FixtureCalendarStore: GoogleCalendarStoreProtocol, @unchecked Sendable {
    var eventsByKey: [String: [GoogleCalendarEvent]] = [:]
    var beforeEvents: (@Sendable (DateInterval) async -> Void)?
    var listCalendars: (@Sendable (String) async throws -> [GoogleCalendarInfo])?

    func accountIdentity(accessToken _: String) async throws -> GoogleAccountIdentity {
        GoogleAccountIdentity(id: "108", email: "me@example.com", displayName: "Me")
    }

    func calendars(accessToken: String) async throws -> [GoogleCalendarInfo] {
        if let listCalendars { return try await listCalendars(accessToken) }
        return [
            GoogleCalendarInfo(id: "primary", title: "Personal", isPrimary: true),
            GoogleCalendarInfo(id: "team", title: "Team", isPrimary: false),
        ]
    }

    func events(
        accessToken _: String,
        accountID _: String,
        calendarID: String,
        window: DateInterval
    ) async throws -> [GoogleCalendarEvent] {
        await beforeEvents?(window)
        return (eventsByKey[calendarID] ?? []).filter { $0.start < window.end && $0.end > window.start }
    }
}

/// Answers the auth request with a well-formed callback for the same state —
/// the equivalent of the user completing sign-in.
private final class FakeAuthRunner: GoogleAuthSessionRunner, @unchecked Sendable {
    func authenticate(url: URL, callbackScheme: String) async throws -> URL {
        let state = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "state" }?.value ?? ""
        return URL(string: "\(callbackScheme):/oauth2callback?code=fake-code&state=\(state)")!
    }
}

private final class StubGoogleHTTP: GoogleHTTPClient, @unchecked Sendable {
    var statusCode = 200
    var body = "{}"
    var lastRequest: URLRequest?

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lastRequest = request
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: statusCode,
            httpVersion: nil,
            headerFields: nil
        )!
        return (Data(body.utf8), response)
    }
}


private actor CalendarRequestGate {
    private(set) var windows: [DateInterval] = []
    private var didStart = false
    private var firstRequest: CheckedContinuation<Void, Never>?
    private var paused: CheckedContinuation<Void, Never>?

    func enter(_ window: DateInterval) async {
        windows.append(window)
        guard windows.count == 1 else { return }
        await pauseFirstRequest()
    }

    func pauseFirstRequest() async {
        didStart = true
        firstRequest?.resume()
        await withCheckedContinuation { paused = $0 }
    }

    func waitForFirstRequest() async {
        if !didStart { await withCheckedContinuation { firstRequest = $0 } }
    }

    func release() { paused?.resume() }
}
