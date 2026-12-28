import SwiftUI
import UIKit

enum ZjmAppearanceMode: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var label: String {
        switch self {
        case .system: return "System"
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }

    var preferredColorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

enum TerminalPalette {
    static let bg = Color(.systemBackground)

    static func metalBgRGBA(isDark: Bool) -> SIMD4<Float> {
        isDark ? SIMD4<Float>(0, 0, 0, 1) : SIMD4<Float>(1, 1, 1, 1)
    }
}

@MainActor
enum ZjmHaptics {
    private static let lightGen = UIImpactFeedbackGenerator(style: .light)
    private static let mediumGen = UIImpactFeedbackGenerator(style: .medium)
    private static let notifyGen = UINotificationFeedbackGenerator()

    static func light() {
        lightGen.impactOccurred()
    }

    static func medium() {
        mediumGen.impactOccurred()
    }

    static func success() {
        notifyGen.notificationOccurred(.success)
    }

    static func warning() {
        notifyGen.notificationOccurred(.warning)
    }
}

struct ZjmToast: View {
    let text: String
    var icon: String = "checkmark.circle.fill"
    var tint: Color = .secondary

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(tint)
            Text(text)
                .font(.footnote.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(.regularMaterial, in: Capsule())
        .shadow(color: .black.opacity(0.14), radius: 8, y: 3)
    }
}

extension HostResolver.LinkKind {
    var shortLabel: String {
        switch self {
        case .tailscale: return "TS"
        case .lan: return "LAN"
        case .direct: return "Direct"
        }
    }
}
