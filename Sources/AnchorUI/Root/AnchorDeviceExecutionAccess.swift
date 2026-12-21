#if !os(watchOS)
import AnchorCore
import Foundation
import Observation
import PersonalSyncKit

@MainActor
protocol AnchorExecutionControlling: AnyObject {
    var executionState: ICloudRenewalState { get }
    var executionDeviceID: String? { get }
    var lastExecutionCheck: Date? { get }
    var isBusy: Bool { get }
    var lastError: ICloudRenewalError? { get }
    func refreshStatus() async
    func enroll(ticket: String, name: String, confirmed: Bool) async -> Bool
    func poll(capabilities: [String], execute: @escaping @MainActor @Sendable (ICloudExecutionJob) async -> ICloudExecutionOutcome) async -> Bool
    func revoke(confirmed: Bool) async -> Bool
    func cancelCurrentOperation()
}

extension ICloudDeviceExecutionController: AnchorExecutionControlling {
    var executionState: ICloudRenewalState { status.state }
    var executionDeviceID: String? { status.deviceID }
    var lastExecutionCheck: Date? { status.lastRenewedAt }
}

/// Owns the execution enrollment's lifetime across all Anchor windows. The
/// SDK owns its signing identity, Apple owner verification and job receipts.
@MainActor
@Observable
final class AnchorDeviceExecutionAccess {
    typealias NativeExecutor = @MainActor (ICloudExecutionJob, String, @MainActor () -> Bool) async -> AnchorNativeExecutionResult
    private let controller: any AnchorExecutionControlling
    private let executeNative: NativeExecutor
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var authorityGeneration = UUID()
    private static let revocationKey = "anchor.native-execution.revocation-requested"

    private(set) var isReachable = false
    private(set) var isSuspended = false
    private(set) var revocationRequested: Bool
    private(set) var isRevoking = false

    convenience init(commands: AnchorDeviceCommands, defaults: UserDefaults = .standard) {
        self.init(controller: ICloudDeviceExecutionController(product: .anchor), defaults: defaults) { job, enrollment, authorized in
            await commands.executeFallback(tool: job.tool, argsJSON: job.argsJSON, expiresAt: job.expiresAt,
                                           enrollmentID: enrollment, verifiedOwnerFingerprint: job.verifiedOwnerFingerprint,
                                           authorized: authorized)
        }
    }

    init(controller: any AnchorExecutionControlling, defaults: UserDefaults, execute: @escaping NativeExecutor) {
        self.defaults = defaults
        self.controller = controller
        executeNative = execute
        revocationRequested = defaults.bool(forKey: Self.revocationKey)
    }

    deinit { pollTask?.cancel() }

    var state: ICloudRenewalState { controller.executionState }
    var deviceID: String? { controller.executionDeviceID }
    var lastConnectedAt: Date? { controller.lastExecutionCheck }
    var isBusy: Bool { controller.isBusy }
    var lastError: ICloudRenewalError? { controller.lastError }

    var stateLabel: String {
        if revocationRequested || state == .revocationPending { return "Off · finish revocation" }
        if isSuspended { return "Reopen Anchor to verify Apple Account" }
        if lastError == .accountMismatch { return "Apple Account needs attention" }
        switch state {
        case .notEnrolled: return isBusy ? "Checking device access…" : "Connect this device"
        case .pendingEnrollment: return "Finish enrollment"
        case .enrolled: return "Enabled on this device"
        case .revocationPending: return "Revocation pending"
        }
    }

    var canEnroll: Bool { isReachable && !isSuspended && !revocationRequested && !controller.isBusy }

    private var canPoll: Bool {
        isReachable && !isSuspended && !revocationRequested &&
            (state == .enrolled || state == .pendingEnrollment)
    }

    func updateReachability(_ reachable: Bool) {
        guard !isSuspended, reachable != isReachable else { return }
        authorityGeneration = UUID()
        isReachable = reachable
        if reachable {
            pollTask = Task { @MainActor [weak self] in
                // The prior active scene may still be unwinding a cancelled
                // SDK operation. Read its durable state once that completes.
                while self?.isBusy == true, !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(100))
                }
                guard !Task.isCancelled, self?.isReachable == true else { return }
                await self?.refreshStatus()
                while !Task.isCancelled, self?.isReachable == true {
                    await self?.pollNow()
                    try? await Task.sleep(for: .seconds(15))
                }
            }
        } else {
            stopPolling()
        }
    }

    /// Do not let a previously opened SwiftData world act after the Apple
    /// account changes. A reopened Anchor world checks the enrollment again.
    func suspend() {
        authorityGeneration = UUID()
        isSuspended = true
        isReachable = false
        stopPolling()
    }

    private func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
        controller.cancelCurrentOperation()
    }

    func refreshStatus() async {
        guard isReachable, !isSuspended, !controller.isBusy else { return }
        await controller.refreshStatus()
        if state == .notEnrolled, lastError == nil {
            clearRevocationIntent()
        }
    }

    @discardableResult
    func enroll(ticket: String, name: String, confirmed: Bool) async -> Bool {
        guard canEnroll, confirmed else { return false }
        return await controller.enroll(ticket: ticket, name: name, confirmed: true)
    }

    @discardableResult
    func pollNow() async -> Bool {
        guard canPoll, !controller.isBusy, let enrollmentID = deviceID else { return false }
        let generation = authorityGeneration
        return await controller.poll(capabilities: AnchorDeviceCommands.fallbackCapabilities) { [weak self] job in
            guard let self, job.verifiedOwnerFingerprint != nil, self.authorized(enrollmentID: enrollmentID, generation: generation) else {
                return ICloudExecutionOutcome(state: .rejected, errorCode: "consent_changed")
            }
            let result = await self.executeNative(job, enrollmentID, { self.authorized(enrollmentID: enrollmentID, generation: generation) })
            switch result {
            case .read(let json): return ICloudExecutionOutcome(state: .read, resultJSON: json)
            case .applied(let json): return ICloudExecutionOutcome(state: .applied, resultJSON: json)
            case .rejected(let code, let json): return ICloudExecutionOutcome(state: .rejected, resultJSON: json, errorCode: code)
            case .indeterminate(let code): return ICloudExecutionOutcome(state: .indeterminate, errorCode: code)
            }
        }
    }

    private func authorized(enrollmentID: String, generation: UUID) -> Bool {
        canPoll && !Task.isCancelled && deviceID == enrollmentID && authorityGeneration == generation
    }

    @discardableResult
    func revoke(confirmed: Bool) async -> Bool {
        guard confirmed, !isRevoking else { return false }
        isRevoking = true
        defer { isRevoking = false }
        // Disable new claims synchronously and across process restarts even if
        // a cancelled poll takes time to hand its durable receipt to the SDK.
        authorityGeneration = UUID()
        revocationRequested = true
        defaults.set(true, forKey: Self.revocationKey)
        controller.cancelCurrentOperation()
        let deadline = Date().addingTimeInterval(10)
        while controller.isBusy, !Task.isCancelled, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard !controller.isBusy, !Task.isCancelled else { return false }
        let revoked = await controller.revoke(confirmed: true)
        if revoked, state == .notEnrolled { clearRevocationIntent() }
        return revoked
    }

    private func clearRevocationIntent() {
        revocationRequested = false
        defaults.removeObject(forKey: Self.revocationKey)
    }
}
#endif
