import SwiftUI

#if !os(watchOS)
import AuthenticationServices
#endif
#if os(macOS)
import AppKit
#endif

public struct AnchorAccountGate<Content: View>: View {
    @Environment(\.scenePhase) private var scenePhase
    private let access: AnchorAccountAccess
    private let content: () -> Content

    public init(access: AnchorAccountAccess, @ViewBuilder content: @escaping () -> Content) {
        self.access = access
        self.content = content
    }

    public var body: some View {
        Group {
            if access.isUnlocked {
                content()
            } else {
                AnchorSignInScreen(access: access)
                    .anchorTheme()
                    .preferredColorScheme(.dark)
            }
        }
        .task(id: scenePhase) {
            if scenePhase == .active { await access.refresh() }
        }
    }
}

struct AnchorSignInScreen: View {
    @Environment(\.anchorTheme) private var theme
    let access: AnchorAccountAccess

    var body: some View {
        GeometryReader { viewport in
            ScrollView {
                VStack(spacing: Space.md) {
                    #if !os(watchOS)
                    Image("TodayDoodle")
                        .resizable()
                        .scaledToFit()
                        .frame(maxHeight: 108)
                        .accessibilityHidden(true)
                    #endif

                    Text("Sign in to Anchor")
                        .font(.title2.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("anchor.account.required")
                    Text(instructions)
                        .font(.subheadline)
                        .foregroundStyle(theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    actions
                }
                .multilineTextAlignment(.center)
                .foregroundStyle(theme.textPrimary)
                .frame(maxWidth: 340)
                .padding(Space.lg)
                .frame(maxWidth: .infinity, minHeight: viewport.size.height)
            }
        }
        .background(theme.canvas.ignoresSafeArea())
    }

    private var instructions: String {
        if access.mode == .appleSignIn {
            return "Use your Apple Account to open your planner. Your data syncs privately through iCloud."
        }
        #if os(watchOS)
        return "Sign in to iCloud on your paired iPhone to use Anchor on your watch."
        #else
        return "Sign in to your Apple Account in System Settings to open your planner."
        #endif
    }

    @ViewBuilder
    private var actions: some View {
        switch access.state {
        case .checking:
            ProgressView().accessibilityLabel("Checking Apple Account")
        case .locked(let message):
            if let message {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(theme.caution)
                    .fixedSize(horizontal: false, vertical: true)
            }
            #if !os(watchOS)
            if access.mode == .appleSignIn {
                SignInWithAppleButton(.signIn) { _ in
                    // Anchor needs only Apple’s opaque user identifier.
                } onCompletion: { result in
                    Task { await access.completeSignIn(result) }
                }
                .signInWithAppleButtonStyle(theme.isDark ? .white : .black)
                .frame(maxWidth: 300)
                .frame(height: 46)
                .accessibilityIdentifier("anchor.account.apple-sign-in")
            } else {
                iCloudActions
            }
            #else
            iCloudActions
            #endif
        case .unlocked:
            EmptyView()
        }
    }

    private var iCloudActions: some View {
        VStack(spacing: Space.xs) {
            #if os(macOS)
            if let settings = URL(string: "x-apple.systempreferences:com.apple.preferences.AppleIDPrefPane") {
                Button("Open System Settings") { NSWorkspace.shared.open(settings) }
                    .buttonStyle(.borderedProminent)
            }
            #endif
            Button("Check again") { Task { await access.refresh() } }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("anchor.account.retry")
        }
    }
}
