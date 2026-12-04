import CloudKit
import Combine
import Foundation
import Observation
import AnchorCore

#if !os(watchOS)
import AuthenticationServices
import Security
#endif

/// Device access is independent of the CloudKit mirror and has no server account.
@MainActor
@Observable
public final class AnchorAccountAccess {
    public enum Mode {
        case appleSignIn
        case iCloud
    }

    enum State: Equatable {
        case checking
        case locked(String? = nil)
        case unlocked
    }

    public let mode: Mode
    private(set) var state: State = .checking
    public var isUnlocked: Bool { state == .unlocked }

    @ObservationIgnored private var request = UUID()
    @ObservationIgnored private var signingIn = false
    @ObservationIgnored private let check: () async -> State
    @ObservationIgnored private var accountEvents: AnyCancellable?

    public convenience init(mode: Mode) {
        #if !os(watchOS)
        if mode == .appleSignIn {
            self.init(mode: mode, changes: ASAuthorizationAppleIDProvider.credentialRevokedNotification) {
                do {
                    guard let user = try AppleAccessKeychain.read() else { return .locked() }
                    let credential = try await ASAuthorizationAppleIDProvider().credentialState(forUserID: user)
                    return credential == .authorized ? .unlocked : .locked("Sign in again to open Anchor.")
                } catch {
                    return .locked("Apple sign-in couldn’t be verified.")
                }
            }
            return
        }
        #endif
        let container = CKContainer(identifier: AnchorStore.cloudKitIdentifier)
        self.init(mode: mode, changes: .CKAccountChanged) {
            do {
                switch try await container.accountStatus() {
                case .available: return .unlocked
                case .noAccount: return .locked()
                case .restricted: return .locked("This device restricts access to iCloud.")
                default: return .locked("iCloud couldn’t be reached. Try again in a moment.")
                }
            } catch {
                return .locked("iCloud couldn’t be reached. Try again in a moment.")
            }
        }
    }

    init(mode: Mode, changes: Notification.Name? = nil, check: @escaping () async -> State) {
        self.mode = mode
        self.check = check
        if let changes {
            accountEvents = NotificationCenter.default.publisher(for: changes)
                .receive(on: RunLoop.main)
                .sink { [weak self] _ in
                    Task { await self?.refresh(invalidate: true) }
                }
        }
    }

    public func refresh() async {
        await refresh(invalidate: false)
    }

    func refresh(invalidate: Bool) async {
        guard invalidate || !signingIn else { return }
        if invalidate { state = .checking }
        let current = UUID()
        request = current
        let result = await check()
        guard current == request, !Task.isCancelled else { return }
        state = result
    }

    #if DEBUG
    // Only unsigned DebugLocal app shells can opt into test fixtures.
    public static func localDevelopment(mode: Mode, showSignIn: Bool) -> AnchorAccountAccess {
        let state: State = showSignIn ? .locked() : .unlocked
        let access = AnchorAccountAccess(mode: mode) { state }
        access.state = state
        return access
    }
    #endif

    #if !os(watchOS)
    #if os(macOS)
    public static var macMode: Mode {
        guard let task = SecTaskCreateFromSelf(nil),
              SecTaskCopyValueForEntitlement(task, "com.apple.developer.applesignin" as CFString, nil) != nil
        else { return .iCloud }
        return .appleSignIn
    }
    #endif

    func completeSignIn(_ result: Result<ASAuthorization, any Error>) async {
        guard !signingIn else { return }
        signingIn = true
        defer { signingIn = false }
        let current = UUID()
        request = current
        do {
            guard let credential = try result.get().credential as? ASAuthorizationAppleIDCredential else {
                state = .locked("Apple couldn’t verify this sign-in.")
                return
            }
            state = .checking
            if let previous = try AppleAccessKeychain.read(), previous != credential.user {
                state = .locked("Use the Apple Account previously used with Anchor on this device.")
                return
            }
            let authorization = try await ASAuthorizationAppleIDProvider().credentialState(forUserID: credential.user)
            guard current == request else { return }
            guard authorization == .authorized else {
                state = .locked("Apple couldn’t verify this sign-in.")
                return
            }
            try AppleAccessKeychain.bind(to: credential.user)
            state = .unlocked
        } catch {
            guard current == request else { return }
            if (error as? ASAuthorizationError)?.code == .canceled {
                state = .locked()
            } else {
                state = .locked("Apple sign-in couldn’t be completed. Try again.")
            }
        }
    }
    #endif
}

#if !os(watchOS)
private enum AppleAccessKeychain {
    private static var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.significanthobbies.anchor.device-access",
            kSecAttrAccount as String: "apple-user",
            kSecUseDataProtectionKeychain as String: true
        ]
    }

    static func read() throws -> String? {
        var options = query
        options[kSecReturnData as String] = true
        options[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(options as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data,
              let user = String(data: data, encoding: .utf8), !user.isEmpty
        else { throw StorageError.unavailable }
        return user
    }

    static func bind(to user: String) throws {
        if try read() == user { return }
        var item = query
        item[kSecValueData as String] = Data(user.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw StorageError.unavailable }
    }

    private enum StorageError: Error { case unavailable }
}
#endif
