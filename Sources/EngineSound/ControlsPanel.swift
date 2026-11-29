import SwiftUI

/// The driving controls: ignition and starter, the three pedals, the gears, and the legend of keys.
struct ControlsPanel: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Panel(title: "Driving controls") {
            HStack(alignment: .top, spacing: 22) {
                VStack(spacing: 8) {
                    LampToggle(title: "Ignition", isOn: $model.ignition, key: "I", tint: Theme.good)
                    StarterButton(model: model, live: model.live)
                }
                .frame(width: 150)

                Pedals(model: model, live: model.live)

                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        PanelButton(title: "Down", key: "Q") { model.shift(by: -1) }
                        PanelButton(title: "Neutral", key: "N") { model.neutral() }
                        PanelButton(title: "Up", key: "E") { model.shift(by: 1) }
                    }
                    HStack(spacing: 6) {
                        LampToggle(title: "Paddle shift", isOn: $model.paddleShift)
                        LampToggle(title: "Auto clutch", isOn: $model.autoClutch)
                            .opacity(model.paddleShift ? 0.45 : 1)
                    }
                    Text(model.paddleShift ? "Q and E are the paddles. No clutch: going up, the gearbox cuts the spark for an instant; going down, it blips the throttle to match."
                         : model.autoClutch ? "The clutch is pressed for you during a gear change and near idle in gear."
                                            : "Press the clutch more than half way to change gear.")
                        .font(Theme.body(10.5))
                        .foregroundStyle(Theme.faint)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(width: 330)

                KeyLegend()
                Spacer(minLength: 0)
            }
        }
    }
}

private struct StarterButton: View {
    let model: AppModel
    @ObservedObject var live: LiveState

    var body: some View {
        HoldButton(title: "Starter", key: "S", active: live.starter) { model.holdStarter($0) }
    }
}

/// Clutch, brake and throttle, as the driver finds them left to right. The fill is where the pedal is now;
/// the handle on clutch and throttle is where the slider was left.
private struct Pedals: View {
    let model: AppModel
    @ObservedObject var live: LiveState

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            pedal("Clutch") {
                TrackSlider(value: Binding(get: { live.clutchSlider }, set: { model.setClutchSlider($0) }),
                            axis: .vertical, tint: Theme.dim, level: live.clutch)
            }
            pedal("Brake") {
                BrakeBar(level: live.brake) { model.holdBrake($0) }
            }
            pedal("Throttle") {
                TrackSlider(value: Binding(get: { live.steadyThrottle }, set: { model.setSteadyThrottle($0) }),
                            axis: .vertical, tint: Theme.accent, level: live.throttle)
            }
        }
    }

    private func pedal<Content: View>(_ name: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 5) {
            content().frame(width: 34, height: 92)
            Text(name).font(Theme.body(10.5)).foregroundStyle(Theme.dim)
        }
    }
}

/// The brake has no steady setting: it is on while pressed.
private struct BrakeBar: View {
    let level: Double
    let onChange: (Bool) -> Void
    // Declared without the @State attribute: in this SDK that is a macro whose plugin ships only with Xcode.
    private let press = State(initialValue: false)

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .bottom) {
                RoundedRectangle(cornerRadius: 2).fill(Theme.inset)
                Rectangle().fill(Theme.warn.opacity(0.85))
                    .frame(height: max(0, (geo.size.height - 2) * CGFloat(clamp01(level))))
                    .padding(1)
                RoundedRectangle(cornerRadius: 2).strokeBorder(press.wrappedValue ? Theme.faint : Theme.line, lineWidth: 1)
            }
            .contentShape(Rectangle())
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
}

private struct KeyLegend: View {
    private static let rows: [[(keys: [String], action: String)]] = [
        [(["I"], "Ignition"), (["S"], "Starter, hold")],
        [(["↑", "W"], "Throttle"), (["⇧"], "Half throttle limit")],
        [(["↓", "B"], "Brake"), (["Space"], "Clutch, hold")],
        [(["→", "E"], "Gear up, paddle"), (["←", "Q"], "Gear down, paddle")],
        [(["N"], "Neutral")],
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            SectionLabel("Keys")
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 5) {
                ForEach(Array(Self.rows.enumerated()), id: \.offset) { _, row in
                    GridRow {
                        ForEach(Array(row.enumerated()), id: \.offset) { _, entry in
                            HStack(spacing: 4) {
                                ForEach(entry.keys, id: \.self) { KeyCap($0) }
                                Text(entry.action)
                                    .font(Theme.body(11))
                                    .foregroundStyle(Theme.dim)
                                    .padding(.leading, 2)
                            }
                        }
                    }
                }
            }
        }
    }
}
