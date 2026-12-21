#if !os(watchOS)
import AnchorCore
import Foundation
import PersonalSyncKit
import Testing

@testable import AnchorUI

@Suite("Device execution enrollment and reachability")
@MainActor
struct AnchorDeviceExecutionAccessTests {
    private final class Controller: AnchorExecutionControlling {
        var executionState: ICloudRenewalState = .notEnrolled
        var executionDeviceID: String?
        var lastExecutionCheck: Date?
        var isBusy = false
        var lastError: ICloudRenewalError?
        var refreshes = 0
        var enrollments = 0
        var polls = 0
        var revocations = 0
        var cancellations = 0
        var nextJob: ICloudExecutionJob?
        var beforeExecute: (() -> Void)?
        var lastOutcome: ICloudExecutionOutcome?
        var revokeSucceeds = true
        var capabilities: [String] = []

        func refreshStatus() async { refreshes += 1 }

        func enroll(ticket: String, name: String, confirmed: Bool) async -> Bool {
            enrollments += 1
            #expect(confirmed)
            executionDeviceID = String(repeating: "a", count: 64)
            executionState = .enrolled
            return true
        }

        func poll(capabilities: [String], execute: @escaping @MainActor @Sendable (ICloudExecutionJob) async -> ICloudExecutionOutcome) async -> Bool {
            polls += 1
            self.capabilities = capabilities
            isBusy = true
            defer { isBusy = false }
            let change = beforeExecute
            beforeExecute = nil
            change?()
            if let job = nextJob {
                nextJob = nil
                lastOutcome = await execute(job)
            }
            return true
        }

        func revoke(confirmed: Bool) async -> Bool {
            revocations += 1
            #expect(confirmed)
            guard revokeSucceeds else {
                lastError = .networkUnavailable
                return false
            }
            executionState = .notEnrolled
            executionDeviceID = nil
            return true
        }

        func cancelCurrentOperation() {
            cancellations += 1
            isBusy = false
        }
    }

    private var job: ICloudExecutionJob {
        ICloudExecutionJob(jobId: String(repeating: "b", count: 64), claimId: String(repeating: "c", count: 64),
                           tool: "anchor_get_native_state", argsJSON: "{}", expiresAt: .now.addingTimeInterval(120),
                           verifiedOwnerFingerprint: String(repeating: "d", count: 64))
    }

    private func awaitRefresh(_ controller: Controller) async {
        for _ in 0..<100 where controller.refreshes == 0 { await Task.yield() }
        #expect(controller.refreshes > 0)
    }

    private func waitFor(_ condition: () -> Bool) async {
        for _ in 0..<100 where !condition() { await Task.yield() }
        #expect(condition())
    }

    @Test("No native claims before consent, and inactive or replaced device state cannot authorize a job")
    func consentAndReachability() async throws {
        let suite = "AnchorExecutionAccessTests-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = Controller()
        var executions = 0
        let access = AnchorDeviceExecutionAccess(controller: controller, defaults: defaults,
                                                  ownerFingerprint: { String(repeating: "d", count: 64) }) { _, _, authorized in
            #expect(authorized())
            executions += 1
            return .read("{}")
        }
        defer { access.suspend() }
        #expect(controller.refreshes == 0 && controller.polls == 0)
        #expect(!(await access.enroll(ticket: "fixture", name: "Fixture", confirmed: true)))
        access.updateReachability(true)
        await awaitRefresh(controller)
        #expect(!(await access.pollNow()))
        #expect(controller.polls == 0)
        #expect(!(await access.enroll(ticket: "fixture", name: "Fixture", confirmed: false)))
        #expect(controller.enrollments == 0)
        #expect(await access.enroll(ticket: "fixture", name: "Fixture", confirmed: true))
        controller.nextJob = job
        #expect(await access.pollNow())
        #expect(executions == 1 && controller.lastOutcome?.state == .read)
        #expect(Set(controller.capabilities) == Set(AnchorDeviceCommands.fallbackCapabilities))

        controller.nextJob = ICloudExecutionJob(jobId: job.jobId, claimId: job.claimId, tool: job.tool,
                                             argsJSON: job.argsJSON, expiresAt: job.expiresAt)
        #expect(await access.pollNow())
        #expect(executions == 1 && controller.lastOutcome?.errorCode == "consent_changed")

        controller.nextJob = ICloudExecutionJob(jobId: job.jobId, claimId: job.claimId, tool: job.tool,
                                             argsJSON: job.argsJSON, expiresAt: job.expiresAt,
                                             verifiedOwnerFingerprint: String(repeating: "e", count: 64))
        #expect(await access.pollNow())
        #expect(executions == 1 && controller.lastOutcome?.errorCode == "consent_changed")

        controller.nextJob = job
        controller.beforeExecute = {
            access.updateReachability(false)
            access.updateReachability(true)
        }
        #expect(await access.pollNow())
        #expect(executions == 1 && controller.lastOutcome?.errorCode == "consent_changed")
        #expect(controller.lastOutcome?.state == .rejected)
        #expect(controller.lastOutcome?.errorCode == "consent_changed")
        access.updateReachability(false)
        #expect(!(await access.pollNow()))
        #expect(controller.cancellations > 0)
        controller.beforeExecute = nil
        access.updateReachability(true)
        access.suspend()
        #expect(!access.isReachable && access.isSuspended)
        #expect(!(await access.pollNow()))
        #expect(!(await access.enroll(ticket: "fixture", name: "Fixture", confirmed: true)))
    }

    @Test("Revocation prevents new local claims before networking and survives an interrupted revoke")
    func durableLocalRevocation() async throws {
        let suite = "AnchorExecutionRevocationTests-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let initial = Controller()
        initial.executionState = .enrolled
        initial.executionDeviceID = String(repeating: "a", count: 64)
        initial.revokeSucceeds = false
        let access = AnchorDeviceExecutionAccess(controller: initial, defaults: defaults,
                                                  ownerFingerprint: { String(repeating: "d", count: 64) }) { _, _, _ in
            Issue.record("Revoked execution called native mutation")
            return .indeterminate("unexpected")
        }
        defer { access.suspend() }
        access.updateReachability(true)
        await awaitRefresh(initial)
        initial.isBusy = true
        #expect(!(await access.revoke(confirmed: true)))
        #expect(access.revocationRequested && initial.cancellations > 0 && initial.revocations == 1)
        #expect(!(await access.pollNow()))
        #expect(!access.canEnroll)

        let reopened = Controller()
        reopened.executionState = .enrolled
        reopened.executionDeviceID = initial.executionDeviceID
        let restored = AnchorDeviceExecutionAccess(controller: reopened, defaults: defaults,
                                                    ownerFingerprint: { String(repeating: "d", count: 64) }) { _, _, _ in
            Issue.record("Restored revocation intent allowed native execution")
            return .indeterminate("unexpected")
        }
        defer { restored.suspend() }
        #expect(restored.revocationRequested)
        restored.updateReachability(true)
        await awaitRefresh(reopened)
        #expect(!(await restored.pollNow()) && reopened.polls == 0)
        #expect(await restored.revoke(confirmed: true))
        #expect(!restored.revocationRequested && restored.state == .notEnrolled)
    }

    @Test("Only a freshly revalidated same Apple owner can resume an already-bound world")
    func accountRevalidation() async throws {
        let suite = "AnchorExecutionOwnerTests-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = Controller()
        var currentOwner: String? = String(repeating: "d", count: 64)
        var lookups = 0
        var executions = 0
        let access = AnchorDeviceExecutionAccess(controller: controller, defaults: defaults, ownerFingerprint: {
            lookups += 1
            return currentOwner
        }) { _, _, authorized in
            #expect(authorized())
            executions += 1
            return .read("{}")
        }
        defer { access.suspend() }
        access.updateReachability(true)
        await awaitRefresh(controller)
        #expect(lookups == 0)
        #expect(await access.enroll(ticket: "fixture", name: "Fixture", confirmed: true))
        #expect(lookups == 1)

        access.accountChanged()
        #expect(access.isSuspended && access.isRevalidatingAccount)
        #expect(!(await access.pollNow()))
        await waitFor { !access.isRevalidatingAccount }
        #expect(lookups == 2 && !access.isSuspended && access.isReachable)
        controller.nextJob = job
        _ = await access.pollNow()
        await waitFor { executions == 1 }

        currentOwner = String(repeating: "e", count: 64)
        access.accountChanged()
        await waitFor { !access.isRevalidatingAccount }
        #expect(lookups == 3 && access.isSuspended && !access.isReachable)
        access.updateReachability(true)
        #expect(!(await access.pollNow()))
        #expect(!access.canEnroll && executions == 1)
    }

    @Test("Unknown, unavailable or torn-down account revalidation stays suspended")
    func failedAccountRevalidation() async throws {
        let suite = "AnchorExecutionUnknownOwnerTests-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = Controller()
        var lookups = 0
        var waiting: CheckedContinuation<String?, Never>?
        let initialOwner = String(repeating: "d", count: 64)
        let access = AnchorDeviceExecutionAccess(controller: controller, defaults: defaults, ownerFingerprint: {
            lookups += 1
            if lookups == 1 { return initialOwner }
            return await withCheckedContinuation { waiting = $0 }
        }) { _, _, _ in
            Issue.record("Suspended account authorized native execution")
            return .indeterminate("unexpected")
        }
        defer { access.suspend() }
        access.updateReachability(true)
        await awaitRefresh(controller)
        #expect(await access.enroll(ticket: "fixture", name: "Fixture", confirmed: true))
        access.accountChanged()
        await waitFor { waiting != nil }
        access.suspend()
        waiting?.resume(returning: initialOwner)
        waiting = nil
        await Task.yield()
        access.updateReachability(true)
        #expect(access.isSuspended && !access.isRevalidatingAccount && !access.isReachable)
        #expect(!(await access.pollNow()))

        let unbound = AnchorDeviceExecutionAccess(controller: Controller(), defaults: defaults, ownerFingerprint: {
            Issue.record("Unbound world should require reopening instead of assuming an account")
            return nil
        }) { _, _, _ in .indeterminate("unexpected") }
        defer { unbound.suspend() }
        unbound.updateReachability(true)
        unbound.accountChanged()
        #expect(unbound.isSuspended && !unbound.isRevalidatingAccount)

        let unavailable = Controller()
        var owner: String? = initialOwner
        let inaccessible = AnchorDeviceExecutionAccess(controller: unavailable, defaults: defaults, ownerFingerprint: { owner }) { _, _, _ in
            .indeterminate("unexpected")
        }
        defer { inaccessible.suspend() }
        inaccessible.updateReachability(true)
        await awaitRefresh(unavailable)
        #expect(await inaccessible.enroll(ticket: "fixture", name: "Fixture", confirmed: true))
        owner = nil
        inaccessible.accountChanged()
        await waitFor { !inaccessible.isRevalidatingAccount }
        #expect(inaccessible.isSuspended && !inaccessible.isReachable)
    }

    @Test("Inactive or repeated account events defer and supersede proof without claiming on stale authority")
    func deferredAccountRevalidation() async throws {
        let suite = "AnchorExecutionDeferredOwnerTests-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = Controller()
        let owner = String(repeating: "d", count: 64)
        var lookups = 0
        var pending: [CheckedContinuation<String?, Never>] = []
        let access = AnchorDeviceExecutionAccess(controller: controller, defaults: defaults, ownerFingerprint: {
            lookups += 1
            if lookups == 1 { return owner }
            return await withCheckedContinuation { pending.append($0) }
        }) { _, _, _ in
            Issue.record("A pending account proof authorized a job")
            return .indeterminate("unexpected")
        }
        defer {
            access.suspend()
            for continuation in pending { continuation.resume(returning: nil) }
        }
        access.updateReachability(true)
        await awaitRefresh(controller)
        #expect(await access.enroll(ticket: "fixture", name: "Fixture", confirmed: true))
        access.updateReachability(false)
        access.accountChanged()
        #expect(access.isSuspended && !access.isRevalidatingAccount && lookups == 1)
        #expect(!(await access.pollNow()))

        access.updateReachability(true)
        await waitFor { pending.count == 1 }
        #expect(access.isSuspended && access.isRevalidatingAccount)
        access.accountChanged()
        await waitFor { pending.count == 2 }
        let superseded = try #require(pending.first)
        pending.removeFirst()
        superseded.resume(returning: String(repeating: "e", count: 64))
        await Task.yield()
        #expect(access.isSuspended && access.isRevalidatingAccount)

        access.updateReachability(false)
        #expect(access.isSuspended && !access.isRevalidatingAccount)
        let inactive = try #require(pending.first)
        pending.removeFirst()
        inactive.resume(returning: owner)
        await Task.yield()
        access.updateReachability(true)
        await waitFor { pending.count == 1 }
        #expect(!(await access.pollNow()))
        let active = try #require(pending.first)
        pending.removeFirst()
        active.resume(returning: owner)
        await waitFor { !access.isRevalidatingAccount }
        #expect(lookups == 4 && !access.isSuspended && access.isReachable)
    }
}
#endif
