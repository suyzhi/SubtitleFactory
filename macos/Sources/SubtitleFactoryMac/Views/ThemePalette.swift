import AppKit
import SwiftUI

enum AppBrandIcon {
    static let nsImage: NSImage? = {
        guard let url = Bundle.main.url(forResource: "app-icon-ui", withExtension: "png") else {
            return nil
        }
        return NSImage(contentsOf: url)
    }()

    @ViewBuilder
    static var image: some View {
        if let nsImage {
            Image(nsImage: nsImage)
                .resizable()
                .interpolation(.high)
                .scaledToFill()
        } else {
            Image(systemName: "captions.bubble.fill")
                .resizable()
                .scaledToFit()
        }
    }
}

enum ThemePalette {
    static let accent = Color(red: 0.16, green: 0.50, blue: 0.92) // #2980EB

    enum Spring {
        static let snappy = Animation.spring(response: 0.24, dampingFraction: 0.82)
        static let smooth = Animation.spring(response: 0.32, dampingFraction: 0.85)
        static let press = Animation.spring(response: 0.18, dampingFraction: 0.78)
    }

    static func canvas(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.067, green: 0.082, blue: 0.110)
            : Color(red: 0.961, green: 0.965, blue: 0.973) // #F5F6F8
    }

    static func surface(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.102, green: 0.125, blue: 0.173)
            : Color.white
    }

    static func surfaceInset(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.137, green: 0.165, blue: 0.224)
            : Color(red: 0.937, green: 0.945, blue: 0.957) // #EFF1F4
    }

    static func cardShadow(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.black.opacity(0.32)
            : Color.black.opacity(0.05)
    }

    static func cardStroke(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.white.opacity(0.08)
            : Color.black.opacity(0.06)
    }
}

struct TactilePressButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.98 : 1.0)
            .opacity(configuration.isPressed ? 0.94 : 1.0)
            .animation(ThemePalette.Spring.press, value: configuration.isPressed)
    }
}

struct LayeredCardModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    var cornerRadius: CGFloat = 18

    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(ThemePalette.surface(for: colorScheme))
                    .shadow(color: ThemePalette.cardShadow(for: colorScheme), radius: 10, x: 0, y: 3)
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(ThemePalette.cardStroke(for: colorScheme), lineWidth: 1)
            )
    }
}

struct InteractiveLayeredCardModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    var cornerRadius: CGFloat = 18
    var isHovered: Bool

    func body(content: Content) -> some View {
        let baseShadow = colorScheme == .dark ? 0.42 : 0.08
        content
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(ThemePalette.surface(for: colorScheme))
                    .shadow(
                        color: isHovered ? Color.black.opacity(baseShadow) : ThemePalette.cardShadow(for: colorScheme),
                        radius: isHovered ? 15 : 10,
                        x: 0,
                        y: isHovered ? 6 : 3
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        isHovered ? ThemePalette.accent.opacity(0.26) : ThemePalette.cardStroke(for: colorScheme),
                        lineWidth: 1
                    )
            )
            .offset(y: isHovered ? -2 : 0)
            .animation(ThemePalette.Spring.snappy, value: isHovered)
    }
}

extension View {
    func layeredCard(cornerRadius: CGFloat = 18) -> some View {
        modifier(LayeredCardModifier(cornerRadius: cornerRadius))
    }

    func interactiveLayeredCard(cornerRadius: CGFloat = 18, isHovered: Bool) -> some View {
        modifier(InteractiveLayeredCardModifier(cornerRadius: cornerRadius, isHovered: isHovered))
    }
}

struct ToastBannerView: View {
    let banner: ToastBanner

    private var iconName: String {
        switch banner.severity {
        case .success: return "checkmark.circle.fill"
        case .error: return "exclamationmark.triangle.fill"
        case .info: return "info.circle.fill"
        }
    }

    private var iconColor: Color {
        switch banner.severity {
        case .success: return .green
        case .error: return .red
        case .info: return ThemePalette.accent
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: iconName)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(iconColor)
            Text(banner.message)
                .font(.system(size: 13, weight: .medium))
                .lineLimit(3)
                .multilineTextAlignment(.leading)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(maxWidth: 560)
        .glassEffect(.regular, in: .capsule)
        .overlay(
            Capsule()
                .strokeBorder(
                    banner.severity == .error ? Color.red.opacity(0.35) : Color.clear,
                    lineWidth: 1
                )
        )
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }
}
