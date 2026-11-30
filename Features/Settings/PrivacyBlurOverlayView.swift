import Observation
import SwiftUI
import UIKit

/// Hosts `PrivacyBlurOverlayView` inside a dedicated high-level `UIWindow` (`windowLevel = .alert + 1`)
/// so that presented SwiftUI `.sheet` modals are also fully blurred and non-interactive when locked
/// or moving into the App Switcher. Safely no-ops when no `UIWindowScene` is attached (e.g. headless tests).
@MainActor
@Observable
public final class JMPrivacyWindowHost {
    public private(set) var isWindowHosted: Bool = false

    private var overlayWindow: UIWindow?
    private var hostingController: UIHostingController<AnyView>?

    public init() {}

    public func update(
        isPresented: Bool,
        appLockManager: AppLockManager,
        colorScheme: ColorScheme?,
        userInterfaceStyle: UIUserInterfaceStyle
    ) {
        guard isPresented else {
            tearDown()
            return
        }

        let rootView = makeRootView(appLockManager: appLockManager, colorScheme: colorScheme)

        if let window = overlayWindow {
            window.windowLevel = .alert + 1
            window.overrideUserInterfaceStyle = userInterfaceStyle
            if let scene = window.windowScene {
                window.frame = scene.coordinateSpace.bounds
            }
            hostingController?.rootView = rootView
            if window.isHidden {
                window.isHidden = false
            }
            if appLockManager.isLocked {
                endEditingInOtherWindows(in: window.windowScene, excluding: window)
                if !window.isKeyWindow {
                    window.makeKeyAndVisible()
                }
            }
            isWindowHosted = true
            return
        }

        guard let scene = resolvedWindowScene() else {
            isWindowHosted = false
            return
        }

        let window = UIWindow(windowScene: scene)
        window.windowLevel = .alert + 1
        window.backgroundColor = .clear
        window.overrideUserInterfaceStyle = userInterfaceStyle
        window.frame = scene.coordinateSpace.bounds

        let controller = UIHostingController(rootView: rootView)
        controller.view.backgroundColor = .clear
        window.rootViewController = controller

        self.overlayWindow = window
        self.hostingController = controller

        if appLockManager.isLocked {
            endEditingInOtherWindows(in: scene, excluding: window)
            window.makeKeyAndVisible()
        } else {
            window.isHidden = false
        }
        isWindowHosted = true
    }

    public func tearDown() {
        if let window = overlayWindow {
            let scene = window.windowScene
            let wasKey = window.isKeyWindow
            window.isHidden = true
            window.rootViewController = nil
            overlayWindow = nil
            hostingController = nil
            if wasKey,
               let fallbackWindow = scene?.windows.first(where: {
                   $0 !== window && !$0.isHidden && $0.windowLevel == .normal
               }) {
                fallbackWindow.makeKey()
            }
        }
        isWindowHosted = false
    }

    private func makeRootView(
        appLockManager: AppLockManager,
        colorScheme: ColorScheme?
    ) -> AnyView {
        AnyView(
            PrivacyBlurOverlayView(appLockManager: appLockManager)
                .preferredColorScheme(colorScheme)
        )
    }

    private func resolvedWindowScene() -> UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        if let active = scenes.first(where: { $0.activationState == .foregroundActive }) {
            return active
        }
        if let inactive = scenes.first(where: { $0.activationState == .foregroundInactive }) {
            return inactive
        }
        return scenes.first
    }

    private func endEditingInOtherWindows(in scene: UIWindowScene?, excluding overlay: UIWindow) {
        guard let scene else { return }
        for window in scene.windows where window !== overlay {
            window.endEditing(true)
        }
    }
}

/// Full-screen privacy shield covering app content when locked or obscured in the App Switcher.
public struct PrivacyBlurOverlayView: View {
    private let appLockManager: AppLockManager

    public init(appLockManager: AppLockManager) {
        self.appLockManager = appLockManager
    }

    public var body: some View {
        ZStack {
            Rectangle()
                .fill(.ultraThinMaterial)
                .ignoresSafeArea()

            Color(.systemBackground)
                .opacity(0.24)
                .ignoresSafeArea()

            if appLockManager.isLocked {
                lockedCard
                    .padding(.horizontal, 24)
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
            } else {
                backgroundShield
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .accessibilityElement(children: appLockManager.isLocked ? .contain : .combine)
        .accessibilityLabel(appLockManager.isLocked ? "JMReader 已锁定" : "隐私保护遮罩")
    }

    // MARK: - Locked Card

    private var lockedCard: some View {
        VStack(spacing: 18) {
            ZStack {
                Circle()
                    .fill(JMDesignTokens.accent.opacity(0.12))
                    .frame(width: 68, height: 68)

                Image(systemName: appLockManager.biometricKind.symbolName)
                    .font(.system(size: 30, weight: .semibold))
                    .foregroundStyle(JMDesignTokens.accent)
            }

            VStack(spacing: 6) {
                Text("JMReader 已锁定")
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.primary)

                Text(lockSubtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            if let errorMessage = appLockManager.authErrorMessage, !errorMessage.isEmpty {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption.weight(.semibold))
                    Text(errorMessage)
                        .font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .foregroundStyle(JMDesignTokens.accent)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    JMDesignTokens.accent.opacity(0.1),
                    in: RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                )
            }

            Button {
                Task {
                    await appLockManager.unlock()
                }
            } label: {
                HStack(spacing: 8) {
                    if appLockManager.isAuthenticating {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white)
                        Text("正在验证...")
                    } else {
                        Image(systemName: appLockManager.biometricKind.symbolName)
                        Text("验证身份解锁")
                    }
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(
                    JMDesignTokens.accent.opacity(appLockManager.isAuthenticating ? 0.65 : 1.0),
                    in: RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                )
            }
            .buttonStyle(.plain)
            .disabled(appLockManager.isAuthenticating)
        }
        .padding(24)
        .frame(maxWidth: 340)
        .background(
            .regularMaterial,
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
        )
        .shadow(color: .black.opacity(0.14), radius: 20, x: 0, y: 10)
    }

    private var lockSubtitle: String {
        switch appLockManager.biometricKind {
        case .faceID, .touchID, .opticID, .passcodeOnly:
            return "请使用 \(appLockManager.biometricKind.displayName) 验证身份后继续阅读"
        case .unavailable:
            return "当前设备未启用密码或生物识别"
        }
    }

    // MARK: - App Switcher Blur Shield

    private var backgroundShield: some View {
        VStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(.regularMaterial)
                    .frame(width: 72, height: 72)
                    .overlay(
                        Circle()
                            .strokeBorder(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
                    )

                Image(systemName: "lock.fill")
                    .font(.system(size: 28, weight: .semibold))
                    .foregroundStyle(.primary.opacity(0.8))
            }

            Text("JMReader")
                .font(.headline)
                .foregroundStyle(.primary)

            Text("隐私保护中")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
