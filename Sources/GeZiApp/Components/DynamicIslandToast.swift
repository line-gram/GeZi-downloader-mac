import SwiftUI

public enum ToastTone: Sendable {
    case info
    case success
    case warning
    case error

    var iconName: String {
        switch self {
        case .info: return "info.circle.fill"
        case .success: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .error: return "xmark.octagon.fill"
        }
    }

    var accentColor: Color {
        switch self {
        case .info: return GeZiTheme.primary
        case .success: return GeZiTheme.success
        case .warning: return GeZiTheme.warning
        case .error: return GeZiTheme.danger
        }
    }
}

public struct ToastMessage: Identifiable, Equatable, Sendable {
    public let id = UUID()
    public let text: String
    public let tone: ToastTone
}

public struct DynamicIslandToast: View {
    let message: ToastMessage?
    let onDismiss: () -> Void

    public var body: some View {
        Group {
            if let message {
                HStack(spacing: 8) {
                    Image(systemName: message.tone.iconName)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(message.tone.accentColor)
                    Text(message.text)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(GeZiTheme.textPrimary)
                        .lineLimit(2)
                    Button(action: onDismiss) {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(GeZiTheme.textTertiary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(
                    Capsule()
                        .fill(GeZiTheme.dialogBg)
                        .shadow(color: .black.opacity(0.14), radius: 12, y: 4)
                )
                .overlay(
                    Capsule()
                        .stroke(GeZiTheme.border, lineWidth: 1)
                )
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.28, dampingFraction: 0.82), value: message?.id)
    }
}
