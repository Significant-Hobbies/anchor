import Testing
@testable import AnchorUI

@MainActor
struct AppleAccountAccessTests {
    @Test func showsNothingUntilAnAccountIsVerified() async {
        let access = AnchorAccountAccess(mode: .appleSignIn) { .locked() }
        #expect(access.state == .checking)
        #expect(!access.isUnlocked)
        await access.refresh()
        #expect(access.state == .locked())
        #expect(!access.isUnlocked)
    }

    @Test func subsequentAccountLossLocksAnOpenPlanner() async {
        var result: AnchorAccountAccess.State = .unlocked
        let access = AnchorAccountAccess(mode: .iCloud) { result }
        await access.refresh()
        #expect(access.isUnlocked)
        result = .locked()
        await access.refresh(invalidate: true)
        #expect(!access.isUnlocked)
    }

    @Test func aStaleSuccessfulCheckCannotReopenAnInvalidatedPlanner() async {
        let pending = AsyncStream<CheckedContinuation<AnchorAccountAccess.State, Never>>.makeStream()
        let access = AnchorAccountAccess(mode: .appleSignIn) {
            await withCheckedContinuation { pending.continuation.yield($0) }
        }
        var checks = pending.stream.makeAsyncIterator()
        let opening = Task { await access.refresh() }
        let stale = await checks.next()
        let removal = Task { await access.refresh(invalidate: true) }
        let current = await checks.next()
        #expect(access.state == .checking)
        current?.resume(returning: .locked())
        await removal.value
        stale?.resume(returning: .unlocked)
        await opening.value
        #expect(access.state == .locked())
        pending.continuation.finish()
    }
}
