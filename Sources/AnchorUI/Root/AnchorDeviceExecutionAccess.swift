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
    private let readOwnerFingerprint: @MainActor () async -> String?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var accountRevalidationTask: Task<Void, Never>?
    @ObservationIgnored private var authorityGeneration = UUID()
    @ObservationIgnored private var worldOwnerFingerprint: String?
    @ObservationIgnored private var requestedReachability = false
    private static let revocationKey = "anchor.native-execution.revocation-requested"

    private(set) var isReachable = false
    private(set) var isSuspended = false
    private(set) var revocationRequested: Bool
    private(set) var isRevoking = false
    private(set) var isRevalidatingAccount = false
    private var accountRevalidationPending = false
    private(set) var ownerVerificationFailed = false

    convenience init(commands: AnchorDeviceCommands, defaults: UserDefaults = .standard) {
        self.init(controller: ICloudDeviceExecutionController(product: .anchor), defaults: defaults,
                  ownerFingerprint: { await commands.fallbackOwnerFingerprint() }) { job, enrollment, authorized in
            await commands.executeFallback(tool: job.tool, argsJSON: job.argsJSON, expiresAt: job.expiresAt,
                                           enrollmentID: enrollment, verifiedOwnerFingerprint: job.verifiedOwnerFingerprint,
                                           authorized: authorized)
        }
    }

    init(controller: any AnchorExecutionControlling, defaults: UserDefaults,
         ownerFingerprint: @escaping @MainActor () async -> String?, execute: @escaping NativeExecutor) {
        self.defaults = defaults
        self.controller = controller
        readOwnerFingerprint = ownerFingerprint
        executeNative = execute
        revocationRequested = defaults.bool(forKey: Self.revocationKey)
    }

    deinit {
        pollTask?.cancel()
        accountRevalidationTask?.cancel()
    }

    var state: ICloudRenewalState { controller.executionState }
    var deviceID: String? { controller.executionDeviceID }
    var lastConnectedAt: Date? { controller.lastExecutionCheck }
    var isBusy: Bool { controller.isBusy }
    var lastError: ICloudRenewalError? { controller.lastError }

    var stateLabel: String {
        if revocationRequested || state == .revocationPending { return "Off · finish revocation" }
        if isRevalidatingAccount || accountRevalidationPending { return "Checking Apple Account…" }
        if isSuspended { return "Quit and reopen Anchor to verify Apple Account" }
        if ownerVerificationFailed { return "Device access needs attention" }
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
        requestedReachability = reachable
        if !reachable, isRevalidatingAccount {
            authorityGeneration = UUID()
            cancelAccountRevalidation()
        }
        if isSuspended {
            if reachable { startAccountRevalidation() }
            return
        }
        guard reachable != isReachable else { return }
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
        requestedReachability = false
        isSuspended = true
        isReachable = false
        accountRevalidationPending = false
        cancelAccountRevalidation()
        stopPolling()
    }

    /// An account event invalidates all outstanding callbacks. Resume an
    /// already-open world only when the owner bound before the event can be
    /// proven unchanged. A different or unavailable owner requires reopening
    /// the native store; a fresh enrollment alone cannot authorize stale data.
    func accountChanged() {
        // A superseding notification or a later active scene may verify a
        // known owner afresh. Once an actual lookup mismatches or fails, this
        // world remains suspended and cannot attempt to bind a different owner.
        let mayRevalidate = worldOwnerFingerprint != nil && (!isSuspended || accountRevalidationPending) &&
            !revocationRequested && !isRevoking
        authorityGeneration = UUID()
        isSuspended = true
        isReachable = false
        stopPolling()
        cancelAccountRevalidation()
        accountRevalidationPending = mayRevalidate
        startAccountRevalidation()
    }

    private func startAccountRevalidation() {
        guard accountRevalidationPending, !isRevalidatingAccount, requestedReachability,
              !revocationRequested, !isRevoking, let previousOwner = worldOwnerFingerprint else { return }
        let generation = authorityGeneration
        let lookup = readOwnerFingerprint
        isRevalidatingAccount = true
        accountRevalidationTask = Task { @MainActor [weak self] in
            let observed = await lookup()
            guard let self, self.authorityGeneration == generation, !Task.isCancelled else { return }
            self.isRevalidatingAccount = false
            self.accountRevalidationTask = nil
            self.accountRevalidationPending = false
            guard observed == previousOwner, self.worldOwnerFingerprint == previousOwner,
                  self.requestedReachability, !self.revocationRequested, !self.isRevoking else { return }
            self.ownerVerificationFailed = false
            self.isSuspended = false
            self.updateReachability(true)
        }
    }

    private func cancelAccountRevalidation() {
        accountRevalidationTask?.cancel()
        accountRevalidationTask = nil
        isRevalidatingAccount = false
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
        let generation = authorityGeneration
        guard await bindWorldOwner(generation: generation) != nil,
              canEnroll, generation == authorityGeneration else { return false }
        return await controller.enroll(ticket: ticket, name: name, confirmed: true)
    }

    @discardableResult
    func pollNow() async -> Bool {
        guard canPoll, !controller.isBusy, let enrollmentID = deviceID else { return false }
        let generation = authorityGeneration
        guard let owner = await bindWorldOwner(generation: generation),
              authorized(enrollmentID: enrollmentID, generation: generation), !controller.isBusy else { return false }
        return await controller.poll(capabilities: AnchorDeviceCommands.fallbackCapabilities) { [weak self] job in
            guard let self, job.verifiedOwnerFingerprint == owner, self.authorized(enrollmentID: enrollmentID, generation: generation) else {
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

    private func bindWorldOwner(generation: UUID) async -> String? {
        if let worldOwnerFingerprint { return worldOwnerFingerprint }
        let observed = await readOwnerFingerprint()
        guard authorityGeneration == generation, !Task.isCancelled, isReachable,
              !isSuspended, !revocationRequested else { return nil }
        guard let observed, worldOwnerFingerprint == nil || worldOwnerFingerprint == observed else {
            ownerVerificationFailed = true
            return nil
        }
        worldOwnerFingerprint = observed
        ownerVerificationFailed = false
        return observed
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
        accountRevalidationPending = false
        cancelAccountRevalidation()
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
