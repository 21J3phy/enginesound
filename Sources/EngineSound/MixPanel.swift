import SwiftUI

/// Levels of the three Sound sources and the master, a mute per source, and the switches of the sound model.
struct MixPanel: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            row("Exhaust", Theme.exhaust, level: $model.mix.exhaust, mute: $model.mix.muteExhaust)
            row("Intake", Theme.intake, level: $model.mix.intake, mute: $model.mix.muteIntake)
            row("Mechanical", Theme.mechanical, level: $model.mix.mechanical, mute: $model.mix.muteMechanical)
            Rectangle().fill(Theme.line).frame(height: 1)
            row("Master", Theme.text, level: $model.mix.master, mute: nil)
            HStack(spacing: 8) {
                LampToggle(title: "Flow noise", isOn: $model.mix.flowNoise)
                LampToggle(title: "Road reflection", isOn: $model.mix.roadReflection)
            }
            .padding(.top, 2)
            LampToggle(title: "Camera microphone", isOn: $model.mix.microphone)
            Text("Off: heard by ear. On: as a phone or camera would record it, with no deep bass, an automatic level and clipping.")
                .font(Theme.body(10))
                .foregroundStyle(Theme.faint)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private static let range = 0.0...1.5

    private func row(_ name: String, _ colour: Color, level: Binding<Double>, mute: Binding<Bool>?) -> some View {
        let muted = mute?.wrappedValue ?? false
        return HStack(spacing: 8) {
            Circle().fill(colour).frame(width: 6, height: 6)
            Text(name)
                .font(Theme.body(12))
                .foregroundStyle(muted ? Theme.faint : Theme.text)
                .frame(width: 70, alignment: .leading)
            TrackSlider(value: level, range: Self.range, tint: muted ? Theme.faint : colour, detent: 1)
                .frame(height: 18)
            Text(String(format: "%.0f%%", level.wrappedValue * 100))
                .font(Theme.digits(11))
                .foregroundStyle(muted ? Theme.faint : Theme.dim)
                .frame(width: 36, alignment: .trailing)
            if let mute {
                Button { mute.wrappedValue.toggle() } label: {
                    Text("M")
                        .font(Theme.label(10))
                        .foregroundStyle(muted ? Theme.background : Theme.dim)
                        .frame(width: 20, height: 20)
                        .background(muted ? Theme.warn : Theme.inset, in: RoundedRectangle(cornerRadius: 3))
                        .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(muted ? Theme.warn : Theme.line, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .focusable(false)
                .help("Mute \(name)")
            } else {
                Color.clear.frame(width: 20, height: 20)
            }
        }
    }
}
