#if !os(watchOS)
import AnchorCore
import Foundation

/// Track the lifetime of a native capture presentation's state. A view that is
/// temporarily hidden may retain its draft; only destruction or explicit local
/// clearing removes the guard. No draft content is stored here.
@MainActor
final class CaptureDraftPresence {
    private let id = UUID()
    private weak var controller: FocusController?

    init(controller: FocusController) { self.controller = controller }

    func update(hasContent: Bool) {
        controller?.reportCaptureDraft(id, hasContent: hasContent)
    }

    isolated deinit {
        controller?.reportCaptureDraft(id, hasContent: false)
    }
}
#endif
