import Foundation
import LocalAuthentication
import Observation
import SwiftUI

/// Supported device owner authentication methods reported by `LocalAuthentication`.
public enum JMBiometricKind: String, Sendable, Equatable, CaseIterable {
    case faceID
    case touchID
    case opticID
    case passcodeOnly
    case unavailable

    public var displayName: String {
        switch self {
        case .faceID:
            return "Face ID"
        case .touchID:
            return "Touch ID"
        case .opticID:
            return "Optic ID"
        case .passcodeOnly:
            return "设备密码"
        case .unavailable:
            return "不可用"
        }
    }

    public var symbolName: String {
        switch self {
        case .faceID:
            return "faceid"
        case .touchID:
            return "touchid"
        case .opticID:
            return "opticid"
        case .passcodeOnly:
            return "lock.shield.fill"
        case .unavailable:
            return "lock.slash"
        }
    }
}

/// Abstraction over `LAContext` to enable deterministic unit testing of `AppLockManager`.
public protocol JMLocalAuthEvaluating: Sendable {
    func availableBiometricKind() -> JMBiometricKind
    func canEvaluateDeviceOwnerAuth() -> (allowed: Bool, errorMessage: String?)
    func evaluateDeviceOwnerAuth(reason: String) async throws -> Bool
}

/// Production evaluator backed by `LocalAuthentication` (`LAPolicy.deviceOwnerAuthentication`).
public struct SystemLocalAuthEvaluator: JMLocalAuthEvaluating {
    public init() {}

    public func availableBiometricKind() -> JMBiometricKind {
        let context = LAContext()
        var authError: NSError?
        let allowed = context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &authError)
        guard allowed else {
            return .unavailable
        }

        switch context.biometryType {
        case .faceID:
            return .faceID
        case .touchID:
            return .touchID
        case .opticID:
            return .opticID
        case .none:
            return .passcodeOnly
        @unknown default:
            return .passcodeOnly
        }
    }

    public func canEvaluateDeviceOwnerAuth() -> (allowed: Bool, errorMessage: String?) {
        let context = LAContext()
        var authError: NSError?
        let allowed = context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &authError)
        if allowed {
            return (true, nil)
        }
        let message = authError.map { Self.describeError($0) }
            ?? "当前设备未启用密码或生物识别，无法使用应用锁。"
        return (false, message)
    }

    public func evaluateDeviceOwnerAuth(reason: String) async throws -> Bool {
        let context = LAContext()
        context.localizedCancelTitle = "取消"
        return try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
    }

    internal static func describeError(_ error: Error) -> String {
        if let laError = error as? LAError {
            switch laError.code {
            case .userCancel, .appCancel, .systemCancel:
                return "已取消身份验证，请点击按钮重试。"
            case .authenticationFailed:
                return "身份验证未通过，请重试。"
            case .passcodeNotSet:
                return "系统未设置设备锁屏密码，无法启用应用锁。"
            case .biometryNotAvailable:
                return "当前设备不支持生物识别，请检查系统设置。"
            case .biometryNotEnrolled:
                return "设备尚未录入面容或指纹，且未检测到可用生物识别。"
            case .biometryLockout:
                return "生物识别已被锁定，请使用设备密码解锁。"
            case .userFallback:
                return "请使用设备密码完成验证。"
            default:
                break
            }
        }
        let localized = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        return localized.isEmpty ? "身份验证失败，请重试。" : localized
    }
}

/// Manages app-lock authentication, background snapshot blur shielding, and scene lifecycle transitions.
@MainActor
@Observable
public final class AppLockManager {
    public static let appLockEnabledKey = "jmreader.privacy.app_lock_enabled"
    public static let backgroundBlurEnabledKey = "jmreader.privacy.background_blur_enabled"

    public private(set) var isAppLockEnabled: Bool
    public var isBackgroundBlurEnabled: Bool {
        didSet {
            userDefaults.set(isBackgroundBlurEnabled, forKey: Self.backgroundBlurEnabledKey)
        }
    }
    public private(set) var isLocked: Bool
    public private(set) var isAuthenticating: Bool = false
    public private(set) var authErrorMessage: String? = nil
    public private(set) var biometricKind: JMBiometricKind
    public private(set) var availabilityErrorMessage: String? = nil

    private let userDefaults: UserDefaults
    private let evaluator: any JMLocalAuthEvaluating
    private var hasAttemptedAutoUnlockThisActivation: Bool = false
    private var lockGeneration: Int = 0
    private var autoUnlockTask: Task<Void, Never>?

    public init(
        userDefaults: UserDefaults = .standard,
        evaluator: any JMLocalAuthEvaluating = SystemLocalAuthEvaluator()
    ) {
        self.userDefaults = userDefaults
        self.evaluator = evaluator

        let lockEnabled = userDefaults.bool(forKey: Self.appLockEnabledKey)
        let blurEnabled = userDefaults.bool(forKey: Self.backgroundBlurEnabledKey)

        self.isAppLockEnabled = lockEnabled
        self.isBackgroundBlurEnabled = blurEnabled
        self.isLocked = lockEnabled
        self.biometricKind = evaluator.availableBiometricKind()

        let capability = evaluator.canEvaluateDeviceOwnerAuth()
        self.availabilityErrorMessage = capability.allowed ? nil : capability.errorMessage
    }

    public func refreshBiometricStatus() {
        biometricKind = evaluator.availableBiometricKind()
        let capability = evaluator.canEvaluateDeviceOwnerAuth()
        availabilityErrorMessage = capability.allowed ? nil : capability.errorMessage
    }

    /// Verifies device-owner identity before enabling or disabling app lock.
    @discardableResult
    public func setAppLockEnabled(_ enabled: Bool) async -> Bool {
        refreshBiometricStatus()

        if enabled == isAppLockEnabled {
            authErrorMessage = nil
            return true
        }

        let capability = evaluator.canEvaluateDeviceOwnerAuth()
        guard capability.allowed else {
            let message = capability.errorMessage ?? "当前设备未设置密码或生物识别，无法使用应用锁。"
            availabilityErrorMessage = message
            authErrorMessage = message
            return false
        }

        guard !isAuthenticating else {
            return false
        }

        isAuthenticating = true
        authErrorMessage = nil
        defer { isAuthenticating = false }

        let reason = enabled
            ? "验证身份以开启 JMReader 应用锁"
            : "验证身份以关闭 JMReader 应用锁"

        do {
            let verified = try await evaluator.evaluateDeviceOwnerAuth(reason: reason)
            guard verified else {
                authErrorMessage = "身份验证未通过，未更改应用锁设置。"
                return false
            }

            isAppLockEnabled = enabled
            userDefaults.set(enabled, forKey: Self.appLockEnabledKey)

            if enabled {
                if userDefaults.object(forKey: Self.backgroundBlurEnabledKey) == nil {
                    isBackgroundBlurEnabled = true
                }
                isLocked = false
                hasAttemptedAutoUnlockThisActivation = true
            } else {
                isLocked = false
                hasAttemptedAutoUnlockThisActivation = false
            }
            authErrorMessage = nil
            return true
        } catch {
            authErrorMessage = SystemLocalAuthEvaluator.describeError(error)
            return false
        }
    }

    /// Immediately locks the application UI behind the privacy shield.
    public func lockNow() {
        autoUnlockTask?.cancel()
        autoUnlockTask = nil
        lockGeneration += 1
        authErrorMessage = nil
        isLocked = true
        hasAttemptedAutoUnlockThisActivation = true
    }

    /// Prompts the user to authenticate and unlocks the app on success.
    @discardableResult
    public func unlock(reason: String = "解锁 JMReader 以继续阅读") async -> Bool {
        refreshBiometricStatus()

        guard !isAuthenticating else {
            return false
        }

        let capability = evaluator.canEvaluateDeviceOwnerAuth()
        guard capability.allowed else {
            let message = capability.errorMessage ?? "当前设备未设置密码或生物识别，无法完成验证。"
            availabilityErrorMessage = message
            authErrorMessage = message
            return false
        }

        let generation = lockGeneration
        isAuthenticating = true
        authErrorMessage = nil
        defer { isAuthenticating = false }

        do {
            let verified = try await evaluator.evaluateDeviceOwnerAuth(reason: reason)
            guard !Task.isCancelled, generation == lockGeneration else {
                return false
            }

            if verified {
                isLocked = false
                authErrorMessage = nil
                return true
            } else {
                isLocked = true
                authErrorMessage = "身份验证未通过，请重试。"
                return false
            }
        } catch {
            guard !Task.isCancelled, generation == lockGeneration else {
                return false
            }
            isLocked = true
            authErrorMessage = SystemLocalAuthEvaluator.describeError(error)
            return false
        }
    }

    /// Responds to SwiftUI `ScenePhase` updates without locking on `.inactive` (prevents Face ID loops).
    public func handleScenePhaseChange(to phase: ScenePhase) {
        switch phase {
        case .background:
            autoUnlockTask?.cancel()
            autoUnlockTask = nil
            hasAttemptedAutoUnlockThisActivation = false
            if isAppLockEnabled {
                lockGeneration += 1
                isLocked = true
                authErrorMessage = nil
            }
        case .active:
            refreshBiometricStatus()
            if isLocked && !isAuthenticating && !hasAttemptedAutoUnlockThisActivation {
                hasAttemptedAutoUnlockThisActivation = true
                autoUnlockTask?.cancel()
                autoUnlockTask = Task { @MainActor [weak self] in
                    guard let self, !Task.isCancelled else { return }
                    _ = await self.unlock()
                }
            }
        case .inactive:
            // Do NOT lock on `.inactive`: iOS moves to `.inactive` while presenting the Face ID sheet,
            // so locking here would re-trigger authentication in an infinite loop on dismissal.
            break
        @unknown default:
            break
        }
    }

    /// Determines whether the Gaussian blur / lock shield should cover app content.
    public func shouldShowBlurOverlay(for scenePhase: ScenePhase) -> Bool {
        isLocked || (isBackgroundBlurEnabled && scenePhase != .active && !isAuthenticating)
    }
}
