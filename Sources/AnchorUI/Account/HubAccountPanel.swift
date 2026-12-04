#if !os(watchOS)
import AnchorCore
import AuthenticationServices
import SwiftUI
#if os(macOS)
import Security
#endif

enum HubAccountLayout {
    static let controlMaxWidth: CGFloat = 340
    static let providerMarkSize: CGFloat = 16
}

/// The single account experience shared by onboarding and Settings.
/// Product surfaces supply their own surrounding layout; provider behavior,
/// privacy language, and connection states stay identical on Mac and iPhone.
public struct HubAccountPanel: View {
    public enum Presentation {
        case onboarding
        case settings
    }

    @Environment(\.anchorTheme) private var theme
    private let platform: AnchorPlatformSync?
    private let presentation: Presentation
    @State private var showsDeleteConfirmation = false
    @State private var isDeletingAccount = false
    @State private var accountDeletionError: String?

    public init(
        platform: AnchorPlatformSync?,
        presentation: Presentation
    ) {
        self.platform = platform
        self.presentation = presentation
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: Space.md) {
            if presentation == .settings {
                accountIntroduction
                Divider().overlay(theme.hairline)
            } else {
                Text("WHAT THE HUB RECEIVES")
                    .font(.caption2.weight(.semibold))
                    .tracking(1.1)
                    .foregroundStyle(theme.textTertiary)
            }
            privacyBoundary
            Divider().overlay(theme.hairline)
            accountState
        }
        .accessibilityElement(children: .contain)
        .confirmationDialog(
            "Delete Significant Hobbies account?",
            isPresented: $showsDeleteConfirmation,
            titleVisibility: .visible
        ) {
            Button("delete account permanently", role: .destructive) {
                deleteConnectedAccount()
            }
            Button("cancel", role: .cancel) {}
        } message: {
            Text("This deletes your Hub account and its synced summaries. Your Anchor planner, history, and distraction notes on this device and in iCloud stay intact.")
        }
        .alert(
            "Account could not be deleted",
            isPresented: Binding(
                get: { accountDeletionError != nil },
                set: { if !$0 { accountDeletionError = nil } }
            )
        ) {
            Button("ok", role: .cancel) { accountDeletionError = nil }
        } message: {
            Text(accountDeletionError ?? "Please try again.")
        }
    }

    private var accountIntroduction: some View {
        HStack(alignment: .top, spacing: Space.sm) {
            Image(systemName: isSignedIn ? "person.crop.circle.badge.checkmark" : "rectangle.3.group.bubble")
                .font(.title3.weight(.medium))
                .foregroundStyle(isSignedIn ? theme.positive : theme.textPrimary)
                .frame(width: 42, height: 42)
                .background(theme.surfaceRaised, in: .circle)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text(isSignedIn ? "Connected to your Hub" : "Bring Anchor into your Hub")
                    .font(.system(.headline, design: .rounded).weight(.semibold))
                    .foregroundStyle(theme.textPrimary)
                Text(introductionCopy)
                    .font(.subheadline)
                    .foregroundStyle(theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var introductionCopy: String {
        if isSignedIn {
            return presentation == .onboarding
                ? "Your finished focus sessions can now join the rest of your Significant Hobbies."
                : "Anchor can share finished-session summaries with your Significant Hobbies account."
        }
        return "Create or sign in to one Significant Hobbies account to carry finished focus summaries into the Hub."
    }

    private var privacyBoundary: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            boundaryRow(
                "Finished-session metadata includes goal, timing, outcome, and interruption count. Planner sharing is a separate choice for this account.",
                symbol: "checkmark.circle"
            )
            boundaryRow(
                "Distraction notes and learned keywords sync privately through iCloud. Calendar and reminder credentials and external integration IDs are never shared with the Hub or connected assistants.",
                symbol: "lock.shield"
            )
        }
    }

    private func boundaryRow(_ copy: String, symbol: String) -> some View {
        Label(copy, systemImage: symbol)
            .font(.subheadline)
            .foregroundStyle(theme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var accountState: some View {
        if let platform, let account = platform.account {
            if account.isSignedIn {
                connectedState(platform: platform)
            } else {
                signedOutState(platform: platform)
            }
        } else {
            Label(
                "hub accounts are unavailable in this build. anchor still works fully on this device.",
                systemImage: "iphone.and.arrow.forward"
            )
            .font(.caption.weight(.medium))
            .foregroundStyle(theme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("anchor.hub.unavailable")
        }
    }

    private func connectedState(platform: AnchorPlatformSync) -> some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            Label(platform.account?.session?.email ?? "Personal account", systemImage: "checkmark.circle.fill")
                .font(.body.weight(.semibold))
                .foregroundStyle(theme.positive)
                .accessibilityIdentifier("anchor.hub.connected")

            if let notice = platform.ownershipNotice {
                Text(notice).font(.caption).foregroundStyle(theme.caution)
            }
            if let notice = platform.plannerApprovalNotice {
                Text(notice).font(.caption).foregroundStyle(theme.caution)
            }
            if platform.needsHistoryApproval {
                Text("Approve unowned focus history and this account's waiting changes for the account above. History already owned by another account stays separate. Distraction notes stay private.")
                    .font(.caption).foregroundStyle(theme.textSecondary)
                Button("approve history for this account") {
                    Task {
                        if await platform.approveHubHistory() { await platform.synchronize() }
                    }
                }
                .buttonStyle(QuietButtonStyle(expands: false))
                .disabled(platform.isSyncing)
                .accessibilityIdentifier("anchor.hub.approve-history")
            }

            Divider().overlay(theme.hairline)

            VStack(alignment: .leading, spacing: Space.xs) {
                Text("Share planner with connected assistants")
                    .font(.body.weight(.semibold))
                Text("Allow this account’s connected assistants to access and update approved goals, projects, tags, schedule, habits and preferences, and request focus actions while Anchor is active. Sharing includes calendar and reminder event titles and details in your schedule. New items saved on this device, including imported events, share automatically; iCloud items from other devices need approval.")
                    .font(.caption).foregroundStyle(theme.textSecondary)
                Button(platform.isPlannerSharingEnabled ? "stop planner sharing" : "approve planner sharing for this account") {
                    Task {
                        if await platform.setPlannerSharingEnabled(!platform.isPlannerSharingEnabled) {
                            await platform.synchronize()
                        }
                    }
                }
                .buttonStyle(QuietButtonStyle(expands: false))
                .disabled(platform.isSyncing || platform.needsHistoryApproval)
                .accessibilityIdentifier("anchor.hub.planner-sharing")
                if platform.isPlannerSharingEnabled {
                    Button("approve imported planner items") {
                        Task { if await platform.setPlannerSharingEnabled(true) { await platform.synchronize() } }
                    }
                    .buttonStyle(QuietButtonStyle(expands: false))
                    .disabled(platform.isSyncing)
                }
                Text("Stopping prevents future planner syncing and focus requests on this device. Copies already shared remain in your account until removed there.")
                    .font(.caption).foregroundStyle(theme.textSecondary)
            }

            if presentation == .settings {
                Divider().overlay(theme.hairline)
                Text("Sync status")
                    .font(.system(.headline, design: .rounded).weight(.semibold))
                    .foregroundStyle(theme.textPrimary)

                VStack(spacing: Space.xs) {
                    labelled("Hub status", statusText(platform))
                    labelled("Waiting locally", "\(platform.pendingCount)")
                    labelled("Last successful sync", lastSyncText(platform.receipt.lastSuccessfulAt))
                }

                if let failure = platform.receipt.failure {
                    Label(
                        failure.explanation(pendingCount: platform.pendingCount),
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(theme.caution)
                    .fixedSize(horizontal: false, vertical: true)
                }

                ViewThatFits(in: .horizontal) {
                    HStack(spacing: Space.sm) { connectedActions(platform) }
                    VStack(alignment: .leading, spacing: Space.sm) { connectedActions(platform) }
                }
            } else {
                Text(platform.isSyncing ? "Finishing your first sync…" : "You are ready to continue.")
                    .font(.caption)
                    .foregroundStyle(theme.textSecondary)
            }
        }
    }

    @ViewBuilder
    private func connectedActions(_ platform: AnchorPlatformSync) -> some View {
        Button(platform.isSyncing ? "syncing…" : "sync now") {
            Task { await platform.synchronize(announcing: true) }
        }
        .buttonStyle(QuietButtonStyle(expands: false))
        .disabled(platform.isSyncing)
        .accessibilityIdentifier("anchor.hub.sync")

        Button("sign out") {
            Task { await platform.disconnect() }
        }
        .buttonStyle(QuietButtonStyle(expands: false))
        .accessibilityIdentifier("anchor.hub.sign-out")

        Button("delete account", role: .destructive) {
            showsDeleteConfirmation = true
        }
        .buttonStyle(QuietButtonStyle(expands: false))
        .disabled(isDeletingAccount)
        .accessibilityIdentifier("anchor.hub.delete-account")
    }

    @ViewBuilder
    private func signedOutState(platform: AnchorPlatformSync) -> some View {
        if let account = platform.account {
            VStack(alignment: .leading, spacing: Space.sm) {
                if nativeAppleSignInAvailable {
                    Text("Choose an account provider")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(theme.textTertiary)

                    SignInWithAppleButton(.continue) { request in
                        account.prepareApple(request)
                    } onCompletion: { result in
                        Task {
                            await account.completeApple(result)
                            if account.isSignedIn {
                                await platform.synchronize(announcing: true)
                            }
                        }
                    }
                    .signInWithAppleButtonStyle(theme.isDark ? .white : .black)
                    .frame(maxWidth: HubAccountLayout.controlMaxWidth, minHeight: 44)
                    .frame(maxWidth: .infinity)
                    .clipShape(.capsule)
                    .disabled(account.isConnecting)
                    .accessibilityIdentifier("anchor.hub.sign-in-apple")
                } else {
                    Text("Connect your Hub account")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(theme.textTertiary)
                }

                Button {
                    Task { await platform.connect() }
                } label: {
                    HStack(spacing: Space.xs) {
                        if account.isConnecting {
                            ProgressView().controlSize(.small)
                        } else {
                            Image("GoogleSignInMark")
                                .resizable()
                                .scaledToFit()
                                .frame(
                                    width: HubAccountLayout.providerMarkSize,
                                    height: HubAccountLayout.providerMarkSize
                                )
                                .accessibilityHidden(true)
                        }
                        Text(account.isConnecting ? "Connecting…" : "Continue with Google")
                    }
                }
                .buttonStyle(QuietButtonStyle())
                .frame(maxWidth: HubAccountLayout.controlMaxWidth)
                .frame(maxWidth: .infinity)
                .disabled(account.isConnecting)
                .accessibilityIdentifier("anchor.hub.sign-in-google")

                if let accountError = account.errorMessage, platform.receipt.failure == nil {
                    Label(accountError, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(theme.caution)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("anchor.hub.account-error")
                }
            }
        }
    }

    private var isSignedIn: Bool {
        platform?.account?.isSignedIn == true
    }

    private var nativeAppleSignInAvailable: Bool {
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        return SecTaskCopyValueForEntitlement(
            task,
            "com.apple.developer.applesignin" as CFString,
            nil
        ) != nil
        #else
        return true
        #endif
    }

    private func statusText(_ platform: AnchorPlatformSync) -> String {
        if platform.isSyncing { return "Syncing now" }
        if platform.receipt.failure != nil { return "Needs attention" }
        if platform.pendingCount > 0 { return "Waiting to sync" }
        if platform.receipt.lastSuccessfulAt == nil { return "Not synced yet" }
        return "Up to date"
    }

    private func lastSyncText(_ date: Date?) -> String {
        guard let date else { return "Never" }
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    private func deleteConnectedAccount() {
        guard let platform else { return }
        isDeletingAccount = true
        accountDeletionError = nil
        Task {
            do {
                try await platform.deleteAccount()
            } catch {
                accountDeletionError = error.localizedDescription
            }
            isDeletingAccount = false
        }
    }

    private func labelled(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(label)
                .font(.caption)
                .foregroundStyle(theme.textTertiary)
            Spacer(minLength: Space.sm)
            Text(value)
                .font(.caption)
                .foregroundStyle(theme.textSecondary)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
                .lineLimit(3)
        }
    }
}
#endif
