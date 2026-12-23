#if os(macOS) || os(iOS)
import AnchorCore
import SwiftData
import SwiftUI

public struct CalendarSettings: View {
    @Environment(\.anchorTheme) private var theme
    @Environment(\.modelContext) private var context
    @Query(sort: \PlanBlock.plannedStart) private var planBlocks: [PlanBlock]
    @ObservedObject private var coordinator: CalendarSyncCoordinator

    private let visibleInterval: DateInterval?
    @State private var confirmPublishing = false
    @State private var confirmStopPublishing = false

    public init(coordinator: CalendarSyncCoordinator, inSheet _: Bool = false, visibleInterval: DateInterval? = nil) {
        self.visibleInterval = visibleInterval
        _coordinator = ObservedObject(wrappedValue: coordinator)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: Space.md) {
            if coordinator.isHosted { hostedPublicationSettings; Divider() }
            googleSettings
            Divider()
            appleSettings
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task { await coordinator.refreshPublisher() }
        .confirmationDialog("Publish selected calendar events?", isPresented: $confirmPublishing, titleVisibility: .visible) {
            Button("Publish from this device") { Task { await coordinator.claimPublisher(context: context) } }
        } message: {
            Text("Selected event titles and times become shared Anchor planner blocks and can be read by ChatGPT. Only this device will publish calendar updates. Calendar accounts, event identifiers and credentials stay private.")
        }.confirmationDialog("Stop sharing calendar updates?", isPresented: $confirmStopPublishing, titleVisibility: .visible) {
            Button("Stop publishing", role: .destructive) { Task { await coordinator.releasePublisher() } }
        } message: {
            Text("Existing shared entries are retained. Future provider changes will remain local until you choose a publisher again.")
        }
    }

    private var hostedPublicationSettings: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            Text("Shared calendar").font(AnchorTypography.sectionTitle)
            Text(coordinator.publisher?.isPublisher == true ? "This device publishes selected calendar events to Anchor." : "Selected calendars are available as local previews. Choose a publishing device to share their titles and times.")
                .font(.caption).foregroundStyle(theme.textSecondary)
            Text("A missing event may have moved outside the fetched period. Shared entries are retained until the provider reports cancellation or you remove the entry from Anchor.")
                .font(.caption).foregroundStyle(theme.textSecondary)
            if let message = coordinator.publisherMessage { Text(message).font(.caption).foregroundStyle(theme.caution) }
            if coordinator.publisher?.isPublisher != true {
                Button("Publish from this device") { confirmPublishing = true }
                    .disabled(coordinator.publisher == nil)
            } else {
                Button("Stop publishing", role: .destructive) { confirmStopPublishing = true }
            }
            Button("Refresh calendars") { Task { _ = await coordinator.sync(context: context, window: visibleInterval ?? CalendarSyncPolicy.syncWindow(now: Date())) } }
        }
    }

    private var googleSettings: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            HStack {
                Label("Google Calendar", systemImage: "calendar.badge.plus").font(AnchorTypography.sectionTitle)
                Spacer()
                if coordinator.isConfigured { connectButton }
            }
            if let issue = coordinator.connectionIssue {
                Label(issue, systemImage: "exclamationmark.triangle")
                    .font(.subheadline).foregroundStyle(theme.caution)
            }
            if coordinator.isConfigured {
                ForEach(coordinator.accounts) { account in
                    Card(padding: Space.xs) { accountSection(account) }
                }
                syncStatus
            } else {
                Text("Use Google via Apple Calendar.").foregroundStyle(theme.textSecondary)
            }
        }
    }

    private func calendarRow(_ title: String, detail: String?, selection: Binding<Bool>) -> some View {
        HStack(spacing: Space.sm) {
            Text(title).font(.body.weight(.medium))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if let detail {
                Text(detail).font(.caption).foregroundStyle(theme.textSecondary)
                    .multilineTextAlignment(.trailing)
            }
            Toggle(title, isOn: selection)
                .labelsHidden()
                .toggleStyle(.switch)
                .fixedSize()
                .accessibilityLabel(detail.map { "\(title), \($0)" } ?? title)
        }
        .accessibilityElement(children: .combine)
        .padding(.horizontal, Space.sm)
        #if os(iOS)
        .frame(minHeight: 44)
        #else
        .frame(minHeight: 36)
        #endif
        .padding(.vertical, 2)
    }

    private var appleSettings: some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            HStack {
                Label("Apple Calendar", systemImage: "calendar").font(AnchorTypography.sectionTitle)
                Spacer()
                if coordinator.appleSelection != nil {
                    Button { refreshApple() } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Refresh Apple Calendar")
                }
            }
            if coordinator.appleChoices.isEmpty {
                Button {
                    Task { await coordinator.connectApple(context: context) }
                } label: {
                    Label(coordinator.requestingAppleAccess ? "Connecting…" : "Choose calendars", systemImage: "plus")
                }
                .disabled(coordinator.requestingAppleAccess)
                .buttonStyle(.borderless)
                .accessibilityIdentifier("anchor.calendar.apple.connect")
            } else {
                Card(padding: 0) {
                    VStack(spacing: 0) {
                        ForEach(coordinator.appleChoices) { choice in
                            if choice.id != coordinator.appleChoices.first?.id { Divider() }
                            calendarRow(choice.title, detail: choice.source, selection: Binding(
                                get: { coordinator.appleSelection?.contains(choice.id) == true },
                                set: { selected in
                                    coordinator.setAppleCalendarSelected(choice.id, selected: selected)
                                    refreshApple()
                                }
                            ))
                        }
                    }
                }
            }
            if coordinator.availableSelection != nil {
                Button("Clear unavailable calendars") {
                    coordinator.clearUnavailableAppleCalendars()
                    refreshApple()
                }
                .buttonStyle(.borderless)
            }
            if let date = coordinator.appleRefreshedAt {
                Text("Apple refreshed \(date.formatted(date: .abbreviated, time: .shortened))").font(.caption).foregroundStyle(.secondary)
            }
            if let status = coordinator.appleStatus {
                Text(status).font(.caption).foregroundStyle(theme.textSecondary)
            }
        }
        .task { await coordinator.syncApple(context: context) }
    }

    private func refreshApple() {
        Task {
            await coordinator.syncApple(context: context)
            if let visibleInterval { await coordinator.syncApple(context: context, window: visibleInterval) }
        }
    }

    private var connectButton: some View {
        Button {
            Task { await coordinator.connect() }
        } label: {
            Label(coordinator.isConnecting ? "Connecting…" :
                    (coordinator.accounts.isEmpty ? "Connect" : "Add account"), systemImage: "plus")
                .fixedSize()
        }
        .buttonStyle(.borderless)
        .disabled(coordinator.isConnecting)
        .accessibilityIdentifier("anchor.calendar.connect")
    }

    @ViewBuilder private var syncStatus: some View {
        if let status = coordinator.status {
            if coordinator.reconnectAccounts.isEmpty {
                Text(status).font(.caption).foregroundStyle(theme.textSecondary)
            } else {
                DisclosureGroup("Sync details") { Text(status).font(.caption).textSelection(.enabled) }
                    .font(AnchorTypography.detail).foregroundStyle(theme.textSecondary)
            }
        }
        if !coordinator.accounts.isEmpty, let lastSync = coordinator.googleRefreshedAt ?? coordinator.lastSyncedAt {
            Text("Google refreshed \(lastSync.formatted(date: .abbreviated, time: .shortened))")
                .font(.subheadline).foregroundStyle(theme.textSecondary)
        }
    }

    private func accountSection(_ account: ConnectedGoogleAccount) -> some View {
        let calendars = coordinator.availableCalendars[account.id] ?? []
        let ordered = calendars.filter(\.isPrimary) + calendars.filter { !$0.isPrimary }
        let needsLogin = coordinator.reconnectAccounts.contains(account.id)
        return VStack(alignment: .leading, spacing: Space.xxs) {
            HStack {
                Text(account.email.isEmpty ? account.displayName : account.email)
                    .font(.body.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if needsLogin {
                    Button("Reconnect") { reconnect(account) }
                        .buttonStyle(QuietButtonStyle(expands: false))
                        .foregroundStyle(theme.caution)
                        .fixedSize()
                        .disabled(coordinator.isConnecting)
                        .accessibilityLabel("Reconnect \(account.email)")
                }
                Menu {
                    Button("Reconnect account", systemImage: "person.crop.circle.badge.checkmark") {
                        reconnect(account)
                    }
                    .disabled(coordinator.isConnecting)
                    Button("Refresh calendars", systemImage: "arrow.clockwise") {
                        Task { await coordinator.refreshCalendars(accountID: account.id) }
                    }
                    Button("Sync now", systemImage: "arrow.triangle.2.circlepath") {
                        Task {
                            if let visibleInterval {
                                await coordinator.sync(context: context, window: visibleInterval)
                            } else {
                                await coordinator.sync(context: context, blocks: planBlocks)
                            }
                        }
                    }
                    Button("Disconnect", role: .destructive) {
                        Task {
                            await coordinator.disconnect(accountID: account.id, context: context, blocks: planBlocks)
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle").font(.title3)
                        .frame(minWidth: 32, minHeight: 32)
                }
                #if os(macOS)
                .menuStyle(.borderlessButton)
                #endif
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("More actions for \(account.displayName)")
            }
            if !needsLogin, let issue = coordinator.calendarListIssues[account.id] {
                Text(issue).font(.caption).foregroundStyle(theme.caution)
            }
            if calendars.isEmpty && !needsLogin {
                Button("Load calendars", systemImage: "arrow.clockwise") {
                    Task { await coordinator.refreshCalendars(accountID: account.id) }
                }
                .buttonStyle(.borderless)
            } else if !calendars.isEmpty {
                VStack(spacing: 0) {
                    ForEach(ordered) { calendar in
                        if calendar.id != ordered.first?.id { Divider() }
                        let usesAddress = calendar.isPrimary && calendar.title.caseInsensitiveCompare(account.email) == .orderedSame
                        calendarRow(usesAddress ? "Primary calendar" : calendar.title,
                                    detail: calendar.isPrimary && !usesAddress ? "Primary" : nil,
                                    selection: selectionBinding(accountID: account.id, calendarID: calendar.id))
                        .accessibilityIdentifier("anchor.calendar.toggle.\(calendar.id)")
                    }
                }
                .padding(.horizontal, Space.xs)
                .background(theme.surface, in: .rect(cornerRadius: Radius.md))
                .overlay { RoundedRectangle(cornerRadius: Radius.md).strokeBorder(theme.hairline) }
            }
        }
        .task {
            if (coordinator.availableCalendars[account.id] ?? []).isEmpty {
                await coordinator.refreshCalendars(accountID: account.id)
            }
        }
    }

    private func reconnect(_ account: ConnectedGoogleAccount) {
        Task {
            guard await coordinator.connect(reconnecting: account) else { return }
            if let visibleInterval {
                await coordinator.sync(context: context, window: visibleInterval)
            } else {
                await coordinator.sync(context: context, blocks: planBlocks)
            }
        }
    }

    private func selectionBinding(accountID: String, calendarID: String) -> Binding<Bool> {
        Binding(
            get: { coordinator.isCalendarSelected(accountID: accountID, calendarID: calendarID) },
            set: { coordinator.setCalendarSelected(accountID: accountID, calendarID: calendarID, selected: $0) }
        )
    }
}
#endif
