#if !os(watchOS)
import SwiftUI
#if os(macOS)
import AppKit
#endif

struct InlineEntryEditor: View {
    @Environment(\.anchorTheme) private var theme
    @FocusState private var focused: Bool
    let seed: EditorSeed
    let compact: Bool
    private var prompt: String {
        if compact { return seed.column == .done ? "Activity" : "Plan title" }
        return seed.column == .done ? "What happened?" : "What will you do?"
    }
    @Binding var title: String
    let error: String?
    let save: () -> Void
    let cancel: () -> Void
    let options: (String) -> Void

    #if os(macOS)
    private let actionSize: CGFloat = 24
    #else
    private let actionSize: CGFloat = 44
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if compact {
                titleField
                HStack(spacing: Space.xxs) { controls }
            } else {
                HStack(spacing: Space.xs) { titleField; controls }
            }
            Text("\(seed.start.formatted(date: .omitted, time: .shortened)) – \(seed.start.addingTimeInterval(Double(seed.minutes * 60)).formatted(date: .omitted, time: .shortened))")
                .font(.caption.monospacedDigit())
                .foregroundStyle(theme.textSecondary)
            if let error {
                Text(error).font(.caption).foregroundStyle(theme.negative)
            } else if seed.dayIsFull {
                Text("Overlaps your schedule").font(.caption).foregroundStyle(theme.caution)
            }
        }
        .padding(.horizontal, Space.sm)
        .padding(.vertical, Space.xs)
        .buttonStyle(.borderless)
        .foregroundStyle(theme.textPrimary)
        .background(theme.surfaceRaised, in: .rect(cornerRadius: Radius.sm))
        .overlay(alignment: .leading) { Capsule().fill(theme.accent).frame(width: 3).padding(.vertical, 4) }
        .overlay { RoundedRectangle(cornerRadius: Radius.sm).strokeBorder(theme.accent.opacity(0.6)) }
        #if !os(macOS)
        .task(id: seed.id) { await Task.yield(); focused = true }
        #endif
    }

    @ViewBuilder private var titleField: some View {
        #if os(macOS)
        MacEntryTitleField(prompt: prompt, title: $title, save: save, cancel: cancel)
            .frame(minHeight: 22)
            .accessibilityLabel(seed.column == .done ? "What happened?" : "What will you do?")
        #else
        TextField(prompt, text: $title)
            .accessibilityLabel(seed.column == .done ? "What happened?" : "What will you do?")
            .textFieldStyle(.plain)
            .font(.subheadline.weight(.semibold))
            .focused($focused)
            .submitLabel(.done)
            .onSubmit(save)
        #endif
    }

    @ViewBuilder private var controls: some View {
        Button(action: save) { actionIcon("checkmark") }
            .accessibilityLabel("Save")
            .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        Menu {
            Button(seed.column == .scheduled ? "More options…" : "Log with details…") { options(title) }
                .accessibilityIdentifier(seed.column == .done ? "anchor.today.log-time" : "anchor.plan.more-options")
            Button("Cancel", action: cancel)
        } label: { actionIcon("ellipsis.circle") }
        #if os(macOS)
        .menuStyle(.borderlessButton)
        #endif
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("Entry actions")
        .accessibilityIdentifier("anchor.plan.entry-actions")
    }

    private func actionIcon(_ name: String) -> some View {
        Image(systemName: name)
            .frame(width: actionSize, height: actionSize)
            .contentShape(Rectangle())
    }
}
#if os(macOS)
/// AppKit's field editor receives Escape before the enclosing SwiftUI view.
private struct MacEntryTitleField: NSViewRepresentable {
    let prompt: String
    @Binding var title: String
    let save: () -> Void
    let cancel: () -> Void

    final class TitleField: NSTextField {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, self.window === window else { return }
                window.makeFirstResponder(self)
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> TitleField {
        let field = TitleField()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.placeholderString = prompt
        field.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: TitleField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != title { field.stringValue = title }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: MacEntryTitleField
        init(_ parent: MacEntryTitleField) { self.parent = parent }
        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSTextField { parent.title = field.stringValue }
        }
        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            switch command {
            case #selector(NSResponder.cancelOperation(_:)):
                parent.cancel()
            case #selector(NSResponder.insertNewline(_:)):
                guard !textView.hasMarkedText() else { return false }
                parent.title = textView.string
                parent.save()
            default:
                return false
            }
            return true
        }
    }
}
#endif
#endif
