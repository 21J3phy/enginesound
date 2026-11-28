import SwiftUI

/// Colours and type for the instrument panel.
enum Theme {
    static let background = Color(red: 0.047, green: 0.055, blue: 0.063)
    static let panel = Color(red: 0.082, green: 0.094, blue: 0.106)
    static let inset = Color(red: 0.051, green: 0.059, blue: 0.071)
    static let line = Color(red: 0.165, green: 0.184, blue: 0.204)
    static let text = Color(red: 0.89, green: 0.90, blue: 0.91)
    static let dim = Color(red: 0.56, green: 0.59, blue: 0.63)
    static let faint = Color(red: 0.32, green: 0.35, blue: 0.38)
    static let accent = Color(red: 0.91, green: 0.67, blue: 0.29)
    static let warn = Color(red: 0.87, green: 0.31, blue: 0.25)
    static let good = Color(red: 0.47, green: 0.73, blue: 0.53)
    static let exhaust = Color(red: 0.84, green: 0.52, blue: 0.33)
    static let intake = Color(red: 0.43, green: 0.64, blue: 0.81)
    static let mechanical = Color(red: 0.70, green: 0.72, blue: 0.76)

    static func label(_ size: CGFloat = 10) -> Font { .system(size: size, weight: .semibold) }
    static func body(_ size: CGFloat = 12) -> Font { .system(size: size) }
    static func digits(_ size: CGFloat, weight: Font.Weight = .medium) -> Font {
        .system(size: size, weight: weight).monospacedDigit()
    }
}

/// A titled section of the instrument panel.
struct Panel<Accessory: View, Content: View>: View {
    let title: String
    @ViewBuilder var accessory: () -> Accessory
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                SectionLabel(title)
                Spacer(minLength: 0)
                accessory()
            }
            .frame(height: 18)
            content()
        }
        .padding(12)
        .background(Theme.panel, in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.line, lineWidth: 1))
    }
}

extension Panel where Accessory == EmptyView {
    init(title: String, @ViewBuilder content: @escaping () -> Content) {
        self.init(title: title, accessory: { EmptyView() }, content: content)
    }
}

struct SectionLabel: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text.uppercased())
            .font(Theme.label())
            .tracking(1.1)
            .foregroundStyle(Theme.dim)
            .lineLimit(1)
    }
}
