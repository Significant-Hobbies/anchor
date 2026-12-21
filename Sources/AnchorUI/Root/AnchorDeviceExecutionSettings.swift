#if !os(watchOS)
import PersonalSyncKit
import SwiftUI

struct AnchorDeviceExecutionSettings: View {
    @Environment(\.anchorTheme) private var theme
    let access: AnchorDeviceExecutionAccess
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
                PreferenceInfoRow(systemImage: "desktopcomputer", title: "Device execution", detail: access.stateLabel)
                    .accessibilityIdentifier("anchor.settings.device-execution.status")
            }

            Text("Allow ChatGPT to request planner and focus timer actions on this device, including when direct iCloud access is unavailable. Anchor checks each action locally. Private notes stay on your device and in private iCloud.")
                .font(AnchorTypography.detail)
                .foregroundStyle(theme.textSecondary)
            #if os(macOS)
            Text("This works while Anchor is running on this Mac.")
                .font(AnchorTypography.detail)
                .foregroundStyle(theme.textSecondary)
            #else
            Text("This works while Anchor is open and active on this device.")
                .font(AnchorTypography.detail)
                .foregroundStyle(theme.textSecondary)
            #endif

            if let deviceID = access.deviceID {
                Text("Device " + String(deviceID.prefix(8)))
                    .font(AnchorTypography.detail)
                    .foregroundStyle(theme.textTertiary)
            }
            if let checkedAt = access.lastConnectedAt {
                Text("Last connected " + checkedAt.formatted(date: .abbreviated, time: .shortened))
                    .font(AnchorTypography.detail)
                    .foregroundStyle(theme.textSecondary)
            }

            if access.revocationRequested || access.state == .revocationPending {
                Text("Device execution is off locally. Finish revocation to disconnect it from ChatGPT.")
                    .font(AnchorTypography.detail)
                    .foregroundStyle(theme.textSecondary)
                Button("Finish revocation", role: .destructive) {
                    Task { await access.revoke(confirmed: true) }
                }
                .accessibilityIdentifier("anchor.settings.device-execution.revoke-retry")
                .disabled(access.isRevoking)
            } else {
                if access.state == .notEnrolled || access.state == .pendingEnrollment {
                    enrollmentControls
                }
                if access.state == .enrolled || access.state == .pendingEnrollment {
                    Button(access.state == .pendingEnrollment ? "Recover enrollment" : "Check now") {
                        Task { await access.pollNow() }
                    }
                    .accessibilityIdentifier("anchor.settings.device-execution.check")
                    .disabled(access.isBusy || !access.isReachable || access.isSuspended)

                    Button("Turn off this device", role: .destructive) { confirmsRevocation = true }
                        .accessibilityIdentifier("anchor.settings.device-execution.revoke")
                        .disabled(access.isRevoking)
                }
            }

            if access.ownerVerificationFailed {
                Text("Anchor could not verify this device’s private iCloud store and Apple Account. Check iCloud and try again.")
                    .font(AnchorTypography.detail)
                    .foregroundStyle(theme.negative)
                    .accessibilityIdentifier("anchor.settings.device-execution.owner-error")
            } else if let error = access.lastError {
                Text(error == .enrollmentRequired ? "Enroll this device to enable device execution." : error.localizedDescription)
                    .font(AnchorTypography.detail)
                    .foregroundStyle(theme.negative)
                    .accessibilityIdentifier("anchor.settings.device-execution.error")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        #if os(iOS)
        .buttonStyle(.bordered)
        .controlSize(.large)
        #endif
        .task { await access.refreshStatus() }
        .onChange(of: access.state) { _, state in
            if state == .enrolled { ticket = "" }
        }
        .confirmationDialog("Turn off device execution?", isPresented: $confirmsRevocation, titleVisibility: .visible) {
            Button("Turn off this device", role: .destructive) {
                ticket = ""
                Task { await access.revoke(confirmed: true) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This device will stop accepting new execution requests. A new enrollment ticket will be needed to enable it again.")
        }
        .onDisappear { ticket = "" }
    }

    private var enrollmentControls: some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            Text(access.state == .pendingEnrollment
                 ? "Retry with your original execution enrollment ticket, or recover the enrollment."
                 : "Ask Anchor in ChatGPT for a device execution enrollment ticket, then paste it here.")
                .font(AnchorTypography.detail)
                .foregroundStyle(theme.textSecondary)
            SecureField("Execution enrollment ticket", text: $ticket)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("anchor.settings.device-execution.ticket")
                .disabled(!access.canEnroll)
            Button(access.state == .pendingEnrollment ? "Retry enrollment" : "Enable device execution") {
                let submitted = ticket
                Task {
                    if await access.enroll(ticket: submitted, name: deviceName, confirmed: true) { ticket = "" }
                }
            }
            .accessibilityIdentifier("anchor.settings.device-execution.enroll")
            .disabled(!access.canEnroll || ticket.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }
}
#endif
