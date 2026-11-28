import SwiftUI

/// A slider drawn as a bar with a handle, along either axis. `level`, when given, is filled instead of the value:
/// it shows where the pedal really is while the handle shows where the slider was left.
struct TrackSlider: View {
    @Binding var value: Double
    var range: ClosedRange<Double> = 0...1
    var axis: Axis = .horizontal
    var tint: Color = Theme.accent
    var level: Double?
    var detent: Double?

    private static let handle: CGFloat = 8

    var body: some View {
        GeometryReader { geo in
            Canvas { context, size in
                draw(&context, size)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                let length = axis == .horizontal ? geo.size.width : geo.size.height
                let usable = max(length - Self.handle, 1)
                let along = axis == .horizontal ? drag.location.x : length - drag.location.y
                var picked = range.lowerBound + clamp01(Double((along - Self.handle / 2) / usable)) * span
                if let detent, abs(picked - detent) < span * 0.035 { picked = detent }
                value = picked
            })
        }
        .frame(minWidth: axis == .vertical ? 22 : 40, minHeight: axis == .horizontal ? 18 : 40)
    }

    private var span: Double { max(range.upperBound - range.lowerBound, 1e-9) }

    private func fraction(_ v: Double) -> CGFloat { CGFloat(clamp01((v - range.lowerBound) / span)) }

    private func draw(_ context: inout GraphicsContext, _ size: CGSize) {
        let horizontal = axis == .horizontal
        let length = horizontal ? size.width : size.height
        let breadth = horizontal ? size.height : size.width
        let usable = max(length - Self.handle, 1)
        let thickness = horizontal ? min(breadth, 6) : breadth
        let inset = (breadth - thickness) / 2

        func bar(from a: CGFloat, to b: CGFloat) -> CGRect {
            horizontal ? CGRect(x: a, y: inset, width: b - a, height: thickness)
                       : CGRect(x: inset, y: length - b, width: thickness, height: b - a)
        }
        let radius: CGFloat = horizontal ? 3 : 2
        context.fill(Path(roundedRect: bar(from: 0, to: length), cornerRadius: radius), with: .color(Theme.inset))
        context.stroke(Path(roundedRect: bar(from: 0, to: length).insetBy(dx: 0.5, dy: 0.5), cornerRadius: radius), with: .color(Theme.line), lineWidth: 1)

        let filled = Self.handle / 2 + fraction(level ?? value) * usable
        if fraction(level ?? value) > 0.002 {
            context.fill(Path(roundedRect: bar(from: 1, to: filled).insetBy(dx: horizontal ? 0 : 1, dy: horizontal ? 1 : 0), cornerRadius: radius),
                         with: .color(tint.opacity(0.85)))
        }
        if let detent {
            let at = Self.handle / 2 + fraction(detent) * usable
            let mark = horizontal ? CGRect(x: at - 0.5, y: inset + thickness + 2, width: 1, height: 3)
                                  : CGRect(x: inset - 4, y: length - at - 0.5, width: 3, height: 1)
            context.fill(Path(mark), with: .color(Theme.faint))
        }
        let at = Self.handle / 2 + fraction(value) * usable
        let knob = horizontal ? CGRect(x: at - Self.handle / 2, y: 1, width: Self.handle, height: breadth - 2)
                              : CGRect(x: 0, y: length - at - Self.handle / 2, width: breadth, height: Self.handle)
        context.fill(Path(roundedRect: knob, cornerRadius: 2), with: .color(Theme.text))
        context.stroke(Path(roundedRect: knob, cornerRadius: 2), with: .color(Theme.background), lineWidth: 1)
    }
}

/// A small round lamp.
struct Lamp: View {
    let on: Bool
    var tint: Color = Theme.accent
    var body: some View {
        Circle()
            .fill(on ? tint : Theme.inset)
            .overlay(Circle().strokeBorder(on ? tint.opacity(0.4) : Theme.line, lineWidth: 1))
            .frame(width: 8, height: 8)
    }
}

/// A key cap, as shown in the key legend and on buttons.
struct KeyCap: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold, design: .rounded))
            .foregroundStyle(Theme.dim)
            .padding(.horizontal, 5)
            .frame(minWidth: 18, minHeight: 17)
            .background(Theme.inset, in: RoundedRectangle(cornerRadius: 3))
            .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(Theme.line, lineWidth: 1))
    }
}

/// The face shared by the panel's buttons.
struct ButtonFace: View {
    let title: String
    var key: String?
    var lamp: Bool?
    var tint: Color = Theme.accent
    var pressed = false

    var body: some View {
        HStack(spacing: 7) {
            if let lamp { Lamp(on: lamp, tint: tint) }
            Text(title)
                .font(Theme.body(12).weight(.medium))
                .foregroundStyle(Theme.text)
                .lineLimit(1)
            if let key {
                Spacer(minLength: 4)
                KeyCap(key)
            }
        }
        .padding(.horizontal, 9)
        .frame(minHeight: 28)
        .background(pressed ? Theme.line : Theme.inset, in: RoundedRectangle(cornerRadius: 4))
        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(pressed ? Theme.faint : Theme.line, lineWidth: 1))
        .contentShape(Rectangle())
    }
}

/// A button that is on or off, with a lamp.
struct LampToggle: View {
    let title: String
    @Binding var isOn: Bool
    var key: String?
    var tint: Color = Theme.accent

    var body: some View {
        Button { isOn.toggle() } label: {
            ButtonFace(title: title, key: key, lamp: isOn, tint: tint)
        }
        .buttonStyle(.plain)
        .focusable(false)
    }
}

/// A button that acts once per click.
struct PanelButton: View {
    let title: String
    var key: String?
    let action: () -> Void

    var body: some View {
        Button(action: action) { ButtonFace(title: title, key: key) }
            .buttonStyle(.plain)
            .focusable(false)
    }
}

/// A button that reports being pressed and released, for controls that act while held.
struct HoldButton: View {
    let title: String
    var key: String?
    /// Lit from outside too, so a held key shows on the button.
    var active = false
    var tint: Color = Theme.accent
    let onChange: (Bool) -> Void

    // Declared without the @State attribute: in this SDK that is a macro whose plugin ships only with Xcode.
    private let press = State(initialValue: false)

    var body: some View {
        ButtonFace(title: title, key: key, lamp: active || press.wrappedValue, tint: tint, pressed: press.wrappedValue)
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    guard !press.wrappedValue else { return }
                    press.wrappedValue = true
                    onChange(true)
                }
                .onEnded { _ in
                    press.wrappedValue = false
                    onChange(false)
                })
    }
}
