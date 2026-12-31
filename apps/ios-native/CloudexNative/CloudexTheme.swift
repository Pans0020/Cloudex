import SwiftUI
import UIKit

// Shared semantic colours also drive UIKit's chat canvas. Scrolling rows use
// translucent fills; live glass is reserved for the small, fixed controls.
enum CloudexTheme {
    static let edge: CGFloat = 16
    static let inset: CGFloat = 16
    static let panelRadius: CGFloat = 22
    static let iconSize: CGFloat = 36
    static let actionSize: CGFloat = 44

    static let canvasUI = adaptive(light: (0.993, 0.995, 0.991), dark: (0.066, 0.077, 0.081))
    static let canvas = Color(canvasUI)
    static let homeCanvas = Color(adaptive(light: (0.946, 0.957, 0.953), dark: (0.055, 0.067, 0.071)))
    static let secondary = Color(adaptive(light: (0.34, 0.39, 0.40), dark: (0.66, 0.72, 0.72)))
    static let attention = Color(adaptive(light: (0.63, 0.31, 0.02), dark: (1.0, 0.72, 0.34)))
    static let failure = Color(adaptive(light: (0.72, 0.18, 0.15), dark: (1.0, 0.56, 0.50)))
    static let surface = Color(adaptive(light: (1, 1, 1), dark: (0.12, 0.14, 0.15)))
    static let accent = Color(adaptive(light: (0.08, 0.40, 0.37), dark: (0.49, 0.83, 0.77)))
    static let userBubble = Color(adaptive(light: (0.89, 0.95, 0.93), dark: (0.12, 0.23, 0.22)))
    static let line = Color(adaptive(light: (0.75, 0.80, 0.78), dark: (0.29, 0.36, 0.36)))
    static let quietFill = Color(adaptive(light: (0.945, 0.957, 0.953), dark: (0.125, 0.145, 0.15)))
    static let selectedFill = Color(adaptive(light: (0.906, 0.951, 0.941), dark: (0.108, 0.205, 0.195)))
    static let onAction = Color(adaptive(light: (1, 1, 1), dark: (0.07, 0.09, 0.09)))

    private static func adaptive(light: (CGFloat, CGFloat, CGFloat), dark: (CGFloat, CGFloat, CGFloat)) -> UIColor {
        UIColor { traits in
            let value = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: value.0, green: value.1, blue: value.2, alpha: 1)
        }
    }
}

struct CloudexPressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(!enabled ? 0.48 : configuration.isPressed ? 0.65 : 1)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.985 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: configuration.isPressed ? 0.08 : 0.14),
                       value: configuration.isPressed)
    }
}

private struct CloudexSurface: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    var radius: CGFloat
    var selected: Bool

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .background(selected ? CloudexTheme.selectedFill
                : CloudexTheme.surface.opacity(reduceTransparency || contrast == .increased ? 1 : 0.82), in: shape)
            .overlay(shape.strokeBorder(selected ? CloudexTheme.accent.opacity(contrast == .increased ? 1 : 0.42)
                : CloudexTheme.line.opacity(contrast == .increased ? 1 : 0.36), lineWidth: contrast == .increased ? 1 : 0.7)
                .allowsHitTesting(false))
    }
}

extension View {
    func cloudexSurface(radius: CGFloat = CloudexTheme.panelRadius, selected: Bool = false) -> some View {
        modifier(CloudexSurface(radius: radius, selected: selected))
    }
}

struct CloudexGlassModifier<S: Shape>: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    let shape: S
    let interactive: Bool
    let tint: Color?

    @ViewBuilder
    func body(content: Content) -> some View {
        if reduceTransparency || contrast == .increased {
            content.background(CloudexTheme.surface, in: shape)
                .overlay(shape.stroke(CloudexTheme.line, lineWidth: 1))
        } else if #available(iOS 26.0, *) {
            content.glassEffect(.regular.tint(tint).interactive(interactive), in: shape)
        } else {
            content.background(.ultraThinMaterial, in: shape)
                .background(tint ?? .clear, in: shape)
                .overlay(shape.stroke(CloudexTheme.line.opacity(0.5), lineWidth: 0.7))
        }
    }
}

struct CloudexEmptyState: View {
    let symbol: String
    let title: String
    let detail: String

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: symbol)
                .font(.system(size: 30, weight: .medium))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(CloudexTheme.accent)
                .frame(width: 68, height: 68)
                .background(CloudexTheme.selectedFill, in: Circle())
                .accessibilityHidden(true)
            VStack(spacing: 7) {
                if !title.isEmpty { Text(cloudexLocalized(title)).font(.headline) }
                if !detail.isEmpty {
                    Text(cloudexLocalized(detail))
                        .font(title.isEmpty ? .body : .subheadline)
                        .foregroundStyle(CloudexTheme.secondary)
                        .lineSpacing(3)
                }
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(28)
        .frame(maxWidth: 360)
    }
}
