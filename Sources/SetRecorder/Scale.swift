import SwiftUI

/// How much larger than normal to draw. Full screen raises it, so that everything is
/// drawn sharp at its real size; stretching a finished picture would blur it.
private struct UIScaleKey: EnvironmentKey {
    static let defaultValue: CGFloat = 1
}

/// Whether panels grow to use up whatever room there is, as they do in full screen.
private struct FillsKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var fills: Bool {
        get { self[FillsKey.self] }
        set { self[FillsKey.self] = newValue }
    }

    var uiScale: CGFloat {
        get { self[UIScaleKey.self] }
        set { self[UIScaleKey.self] = newValue }
    }
}

/// The macOS text styles this app uses, with their point sizes.
enum TextSize: CGFloat {
    case caption = 10, callout = 12, headline = 13, title3 = 15, title2 = 17
}

private struct ScaledText: ViewModifier {
    @Environment(\.uiScale) private var scale
    let size: CGFloat
    let weight: Font.Weight

    func body(content: Content) -> some View {
        content.font(.system(size: size * scale, weight: weight))
    }
}

/// The system's buttons don't grow with their text, so larger sizes draw their own.
private struct ScaledButton: ViewModifier {
    @Environment(\.uiScale) private var scale
    let small: Bool

    func body(content: Content) -> some View {
        if scale == 1 {
            content.controlSize(small ? .small : .regular)
        } else {
            content.buttonStyle(Style(scale: scale)).type(small ? .callout : .headline)
        }
    }

    private struct Style: ButtonStyle {
        let scale: CGFloat
        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .padding(.horizontal, 9 * scale).padding(.vertical, 3 * scale)
                .background(Color.primary.opacity(configuration.isPressed ? 0.3 : 0.16),
                            in: RoundedRectangle(cornerRadius: 5 * scale))
        }
    }
}

extension View {
    func type(_ size: TextSize, _ weight: Font.Weight? = nil) -> some View {
        modifier(ScaledText(size: size.rawValue, weight: weight ?? (size == .headline ? .bold : .regular)))
    }

    func scaledButton(small: Bool = false) -> some View { modifier(ScaledButton(small: small)) }
}
