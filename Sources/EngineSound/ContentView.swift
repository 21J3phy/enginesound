import EngineKit
import SwiftUI

/// The single window: engines on the left, instruments and the engine in the middle,
/// Listening position and mix on the right, driving controls along the bottom.
struct ContentView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(spacing: 10) {
            HeaderBar(model: model)
            HStack(alignment: .top, spacing: 10) {
                EnginePicker(model: model)
                    .frame(width: 264)
                VStack(spacing: 10) {
                    Panel(title: "Instruments", accessory: {
                        UnitsSwitch(units: $model.units)
                    }, content: {
                        if let info = model.selected {
                            GaugeCluster(info: info, speedScale: model.speedScale, units: model.units, live: model.live)
                        } else {
                            placeholder
                        }
                    })
                    .frame(minHeight: 300, idealHeight: 330, maxHeight: 360)
                    Panel(title: "Engine", accessory: {
                        HStack(spacing: 8) {
                            if model.slowMotion {
                                Text("1:\(Int(LiveState.slowMotionRatio)) · the sound runs at true speed")
                                    .font(Theme.body(10.5))
                                    .foregroundStyle(Theme.faint)
                            }
                            SlowMotionSwitch(isOn: $model.slowMotion)
                        }
                    }, content: {
                        if let info = model.selected {
                            EngineCutawayView(layout: EngineLayout(info), live: model.live)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else {
                            placeholder
                        }
                    })
                }
                VStack(spacing: 10) {
                    Panel(title: "Listening position") {
                        if let info = model.selected {
                            ListeningPositionView(model: model, info: info)
                        } else {
                            placeholder
                        }
                    }
                    Panel(title: "Mix") {
                        MixPanel(model: model)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
                .frame(width: 304)
            }
            ControlsPanel(model: model)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .background(Theme.background)
    }

    private var placeholder: some View {
        Text("No Engine definition loaded")
            .font(Theme.body())
            .foregroundStyle(Theme.faint)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Metric or imperial, as two segments side by side with the chosen one lit.
private struct UnitsSwitch: View {
    @Binding var units: Units

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Units.allCases, id: \.self) { choice in
                let on = choice == units
                Button { units = choice } label: {
                    Text(choice.title)
                        .font(Theme.body(10.5).weight(on ? .semibold : .regular))
                        .foregroundStyle(on ? Theme.background : Theme.dim)
                        .padding(.horizontal, 8)
                        .frame(height: 18)
                        .background(on ? Theme.accent : Color.clear)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusable(false)
            }
        }
        .background(Theme.inset, in: RoundedRectangle(cornerRadius: 4))
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Theme.line, lineWidth: 1))
        .help("Show speed, power, torque, pressure and distances in metric or imperial units")
    }
}

private struct SlowMotionSwitch: View {
    @Binding var isOn: Bool

    var body: some View {
        Button { isOn.toggle() } label: {
            HStack(spacing: 6) {
                Lamp(on: isOn)
                Text("Slow motion view").font(Theme.body(11)).foregroundStyle(isOn ? Theme.text : Theme.dim)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
    }
}
