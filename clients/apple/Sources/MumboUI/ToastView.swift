import MumboCore
import SwiftUI
#if os(iOS)
import UIKit
#endif

/// Cross-platform glass banner toast migrated from NeoMumble's `ToastView.swift`.
public struct ToastView: View {
    public let toast: MumboToast
    public let onAction: ((MumboToastAction) -> Void)?

    private let cornerRadius: CGFloat = 24

    private var maxBannerWidth: CGFloat {
        #if os(macOS)
        return 620
        #elseif os(iOS)
        return UIDevice.current.userInterfaceIdiom == .pad ? 620 : .infinity
        #else
        return .infinity
        #endif
    }

    public init(toast: MumboToast, onAction: ((MumboToastAction) -> Void)? = nil) {
        self.toast = toast
        self.onAction = onAction
    }

    public var body: some View {
        HStack(spacing: 10) {
            Image(systemName: iconName)
                .foregroundStyle(iconColor)
                .font(.system(size: 16, weight: .semibold))

            Text(l10n(toast.message))
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.primary)
                .multilineTextAlignment(.leading)

            if let action = toast.action,
               let actionLabel = toast.actionLabel,
               let onAction {
                Button(l10n(actionLabel)) {
                    onAction(action)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .accessibilityLabel(l10n(actionLabel))
            }
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 16)
        .modifier(ToastGlassCapsuleModifier())
        .frame(maxWidth: maxBannerWidth)
        .contentShape(Capsule())
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }

    private func l10n(_ key: String) -> String {
        NSLocalizedString(
            key,
            tableName: nil,
            bundle: MumboAssets.localizationBundle,
            value: key,
            comment: ""
        )
    }

    private var iconName: String {
        switch toast.type {
        case .error: return "exclamationmark.triangle.fill"
        case .success: return "checkmark.circle.fill"
        case .info: return "info.circle.fill"
        }
    }

    private var iconColor: Color {
        switch toast.type {
        case .error: return .red
        case .success: return .green
        case .info: return .blue
        }
    }
}

private struct ToastGlassCapsuleModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, macOS 26.0, *) {
            content
                .glassEffect(.regular.interactive(), in: Capsule())
                .shadow(
                    color: colorScheme == .light ? .black.opacity(0.14) : .black.opacity(0.30),
                    radius: 14,
                    x: 0,
                    y: 4
                )
        } else {
            fallbackBody(content)
        }
        #else
        fallbackBody(content)
        #endif
    }

    private func fallbackBody(_ content: Content) -> some View {
        content
            .background(.regularMaterial, in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.14), radius: 12, x: 0, y: 4)
    }
}
