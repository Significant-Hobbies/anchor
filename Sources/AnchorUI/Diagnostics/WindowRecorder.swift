#if os(macOS)
import AppKit
@preconcurrency import ScreenCaptureKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class WindowRecorder: NSObject, ObservableObject {
    enum Phase {
        case idle, choosing, starting, recording, stopping
    }

    static let shared = WindowRecorder()
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var message: String?
    @Published private(set) var hasClip = false
    @Published private(set) var isSaving = false

    private var stream: SCStream?
    private var output: SCRecordingOutput?
    private var clipURL: URL?

    func chooseWindow() {
        guard phase == .idle, !hasClip else { return }
        message = nil
        phase = .choosing
        let picker = SCContentSharingPicker.shared
        var configuration = SCContentSharingPickerConfiguration()
        configuration.allowedPickerModes = [.singleWindow]
        configuration.allowsChangingSelectedContent = false
        picker.defaultConfiguration = configuration
        picker.maximumStreamCount = 1
        picker.add(self)
        picker.isActive = true
        picker.present(using: .window)
    }

    func cancelSelection() {
        if phase == .choosing { finish(message: nil) }
    }

    private func begin(_ filter: SCContentFilter) async {
        guard phase == .choosing else { return }
        let windows = filter.includedWindows
        guard filter.style == .window, windows.count == 1,
              windows.first?.owningApplication?.processID == ProcessInfo.processInfo.processIdentifier else {
            finish(message: "Choose an Anchor window to record.")
            return
        }
        guard filter.contentRect.width > 0, filter.contentRect.height > 0 else {
            finish(message: "Open an Anchor window and try again.")
            return
        }

        phase = .starting
        let configuration = SCStreamConfiguration()
        let scale = min(2, 1600 / max(filter.contentRect.width, filter.contentRect.height))
        configuration.width = max(2, Int(filter.contentRect.width * scale) / 2 * 2)
        configuration.height = max(2, Int(filter.contentRect.height * scale) / 2 * 2)
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 15)
        configuration.capturesAudio = false
        configuration.captureMicrophone = false

        let url = URL.temporaryDirectory.appending(path: "Anchor-\(UUID().uuidString).mp4")
        clipURL = url
        let recording = SCRecordingOutputConfiguration()
        recording.outputURL = url
        recording.outputFileType = .mp4
        let output = SCRecordingOutput(configuration: recording, delegate: self)
        self.output = output
        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        self.stream = stream
        do {
            try stream.addRecordingOutput(output)
            try await stream.startCapture()
        } catch {
            guard self.stream === stream else { return }
            finish(message: "Couldn’t start the window recording.")
        }
    }

    func stop() {
        guard phase == .recording, let stream else { return }
        phase = .stopping
        Task {
            do { try await stream.stopCapture() }
            catch {
                guard self.stream === stream else { return }
                finish(message: "The recording stopped unexpectedly.")
            }
        }
    }

    func saveClip() {
        guard hasClip, !isSaving, let clipURL else { return }
        isSaving = true
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.mpeg4Movie]
        panel.nameFieldStringValue = "Anchor recording.mp4"
        panel.begin { [weak self] response in
            guard let self else { return }
            isSaving = false
            guard response == .OK, let destination = panel.url else { return }
            do {
                let data = try Data(contentsOf: clipURL, options: .mappedIfSafe)
                try data.write(to: destination, options: .atomic)
                discardClip()
                message = "Recording saved."
            } catch {
                message = "Couldn’t save the recording. Try another location."
            }
        }
    }

    func discardClip() {
        guard hasClip, !isSaving else { return }
        removeTemporaryClip()
        message = nil
    }

    private func removeTemporaryClip() {
        if let clipURL { try? FileManager.default.removeItem(at: clipURL) }
        clipURL = nil
        hasClip = false
    }

    private func finish(message: String?, keepClip: Bool = false) {
        let picker = SCContentSharingPicker.shared
        picker.remove(self)
        picker.isActive = false
        stream = nil
        output = nil
        phase = .idle
        if keepClip {
            hasClip = true
        } else {
            removeTemporaryClip()
        }
        self.message = message
    }
}

extension WindowRecorder: SCContentSharingPickerObserver {
    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        Task { @MainActor in
            if phase == .choosing { finish(message: nil) }
        }
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
        guard stream == nil else { return }
        Task { await self.begin(filter) }
    }

    nonisolated func contentSharingPickerStartDidFailWithError(_ error: any Error) {
        Task { @MainActor in
            if phase == .choosing { finish(message: "Couldn’t open the window picker.") }
        }
    }
}

extension WindowRecorder: SCStreamDelegate {
    nonisolated func stream(_ stream: SCStream, didStopWithError error: any Error) {
        Task { @MainActor in
            guard self.stream === stream else { return }
            finish(message: "The recording was interrupted.")
        }
    }
}

extension WindowRecorder: SCRecordingOutputDelegate {
    nonisolated func recordingOutputDidStartRecording(_ recordingOutput: SCRecordingOutput) {
        Task { @MainActor in
            if output === recordingOutput, phase == .starting { phase = .recording }
        }
    }

    nonisolated func recordingOutput(_ recordingOutput: SCRecordingOutput, didFailWithError error: any Error) {
        Task { @MainActor in
            guard output === recordingOutput else { return }
            let activeStream = stream
            finish(message: "Couldn’t finish the window recording.")
            try? await activeStream?.stopCapture()
        }
    }

    nonisolated func recordingOutputDidFinishRecording(_ recordingOutput: SCRecordingOutput) {
        Task { @MainActor in
            guard output === recordingOutput else { return }
            let activeStream = phase == .stopping ? nil : stream
            finish(message: "Recording ready to save.", keepClip: true)
            try? await activeStream?.stopCapture()
        }
    }
}

public struct AnchorRecordingCommands: Commands {
    @ObservedObject private var recorder = WindowRecorder.shared

    public init() {}

    public var body: some Commands {
        CommandMenu("Diagnostics") {
            Button("Stop Anchor Recording", action: recorder.stop)
                .disabled(recorder.phase != .recording)
            Button("Save Anchor Recording…", action: recorder.saveClip)
                .disabled(!recorder.hasClip || recorder.isSaving)
        }
    }
}
#endif
