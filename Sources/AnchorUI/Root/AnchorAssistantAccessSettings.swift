#if !os(watchOS)
import PersonalSyncKit
import SwiftUI

/// The native device opts in to renewal independently of remote timer commands.
struct AnchorAssistantAccessSettings: View {
    @Environment(\.anchorTheme) private var theme
    let renewal: ICloudDeviceRenewalController
    @State private var ticket = ""
    @State private var confirmsRevocation = false

    private var deviceName: String {
        #if os(macOS)
        "Anchor Mac"
        #else
        "Anchor iPhone or iPad"
        #endif
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.lg) {
            PreferenceGroup {
                PreferenceInfoRow(systemImage: "link", title: "ChatGPT access",
                                  detail: stateLabel)
                    .accessibilityIdentifier("anchor.settings.chatgpt-access.status")
            }

            Text("Allow this device to renew the private iCloud authorization you approved in ChatGPT while Anchor is active.")
                .font(AnchorTypography.detail)
                .foregroundStyle(theme.textSecondary)

            if let deviceID = renewal.status.deviceID {
                Text("Device " + String(deviceID.prefix(8)))
                    .font(AnchorTypography.detail)
                    .foregroundStyle(theme.textTertiary)
            }
            if let renewedAt = renewal.status.lastRenewedAt {
                Text("Last renewed " + renewedAt.formatted(date: .abbreviated, time: .shortened))
                    .font(AnchorTypography.detail)
                    .foregroundStyle(theme.textSecondary)
            }

            if renewal.status.state == .notEnrolled || renewal.status.state == .pendingEnrollment {
                enrollmentControls
            }
            if renewal.status.state == .enrolled || renewal.status.state == .pendingEnrollment {
                if renewal.status.state == .pendingEnrollment {
                    Button("Recover enrollment") { Task { await renewal.renew() } }
                        .accessibilityIdentifier("anchor.settings.chatgpt-access.recover")
                        .disabled(renewal.isBusy)
                } else {
                    Button("Renew now") { Task { await renewal.renew() } }
                        .accessibilityIdentifier("anchor.settings.chatgpt-access.renew")
                        .disabled(renewal.isBusy)
                }

                Button("Turn off this device", role: .destructive) {
                    confirmsRevocation = true
                }
                .accessibilityIdentifier("anchor.settings.chatgpt-access.revoke")
                .disabled(renewal.isBusy)
            }

            if renewal.status.state == .revocationPending {
                Text("Renewal is off on this device. Retry revocation to finish disconnecting it.")
                    .font(AnchorTypography.detail)
                    .foregroundStyle(theme.textSecondary)
                Button("Finish revocation", role: .destructive) {
                    Task { await renewal.revoke(confirmed: true) }
                }
                .accessibilityIdentifier("anchor.settings.chatgpt-access.revoke-retry")
                .disabled(renewal.isBusy)
            }

            if let error = renewal.lastError {
                Text(error.localizedDescription)
                    .font(AnchorTypography.detail)
                    .foregroundStyle(theme.negative)
                    .accessibilityIdentifier("anchor.settings.chatgpt-access.error")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        #if os(iOS)
        .buttonStyle(.bordered)
        .controlSize(.large)
        #endif
        .task { await renewal.refreshStatus() }
        .onChange(of: renewal.status.state) { _, state in
            if state == .enrolled { ticket = "" }
        }
        .confirmationDialog("Turn off ChatGPT authorization renewal?", isPresented: $confirmsRevocation, titleVisibility: .visible) {
            Button("Turn off this device", role: .destructive) {
                ticket = ""
                Task { await renewal.revoke(confirmed: true) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("A new enrollment ticket will be needed to enable renewal on this device again.")
        }
        .onDisappear { ticket = "" }
    }

    private var stateLabel: String {
        if renewal.isBusy { return "Checking authorization…" }
        if renewal.lastError == .accountMismatch { return "Apple Account needs attention" }
        switch renewal.status.state {
        case .notEnrolled: return "This device is not enrolled"
        case .pendingEnrollment: return "Enrollment needs confirmation"
        case .enrolled: return "Authorization renewal enabled"
        case .revocationPending: return "Revocation pending"
        }
    }

    private var enrollmentControls: some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            Text(renewal.status.state == .pendingEnrollment
                 ? "Paste your original ticket to retry enrollment, or use Recover enrollment."
                 : "Ask Anchor in ChatGPT for a device enrollment ticket, then paste it here.")
                .font(AnchorTypography.detail)
                .foregroundStyle(theme.textSecondary)
            SecureField("Enrollment ticket", text: $ticket)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("anchor.settings.chatgpt-access.ticket")
                .disabled(renewal.isBusy)
            Button(renewal.status.state == .pendingEnrollment ? "Retry enrollment" : "Enroll this device") {
                let submitted = ticket
                Task {
                    if await renewal.enroll(ticket: submitted, name: deviceName, confirmed: true) { ticket = "" }
                }
            }
            .accessibilityIdentifier("anchor.settings.chatgpt-access.enroll")
            .disabled(renewal.isBusy || ticket.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }
}
#endif
