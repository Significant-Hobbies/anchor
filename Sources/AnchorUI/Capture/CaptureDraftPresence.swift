#if !os(watchOS)
import AnchorCore
import Foundation

/// Track the lifetime of a native capture presentation's state. A view that is
/// temporarily hidden may retain its draft; only destruction or explicit local
/// clearing removes the guard. No draft content is stored here.
final class CaptureDraftPresence {
    private let id = UUID()
    private let controller: FocusController

    init(controller: FocusController) { self.controller = controller }

    @MainActor func update(hasContent: Bool) {
        controller.reportCaptureDraft(id, hasContent: hasContent)
    }

    deinit {
        let id = id
        let controller = controller
        Task { @MainActor in controller.reportCaptureDraft(id, hasContent: false) }
    }
}
#endif
