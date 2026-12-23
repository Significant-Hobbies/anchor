#if os(watchOS)
import AnchorCore
import SwiftUI
import WatchKit

/// The wrist uses the same hosted wall-clock timer as Mac, iPhone and MCP.
/// Only focus and capture actions are offered here.
public struct HostedWatchRootView: View {
    @Environment(\.anchorTheme) private var theme
    @Environment(\.scenePhase) private var scenePhase
    let timer: AnchorHostedWatchTimer
    @State private var enrollmentCode = ""
    @State private var confirmDisconnect = false
    @State private var confirmForget = false

    public init(timer: AnchorHostedWatchTimer) { self.timer = timer }

    public var body: some View {
        ZStack {
            theme.canvas.ignoresSafeArea()
            switch timer.state {
            case .ready:
                if let session = timer.snapshot?.session {
                    if timer.isCapturing { HostedWatchCaptureView(timer: timer) }
                    else { HostedWatchSessionView(timer: timer, session: session, disconnect: { confirmDisconnect = true }) }
                } else {
                    HostedWatchStartView(timer: timer, disconnect: { confirmDisconnect = true })
                }
            case .needsEnrollment: enrollment
            case .checking, .unavailable, .retired: statusView
            }
        }
        .task(id: scenePhase == .background) {
            guard scenePhase != .background else { return }
            await timer.restore()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                if !Task.isCancelled, timer.state == .ready { await timer.syncNow() }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { timer.suspend() }
        }
        .confirmationDialog("Disconnect this Watch?", isPresented: $confirmDisconnect, titleVisibility: .visible) {
            Button("Disconnect", role: .destructive) { Task { await timer.revoke(confirmed: true) } }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Other devices keep their hosted access.") }
        .confirmationDialog("Forget retired connection?", isPresented: $confirmForget, titleVisibility: .visible) {
            Button("Forget", role: .destructive) { Task { await timer.forgetRetired(confirmed: true) } }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Saved private captures remain recoverable on this Watch.") }
    }

    private var enrollment: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Space.sm) {
                Text("Connect Watch").font(.headline)
                Text("Add a hosted Anchor device in ChatGPT.")
                    .font(.caption).foregroundStyle(theme.textSecondary)
                SecureField("Setup code", text: $enrollmentCode)
                    .accessibilityIdentifier("anchor.hosted.watch.enrollment")
                Button("Connect") {
                    let code = enrollmentCode.trimmingCharacters(in: .whitespacesAndNewlines)
                    enrollmentCode = ""
                    Task { await timer.enroll(ticket: code, confirmed: true) }
                }.buttonStyle(PrimaryButtonStyle())
                    .disabled(enrollmentCode.trimmingCharacters(in: .whitespacesAndNewlines).count != 64 || timer.isBusy)
                Text("Use your paired iPhone keyboard to enter the setup code.")
                    .font(.caption2).foregroundStyle(theme.textSecondary)
                Text(timer.message).font(.caption2).foregroundStyle(theme.textSecondary)
            }.padding(.horizontal, Space.xs)
        }
    }

    private var statusView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Space.sm) {
                if timer.isBusy { ProgressView() }
                Text(timer.state == .retired ? "Watch disconnected" : "Hosted timer").font(.headline)
                Text(timer.message).font(.caption).foregroundStyle(theme.textSecondary)
                Button("Retry") { Task { await timer.restore() } }.buttonStyle(QuietButtonStyle()).disabled(timer.isBusy)
                if timer.canDisconnect {
                    Button("Disconnect Watch") { confirmDisconnect = true }.buttonStyle(QuietButtonStyle()).disabled(timer.isBusy)
                }
                if timer.state == .retired {
                    Button("Forget connection") { confirmForget = true }.buttonStyle(QuietButtonStyle()).disabled(timer.isBusy)
                }
            }.padding(.horizontal, Space.xs)
        }
    }
}

struct HostedWatchSessionView: View {
    @Environment(\.anchorTheme) private var theme
    let timer: AnchorHostedWatchTimer
    let session: AnchorWatchHostedSession
    let disconnect: () -> Void
    @State private var confirmEnd = false
    @State private var endSnapshot: AnchorWatchHostedTimerSnapshot?

    var body: some View {
        ScrollView {
            VStack(spacing: Space.xs) {
                Text(session.intent.isEmpty ? "Focusing" : session.intent)
                    .font(.system(size: 13, weight: .medium, design: .rounded)).foregroundStyle(theme.textSecondary)
                    .lineLimit(2).multilineTextAlignment(.center)
                TimelineView(.periodic(from: .now, by: 1)) { tick in
                    let open = session.account.isOpenEnded
                    let display = open ? session.account.elapsed(at: tick.date) : session.account.remaining(at: tick.date)
                    FocusRing(fraction: session.account.fraction(at: tick.date), isRunning: session.account.isRunning,
                              isOpenEnded: open) {
                        VStack(spacing: 0) {
                            Text(Format.clock(display)).font(.system(size: 30, weight: .medium, design: .rounded))
                                .monospacedDigit().minimumScaleFactor(0.5).lineLimit(1)
                            Text(session.state == .paused ? "PAUSED" : open ? "ELAPSED" : "LEFT")
                                .font(AnchorTypography.label.weight(.semibold)).tracking(1)
                                .foregroundStyle(theme.textTertiary)
                        }.padding(.horizontal, Space.sm)
                    }.frame(height: 104)
                }
                Button { timer.beginCapture() } label: { Label("Lock", systemImage: "lock.fill") }
                    .buttonStyle(PrimaryButtonStyle())
                Button {
                    Task { if session.state == .paused { await timer.resume() } else { await timer.pause() } }
                } label: {
                    Label(session.state == .paused ? "Resume" : "Pause",
                          systemImage: session.state == .paused ? "play.fill" : "pause.fill")
                }.buttonStyle(QuietButtonStyle())
                Button {
                    endSnapshot = timer.snapshot
                    confirmEnd = endSnapshot?.session?.id == session.id
                } label: { Label("End", systemImage: "stop.fill") }
                    .buttonStyle(QuietButtonStyle())
                Text(timer.message).font(.caption2).foregroundStyle(theme.textSecondary)
                Button("Disconnect Watch", action: disconnect).buttonStyle(QuietButtonStyle())
            }.padding(.horizontal, Space.xs).disabled(timer.isBusy)
        }.confirmationDialog("End this focus session?", isPresented: $confirmEnd, titleVisibility: .visible) {
            Button("End session", role: .destructive) {
                guard let expected = endSnapshot else { return }
                endSnapshot = nil
                Task { await timer.end(expected: expected) }
            }
            Button("Cancel", role: .cancel) {}
        }
    }
}

struct HostedWatchStartView: View {
    @Environment(\.anchorTheme) private var theme
    let timer: AnchorHostedWatchTimer
    let disconnect: () -> Void
    @State private var minutes: Double = 25
    @State private var intent = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Space.xs) {
                Text("Start focus").font(.headline).foregroundStyle(theme.textPrimary)
                HStack {
                    Text("\(Int(minutes))m").font(.system(size: 26, weight: .semibold, design: .rounded))
                        .monospacedDigit().foregroundStyle(theme.accent)
                    Spacer()
                    Image(systemName: "digitalcrown.arrow.clockwise.fill").font(.system(size: 13)).foregroundStyle(theme.textTertiary)
                }.padding(.vertical, Space.xxs).focusable()
                    .digitalCrownRotation($minutes, from: 5, through: 180, by: 5, sensitivity: .low, isContinuous: false)
                if !timer.goals.isEmpty {
                    Text("PICK UP").font(AnchorTypography.label.weight(.semibold)).tracking(1).foregroundStyle(theme.textTertiary)
                    ForEach(timer.goals) { goal in
                        Button {
                            Task { await timer.start(intent: goal.title, minutes: Int(minutes), goal: goal) }
                        } label: {
                            HStack(spacing: Space.xs) {
                                Image(systemName: goal.symbolName).font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(AnchorTheme.tint(goal.tintIndex))
                                Text(goal.title).font(.system(size: 13, weight: .medium)).lineLimit(2)
                                    .multilineTextAlignment(.leading)
                                Spacer(minLength: 0)
                            }.padding(.vertical, Space.xxs).contentShape(.rect)
                        }.buttonStyle(.plain)
                    }
                }
                TextField("Focus intent", text: $intent).font(.system(size: 13))
                Button("Start") {
                    let title = intent
                    Task { await timer.start(intent: title, minutes: Int(minutes)) }
                }.buttonStyle(PrimaryButtonStyle()).disabled(intent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Sync now") { Task { await timer.syncNow() } }.buttonStyle(QuietButtonStyle())
                Text(timer.message).font(.caption2).foregroundStyle(theme.textSecondary)
                Button("Disconnect Watch", action: disconnect).buttonStyle(QuietButtonStyle())
            }.padding(.horizontal, Space.xs).disabled(timer.isBusy)
        }
    }
}

struct HostedWatchCaptureView: View {
    @Environment(\.anchorTheme) private var theme
    let timer: AnchorHostedWatchTimer
    @State private var note = ""
    private static let quickKinds: [DistractionKind] = [.message, .person, .notification, .wanderingThought, .otherWork, .socialFeed]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Space.xs) {
                Text(timer.snapshot?.capturePending == true ? "What pulled you away?" : "What’s pulling at you?")
                    .font(.system(size: 14, weight: .semibold, design: .rounded))
                TextField("Dictate…", text: $note).font(.system(size: 13)).onSubmit(saveTyped)
                if !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Button("Park it", action: saveTyped).buttonStyle(PrimaryButtonStyle())
                }
                ForEach(Self.quickKinds, id: \.self) { kind in
                    Button {
                        Task { _ = await timer.capture(note: kind.label, kind: kind) }
                    } label: {
                        HStack(spacing: Space.xs) {
                            KindGlyph(kind, size: 24)
                            Text(kind.label).font(.system(size: 13, weight: .medium))
                            Spacer(minLength: 0)
                        }.padding(.vertical, 2).contentShape(.rect)
                    }.buttonStyle(.plain)
                }
                Button(timer.snapshot?.capturePending == true ? "Just a break" : "Cancel") {
                    Task { await timer.dismissCapture() }
                }.buttonStyle(QuietButtonStyle())
                Text(timer.message).font(.caption2).foregroundStyle(theme.textSecondary)
            }.padding(.horizontal, Space.xs).disabled(timer.isBusy)
        }
    }

    private func saveTyped() {
        let text = note
        Task { if await timer.capture(note: text) { note = "" } }
    }
}
#endif
