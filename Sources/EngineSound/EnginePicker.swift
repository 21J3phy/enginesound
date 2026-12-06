import EngineKit
import SwiftUI

/// The list of Engine definitions, and the notes of the one that is loaded.
struct EnginePicker: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Panel(title: "Engine definition") {
            if model.engines.isEmpty {
                Text("No Engine definition was found.")
                    .font(Theme.body())
                    .foregroundStyle(Theme.dim)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                ScrollView {
                    VStack(spacing: 4) {
                        ForEach(model.engines) { info in
                            EngineRow(info: info, selected: model.selected?.id == info.id, loading: model.loadingID == info.id) {
                                model.select(info)
                            }
                        }
                    }
                }
                .frame(maxHeight: .infinity)
                if let info = model.selected {
                    EngineNotes(info: info, units: model.units)
                }
            }
        }
    }
}

private struct EngineRow: View {
    let info: EngineInfo
    let selected: Bool
    let loading: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 8) {
                RoundedRectangle(cornerRadius: 1)
                    .fill(selected ? Theme.accent : (loading ? Theme.faint : Color.clear))
                    .frame(width: 2)
                VStack(alignment: .leading, spacing: 2) {
                    Text(info.name)
                        .font(Theme.body(13).weight(.semibold))
                        .foregroundStyle(Theme.text)
                    Text(info.layout)
                        .font(Theme.body(11))
                        .foregroundStyle(selected ? Theme.accent : Theme.dim)
                    Text(info.summary)
                        .font(Theme.body(11))
                        .foregroundStyle(Theme.dim)
                        .fixedSize(horizontal: false, vertical: true)
                        .multilineTextAlignment(.leading)
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 7)
            .padding(.horizontal, 7)
            .background(selected ? Theme.inset : Color.clear, in: RoundedRectangle(cornerRadius: 4))
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(selected ? Theme.line : Color.clear, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
    }
}

/// Figures and notes of the loaded Engine definition, kept small and out of the way.
private struct EngineNotes: View {
    let info: EngineInfo
    let units: Units

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Rectangle().fill(Theme.line).frame(height: 1)
            Text(figures)
                .font(Theme.digits(11))
                .foregroundStyle(Theme.dim)
            Text(info.carName)
                .font(Theme.body(11))
                .foregroundStyle(Theme.dim)
            ForEach(Array(info.notes.enumerated()), id: \.offset) { _, note in
                Text(note)
                    .font(Theme.body(10.5))
                    .foregroundStyle(Theme.faint)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var figures: String {
        let litres = Double.pi / 4 * info.bore * info.bore * info.stroke * Double(info.cylinders) * 1000
        let rpm = String(format: "idle %.0f · redline %.0f", info.idleRpm, info.redlineRpm)
        switch units {
        case .metric:
            return String(format: "%.0f cc · %.1f × %.1f mm · ", litres * 1000, info.bore * 1000, info.stroke * 1000) + rpm
        case .imperial:
            return String(format: "%.0f ci · %.2f × %.2f in · ", litres * 61.0237441, info.bore / 0.0254, info.stroke / 0.0254) + rpm
        }
    }
}
