#if os(macOS)
import AnchorCore
import Foundation
import Testing
@testable import AnchorUI

@Suite("Native capture draft lifetime")
@MainActor
struct CaptureDraftPresenceTests {
    @Test("A destroyed presentation releases only its own draft guard")
    func releasedPresentation() async throws {
        let container = try AnchorStore.makeContainer(kind: .inMemory)
        let controller = FocusController(context: container.mainContext)
        _ = controller.start(goal: nil, intent: "Fixture", minutes: 25)
        controller.beginManualCapture()
        var first: CaptureDraftPresence? = CaptureDraftPresence(controller: controller)
        let second = CaptureDraftPresence(controller: controller)
        first?.update(hasContent: true)
        second.update(hasContent: true)
        first = nil
        #expect(controller.hasCaptureDraft)
        second.update(hasContent: false)
        for _ in 0..<100 where controller.hasCaptureDraft { await Task.yield() }
        #expect(!controller.hasCaptureDraft)
        controller.dismissCapture()
        #expect(controller.end())
    }
}
#endif
