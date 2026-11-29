#if os(macOS)
import AnchorCore
import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct DiagnosticsSettings: View {
    @Environment(\.anchorTheme) private var theme
    @State private var exportStatus: String?
    @State private var exporting = false

    var body: some View {
        VStack(alignment: .leading, spacing: Space.md) {
            VStack(alignment: .leading, spacing: Space.xxs) {
                Text("Diagnostic report").font(.headline)
                Text("Includes recent save and refresh timings and any crash and hang summaries macOS has delivered. Planner text stays out of the report.")
                    .font(.subheadline)
                    .foregroundStyle(theme.textSecondary)
            }
            Button("Export Diagnostics…", action: export)
                .buttonStyle(QuietButtonStyle(expands: false))
                .disabled(exporting)
                .accessibilityIdentifier("anchor.diagnostics.export")
            if let exportStatus { Text(exportStatus).font(.footnote) }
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
