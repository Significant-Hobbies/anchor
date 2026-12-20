#if os(macOS)
import AnchorCore
import Foundation
import Testing
@testable import AnchorUI

@Suite("Native capture draft lifetime")
@MainActor
struct CaptureDraftPresenceTests {
    @Test("A destroyed presentation releases only its own draft guard")
    func releasedPresentation() throws {
        let container = try AnchorStore.makeContainer(kind: .inMemory)
        let controller = FocusController(context: container.mainContext)
        controller.isCapturing = true
        var first: CaptureDraftPresence? = CaptureDraftPresence(controller: controller)
        let second = CaptureDraftPresence(controller: controller)
        first?.update(hasContent: true)
        second.update(hasContent: true)
        first = nil
        #expect(controller.hasCaptureDraft)
        second.update(hasContent: false)
        #expect(!controller.hasCaptureDraft)
        controller.dismissCapture()
    }
}
#endif
