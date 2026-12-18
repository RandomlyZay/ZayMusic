import SwiftUI
import UIKit

@MainActor final class Toasts: ObservableObject {
    enum Style {
        case success, info, error

        var symbol: String {
            switch self {
            case .success: return "checkmark.circle.fill"
            case .info: return "info.circle"
            case .error: return "exclamationmark.triangle.fill"
            }
        }

        var color: Color {
            switch self {
            case .success: return Theme.accent
            case .info: return .secondary
            case .error: return .orange
            }
        }
    }

    struct Message: Identifiable {
        let id = UUID()
        let text: String
        let style: Style
        let undo: (() -> Void)?
    }

    @Published private(set) var message: Message?
    private var timer: Task<Void, Never>?

    func show(_ text: String, style: Style, undo: (() -> Void)? = nil) {
        if style == .error {
            ReportLog.shared.recordError(text, type: "error", stack: Thread.callStackSymbols)
        }
        timer?.cancel()
        let toast = Message(text: text, style: style, undo: undo)
        message = toast
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        UIAccessibility.post(notification: .announcement, argument: text)
        let id = toast.id
        let duration: Duration = .seconds(undo != nil || style == .error ? 6 : 3)
        timer = Task { [weak self] in
            do { try await Task.sleep(for: duration) } catch { return }
            guard self?.message?.id == id else { return }
            self?.dismiss()
        }
    }

    func dismiss() {
        timer?.cancel()
        timer = nil
        message = nil
    }
}

private struct ToastBanner: View {
    @EnvironmentObject private var toasts: Toasts
    let message: Toasts.Message

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: message.style.symbol)
                .foregroundStyle(message.style.color)
                .accessibilityHidden(true)
            Text(message.text)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("toast-message")
            if let undo = message.undo {
                Button("Undo") {
                    toasts.dismiss()
                    undo()
                }
                .fontWeight(.semibold)
                .frame(minHeight: 44)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, message.undo == nil ? 12 : 0)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
        .allowsHitTesting(message.undo != nil)
    }
}

private struct ToastOverlay: ViewModifier {
    @EnvironmentObject private var toasts: Toasts
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let active: Bool

    func body(content: Content) -> some View {
        content.overlay(alignment: .bottom) {
            if active, let message = toasts.message {
                ToastBanner(message: message)
                    .id(message.id)
                    .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: toasts.message?.id)
    }
}

extension View {
    func toastOverlay(active: Bool = true) -> some View { modifier(ToastOverlay(active: active)) }
}
