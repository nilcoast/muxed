import SwiftUI
import UIKit

/// User-selectable appearance mode persisted in `UserDefaults`.
enum ZjmAppearanceMode: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var label: String {
        switch self {
        case .system: return "Auto"
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }

    var icon: String {
        switch self {
        case .system: return "circle.lefthalf.filled"
        case .light: return "sun.max.fill"
        case .dark: return "moon.fill"
        }
    }

    var preferredColorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    var next: ZjmAppearanceMode {
        switch self {
        case .system: return .light
        case .light: return .dark
        case .dark: return .system
        }
    }
}

/// Accessible (WCAG AA ≥ 4.5:1 text / ≥ 3:1 UI) adaptive Light + Dark design system for `zj-mobile`.
/// Warm obsidian Dark + warm parchment Light; crimson/amber/olive/rose/mauve semantic accents; zero generic iOS blue.
enum ZjmTheme {
    private static func dynamic(light: UInt32, dark: UInt32, alpha: CGFloat = 1.0) -> UIColor {
        UIColor { traits in
            let hex = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(
                red: CGFloat((hex >> 16) & 0xFF) / 255.0,
                green: CGFloat((hex >> 8) & 0xFF) / 255.0,
                blue: CGFloat(hex & 0xFF) / 255.0,
                alpha: alpha
            )
        }
    }

    private static func rgbaVec(_ hex: UInt32, alpha: Float = 1.0) -> SIMD4<Float> {
        SIMD4<Float>(
            Float((hex >> 16) & 0xFF) / 255.0,
            Float((hex >> 8) & 0xFF) / 255.0,
            Float(hex & 0xFF) / 255.0,
            alpha
        )
    }

    // MARK: - Adaptive UIKit Backing Colors

    /// App canvas, list background, chrome bars.
    static let uiBgBase = dynamic(light: 0xF6F2EE, dark: 0x161314)
    /// Terminal viewport background.
    static let uiBgTerminal = dynamic(light: 0xFCF9F6, dark: 0x141112)
    /// Cards, grouped list rows, sheets.
    static let uiSurface = dynamic(light: 0xFFFFFF, dark: 0x221D1E)
    /// Keycaps, inactive tab pills, segmented controls, interactive chips.
    static let uiSurfaceRaised = dynamic(light: 0xEAE3DC, dark: 0x312A2B)
    /// Pressed keycap / card highlight.
    static let uiSurfacePressed = dynamic(light: 0xDCD2C9, dark: 0x42383A)
    /// Exposé modal scrim.
    static let uiScrim = dynamic(light: 0x1B1516, dark: 0x0A0809, alpha: 0.78)

    /// 1px card/pill/bar borders (high contrast against surfaces).
    static let uiBorderSubtle = dynamic(light: 0xC5B8AE, dark: 0x5A4D4F)
    /// Focused/elevated frames.
    static let uiBorderStrong = dynamic(light: 0x8D7E73, dark: 0x8C787B)

    /// Primary ink (16.6:1 dark, 16.2:1 light).
    static let uiTextPrimary = dynamic(light: 0x1B1516, dark: 0xF8F2EE)
    /// Secondary ink (9.9:1 dark, 8.8:1 light).
    static let uiTextSecondary = dynamic(light: 0x4E413D, dark: 0xD4C5BE)
    /// Muted ink — dimensions, hints, placeholders (6.5:1 dark, 6.0:1 light — passes AA even on raised surfaces).
    static let uiTextMuted = dynamic(light: 0x685954, dark: 0xB09E96)
    /// Ink drawn on top of filled crimson/accent pills (`#120E0F` on dark `#E04F4D` = 4.93:1; `#FFFFFF` on light `#B52B29` = 6.28:1).
    static let uiTextOnAccent = dynamic(light: 0xFFFFFF, dark: 0x120E0F)

    /// Primary brand landmark: active tab pill, focus ring, primary CTA, global tint, sticky CTRL.
    static let uiAccentCrimson = dynamic(light: 0xB52B29, dark: 0xE04F4D)
    /// Warm signal: sticky ALT, bell dot, waiting badge, terminal cursor.
    static let uiAccentAmber = dynamic(light: 0x8A4F05, dark: 0xF0B35B)
    /// Healthy live state: live dot, LAN badge, done badge, tmux badge.
    static let uiAccentOlive = dynamic(light: 0x3E6B1E, dark: 0xB8CE6E)
    /// Tailscale transport badge, zellij mux badge.
    static let uiAccentRose = dynamic(light: 0x9B2D62, dark: 0xE38CB3)
    /// Working agent badge.
    static let uiAccentMauve = dynamic(light: 0x6D3E63, dark: 0xCBA6C1)
    /// Errors, reconnecting, failed agent, destructive actions.
    static let uiAccentDanger = dynamic(light: 0xB82320, dark: 0xFF756F)

    // MARK: - SwiftUI Semantic Colors

    static let bgBase = Color(uiColor: uiBgBase)
    static let bgTerminal = Color(uiColor: uiBgTerminal)
    static let surface = Color(uiColor: uiSurface)
    static let surfaceRaised = Color(uiColor: uiSurfaceRaised)
    static let surfacePressed = Color(uiColor: uiSurfacePressed)
    static let scrim = Color(uiColor: uiScrim)

    static let borderSubtle = Color(uiColor: uiBorderSubtle)
    static let borderStrong = Color(uiColor: uiBorderStrong)

    static let textPrimary = Color(uiColor: uiTextPrimary)
    static let textSecondary = Color(uiColor: uiTextSecondary)
    static let textMuted = Color(uiColor: uiTextMuted)
    static let textOnAccent = Color(uiColor: uiTextOnAccent)

    static let accentCrimson = Color(uiColor: uiAccentCrimson)
    static let accentAmber = Color(uiColor: uiAccentAmber)
    static let accentOlive = Color(uiColor: uiAccentOlive)
    static let accentRose = Color(uiColor: uiAccentRose)
    static let accentMauve = Color(uiColor: uiAccentMauve)
    static let accentDanger = Color(uiColor: uiAccentDanger)

    // MARK: - Metal Palette Constants (Dark & Light Terminal Defaults)

    static func metalTerminalBgRGBA(isDark: Bool) -> SIMD4<Float> {
        isDark ? rgbaVec(0x141112) : rgbaVec(0xFCF9F6)
    }

    static func metalTerminalFgRGBA(isDark: Bool) -> SIMD4<Float> {
        isDark ? rgbaVec(0xF8F2EE) : rgbaVec(0x1B1516)
    }

    static func metalCursorRGBA(isDark: Bool) -> SIMD4<Float> {
        isDark ? rgbaVec(0xF0B35B, alpha: 0.85) : rgbaVec(0xB52B29, alpha: 0.78)
    }

    /// Global UIKit appearance configuration called once in `ZjMobileApp.init()`.
    /// Uses dynamic `UIColor` instances so Light and Dark modes update automatically.
    @MainActor
    static func configureAppearance() {
        let navAppearance = UINavigationBarAppearance()
        navAppearance.configureWithOpaqueBackground()
        navAppearance.backgroundColor = uiBgBase
        navAppearance.shadowColor = uiBorderSubtle

        let titleFont = UIFont.monospacedSystemFont(ofSize: 16, weight: .bold)
        let largeTitleFont = UIFont.monospacedSystemFont(ofSize: 26, weight: .bold)
        navAppearance.titleTextAttributes = [
            .foregroundColor: uiTextPrimary,
            .font: titleFont,
        ]
        navAppearance.largeTitleTextAttributes = [
            .foregroundColor: uiTextPrimary,
            .font: largeTitleFont,
        ]

        let barButtonAppearance = UIBarButtonItemAppearance(style: .plain)
        barButtonAppearance.normal.titleTextAttributes = [
            .foregroundColor: uiAccentCrimson,
            .font: UIFont.monospacedSystemFont(ofSize: 14, weight: .semibold),
        ]
        navAppearance.buttonAppearance = barButtonAppearance
        navAppearance.doneButtonAppearance = barButtonAppearance
        navAppearance.backButtonAppearance = barButtonAppearance

        let navBar = UINavigationBar.appearance()
        navBar.standardAppearance = navAppearance
        navBar.scrollEdgeAppearance = navAppearance
        navBar.compactAppearance = navAppearance
        navBar.compactScrollEdgeAppearance = navAppearance
        navBar.tintColor = uiAccentCrimson

        UITableView.appearance().backgroundColor = .clear
        UICollectionView.appearance().backgroundColor = .clear
        UITextField.appearance().tintColor = uiAccentCrimson
        UITextView.appearance().tintColor = uiAccentCrimson
        UIView.appearance(whenContainedInInstancesOf: [UIAlertController.self]).tintColor = uiAccentCrimson
    }
}

// MARK: - Typography Scale

enum ZjmType {
    static let screenTitle = Font.system(size: 20, weight: .bold, design: .monospaced)
    static let sectionLabel = Font.system(size: 11, weight: .semibold, design: .monospaced)
    static let rowTitle = Font.system(size: 15, weight: .semibold, design: .monospaced)
    static let rowSubtitle = Font.system(size: 12, weight: .regular, design: .monospaced)
    static let pill = Font.system(size: 12, weight: .semibold, design: .monospaced)
    static let micro = Font.system(size: 10.5, weight: .semibold, design: .monospaced)
    static let keycap = Font.system(size: 12, weight: .semibold, design: .monospaced)
    static let previewCode = Font.system(size: 10, weight: .regular, design: .monospaced)
}

// MARK: - Layout & Radius Tokens

enum ZjmMetrics {
    static let radiusCard: CGFloat = 12
    static let radiusControl: CGFloat = 8
    static let radiusKeycap: CGFloat = 6
    static let radiusPill: CGFloat = 999

    static let xs: CGFloat = 4
    static let sm: CGFloat = 8
    static let md: CGFloat = 12
    static let lg: CGFloat = 16

    static let minChromeTarget: CGFloat = 36
    static let minNavTarget: CGFloat = 44
}

// MARK: - Tactile Haptics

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

// MARK: - Reusable Primitives

/// Micro-capsule badge for transport (`LAN` / `TS`), mux (`zj` / `tm`), and agent status.
struct ZjmBadge: View {
    let text: String
    let color: Color
    var filled: Bool = false

    var body: some View {
        Text(text)
            .font(ZjmType.micro)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(filled ? color : color.opacity(0.14))
            .foregroundStyle(filled ? ZjmTheme.textOnAccent : color)
            .overlay(
                Capsule()
                    .stroke(filled ? color : color.opacity(0.55), lineWidth: 1)
            )
            .clipShape(Capsule())
    }
}

/// Consistent adaptive card chrome (12pt radius, clear contrast border or crimson focus stroke).
struct ZjmCardModifier: ViewModifier {
    var highlighted: Bool = false
    var padding: CGFloat = ZjmMetrics.md

    func body(content: Content) -> some View {
        content
            .padding(padding)
            .background(ZjmTheme.surface)
            .clipShape(RoundedRectangle(cornerRadius: ZjmMetrics.radiusCard, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: ZjmMetrics.radiusCard, style: .continuous)
                    .stroke(
                        highlighted ? ZjmTheme.accentCrimson : ZjmTheme.borderSubtle,
                        lineWidth: highlighted ? 1.5 : 1
                    )
            )
    }
}

extension View {
    func zjmCard(highlighted: Bool = false, padding: CGFloat = ZjmMetrics.md) -> some View {
        modifier(ZjmCardModifier(highlighted: highlighted, padding: padding))
    }
}

/// Tactile press-feedback style for keycaps, pills, and chips without layout shift.
struct ZjmKeycapButtonStyle: ButtonStyle {
    var activeFill: Color? = nil
    var cornerRadius: CGFloat = ZjmMetrics.radiusKeycap

    func makeBody(configuration: Configuration) -> some View {
        let fill: Color = if let activeFill {
            configuration.isPressed ? activeFill.opacity(0.84) : activeFill
        } else {
            configuration.isPressed ? ZjmTheme.surfacePressed : ZjmTheme.surfaceRaised
        }
        let stroke: Color = if let activeFill {
            activeFill
        } else {
            configuration.isPressed ? ZjmTheme.borderStrong : ZjmTheme.borderSubtle
        }

        configuration.label
            .background(fill)
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(stroke, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .scaleEffect(configuration.isPressed ? 0.95 : 1.0)
            .animation(.easeOut(duration: 0.08), value: configuration.isPressed)
    }
}

/// Press-feedback style for clickable cards.
struct ZjmCardButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.985 : 1.0)
            .opacity(configuration.isPressed ? 0.92 : 1.0)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}

/// Inline status, warning, error, or TOFU-mismatch banner card.
struct ZjmBanner: View {
    enum Kind {
        case info
        case warning
        case danger
        case success

        var accent: Color {
            switch self {
            case .info: return ZjmTheme.accentMauve
            case .warning: return ZjmTheme.accentAmber
            case .danger: return ZjmTheme.accentDanger
            case .success: return ZjmTheme.accentOlive
            }
        }

        var icon: String {
            switch self {
            case .info: return "info.circle.fill"
            case .warning: return "exclamationmark.triangle.fill"
            case .danger: return "xmark.octagon.fill"
            case .success: return "checkmark.circle.fill"
            }
        }
    }

    let kind: Kind
    let title: String
    var detail: String? = nil
    var actionLabel: String? = nil
    var onAction: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: ZjmMetrics.sm) {
            HStack(alignment: .top, spacing: ZjmMetrics.sm) {
                Image(systemName: kind.icon)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(kind.accent)
                    .padding(.top, 1)

                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(ZjmType.rowTitle)
                        .foregroundStyle(ZjmTheme.textPrimary)
                    if let detail, !detail.isEmpty {
                        Text(detail)
                            .font(ZjmType.rowSubtitle)
                            .foregroundStyle(ZjmTheme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
            }

            if let actionLabel, let onAction {
                Button {
                    ZjmHaptics.medium()
                    onAction()
                } label: {
                    Text(actionLabel)
                        .font(ZjmType.pill)
                        .foregroundStyle(ZjmTheme.textOnAccent)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(kind == .danger || kind == .warning ? ZjmTheme.accentCrimson : kind.accent)
                        .clipShape(RoundedRectangle(cornerRadius: ZjmMetrics.radiusControl, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(ZjmMetrics.md)
        .background(ZjmTheme.surface)
        .overlay(
            RoundedRectangle(cornerRadius: ZjmMetrics.radiusCard, style: .continuous)
                .stroke(kind.accent.opacity(0.75), lineWidth: 1.25)
        )
        .clipShape(RoundedRectangle(cornerRadius: ZjmMetrics.radiusCard, style: .continuous))
    }
}

/// Floating transient confirmation pill shown at top-center of workspace.
struct ZjmToast: View {
    let text: String
    var icon: String = "checkmark.circle.fill"
    var accent: Color = ZjmTheme.accentAmber

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(accent)
            Text(text)
                .font(ZjmType.pill)
                .foregroundStyle(ZjmTheme.textPrimary)
                .lineLimit(1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(ZjmTheme.surfaceRaised)
        .overlay(
            Capsule()
                .stroke(ZjmTheme.borderStrong, lineWidth: 1)
        )
        .clipShape(Capsule())
        .shadow(color: Color.black.opacity(0.25), radius: 8, y: 4)
    }
}

/// Uppercase tracked monospace section header.
struct ZjmSectionHeader: View {
    let title: String
    var trailing: String? = nil

    init(_ title: String, trailing: String? = nil) {
        self.title = title
        self.trailing = trailing
    }

    var body: some View {
        HStack(spacing: ZjmMetrics.sm) {
            Text(title.uppercased())
                .font(ZjmType.sectionLabel)
                .tracking(0.8)
                .foregroundStyle(ZjmTheme.textSecondary)
            Spacer()
            if let trailing, !trailing.isEmpty {
                Text(trailing)
                    .font(ZjmType.micro)
                    .foregroundStyle(ZjmTheme.textMuted)
            }
        }
        .padding(.horizontal, 2)
    }
}

/// Primary filled crimson CTA button style.
struct ZjmPrimaryButtonStyle: ButtonStyle {
    var fill: Color = ZjmTheme.accentCrimson

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(ZjmType.pill)
            .foregroundStyle(ZjmTheme.textOnAccent)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(configuration.isPressed ? fill.opacity(0.82) : fill)
            .clipShape(RoundedRectangle(cornerRadius: ZjmMetrics.radiusControl, style: .continuous))
            .scaleEffect(configuration.isPressed ? 0.97 : 1.0)
            .animation(.easeOut(duration: 0.08), value: configuration.isPressed)
    }
}

/// Helper for transport link badges (`TS` in rose, `LAN` in olive, `DIR` in amber).
extension HostResolver.LinkKind {
    var shortBadgeLabel: String {
        switch self {
        case .tailscale: return "TS"
        case .lan: return "LAN"
        case .direct: return "DIR"
        }
    }

    var badgeColor: Color {
        switch self {
        case .tailscale: return ZjmTheme.accentRose
        case .lan: return ZjmTheme.accentOlive
        case .direct: return ZjmTheme.accentAmber
        }
    }
}
