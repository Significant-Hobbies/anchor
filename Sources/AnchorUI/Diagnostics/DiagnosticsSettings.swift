#if os(macOS)
import AnchorCore
import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct DiagnosticsSettings: View {
    @Environment(\.anchorTheme) private var theme
    @ObservedObject private var recorder = WindowRecorder.shared
    @State private var exportStatus: String?
    @State private var exporting = false

    var body: some View {
        VStack(alignment: .leading, spacing: Space.lg) {
            VStack(alignment: .leading, spacing: Space.xs) {
                Text("Diagnostic report").font(.headline)
                Text("Includes recent save and refresh timings and any crash and hang summaries macOS has delivered. Planner text stays out of the report.")
                    .font(.subheadline)
                    .foregroundStyle(theme.textSecondary)
                Button("Export Diagnostics…", action: export)
                    .buttonStyle(QuietButtonStyle(expands: false))
                    .disabled(exporting)
                    .accessibilityIdentifier("anchor.diagnostics.export")
                if let exportStatus { Text(exportStatus).font(.footnote) }
            }
            Divider()
            VStack(alignment: .leading, spacing: Space.xs) {
                Text("Window recording").font(.headline)
                Text("Choose an Anchor window to record. The clip can show planner content. Save it locally when you finish.")
                    .font(.subheadline)
                    .foregroundStyle(theme.textSecondary)
                if recorder.hasClip {
                    HStack {
                        Button("Save Recording…", action: recorder.saveClip)
                        Button("Discard", action: recorder.discardClip)
                    }
                    .disabled(recorder.isSaving)
                } else {
                    switch recorder.phase {
                    case .idle:
                        Button("Record Anchor Window…", action: recorder.chooseWindow)
                            .buttonStyle(QuietButtonStyle(expands: false))
                            .accessibilityIdentifier("anchor.diagnostics.record")
                    case .choosing:
                        HStack {
                            Text("Select the window in the macOS picker.").font(.footnote)
                            Button("Cancel", action: recorder.cancelSelection)
                        }
                    case .starting:
                        Text("Starting recording…").font(.footnote)
                    case .recording:
                        Button("Stop Recording", action: recorder.stop)
                            .buttonStyle(QuietButtonStyle(expands: false))
                        Text("You can also stop from the Diagnostics menu.").font(.footnote)
                    case .stopping:
                        Text("Finishing recording…").font(.footnote)
                    }
                }
                if let message = recorder.message { Text(message).font(.footnote) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func export() {
        guard !exporting else { return }
        exporting = true
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "Anchor diagnostics.json"
        panel.begin { response in
            exporting = false
            guard response == .OK, let destination = panel.url else { return }
            do {
                try AnchorDiagnostics.shared.export().write(to: destination, options: .atomic)
                exportStatus = "Diagnostic report saved."
            } catch {
                exportStatus = "Couldn’t save the diagnostic report."
            }
        }
    }
}
#endif
