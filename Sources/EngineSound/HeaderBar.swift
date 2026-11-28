import SwiftUI

/// The strip along the top: what is loaded, the core's load, the output level and the recorder.
struct HeaderBar: View {
    @ObservedObject var model: AppModel

    var body: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 1) {
                Text(model.selected?.name ?? "Engine Sound")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Theme.text)
                Text(subtitle)
                    .font(Theme.body(11))
                    .foregroundStyle(model.problem == nil ? Theme.dim : Theme.warn)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            RecordControl(model: model)
            LoadReadout(live: model.live)
            LevelMeter(live: model.live)
                .frame(width: 210, height: 30)
        }
        .padding(.horizontal, 12)
        .frame(height: 50)
        .background(Theme.panel, in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.line, lineWidth: 1))
    }

    private var subtitle: String {
        if let problem = model.problem { return problem }
        if let id = model.loadingID, let info = model.engines.first(where: { $0.id == id }) { return "Loading \(info.name)…" }
        guard let info = model.selected else { return "No Engine definition loaded" }
        return "\(info.layout) · \(info.carName)"
    }
}

/// The core's load as a percentage, with a warning above 90%.
private struct LoadReadout: View {
    @ObservedObject var live: LiveState

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .trailing, spacing: 1) {
                Text("LOAD").font(Theme.label(9)).foregroundStyle(Theme.faint)
                Text("\(live.loadPercent) %")
                    .font(Theme.digits(15, weight: .semibold))
                    .foregroundStyle(live.overloaded ? Theme.warn : Theme.text)
            }
            .frame(width: 58, alignment: .trailing)
            Text("OVERLOAD")
                .font(Theme.label(10))
                .tracking(0.8)
                .foregroundStyle(live.overloaded ? Theme.background : Theme.faint)
                .padding(.horizontal, 8)
                .frame(height: 22)
                .background(live.overloaded ? Theme.warn : Theme.inset, in: RoundedRectangle(cornerRadius: 4))
                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(live.overloaded ? Theme.warn : Theme.line, lineWidth: 1))
                .help("The core is using more than 90% of the time it has to make each block of sound.")
        }
    }
}

/// Output level in decibels below full scale: a bar for the smoothed level, a line for the peak, a lamp for clipping.
private struct LevelMeter: View {
    @ObservedObject var live: LiveState

    private static let floor = -60.0

    var body: some View {
        Canvas { context, size in
            func x(_ db: Double) -> CGFloat { CGFloat(clamp01((db - Self.floor) / -Self.floor)) * (size.width - 44) }
            context.draw(Text("OUTPUT").font(Theme.label(9)).foregroundColor(Theme.faint), at: CGPoint(x: 0, y: 5), anchor: .leading)
            let figures = live.peakDb > Self.floor ? String(format: "%.0f dB", live.peakDb) : "silent"
            context.draw(Text(live.faulted ? "bad block" : figures).font(Theme.digits(10)).foregroundColor(live.faulted ? Theme.warn : Theme.dim),
                         at: CGPoint(x: size.width - 44, y: 5), anchor: .trailing)

            let track = CGRect(x: 0, y: 14, width: size.width - 44, height: 8)
            context.fill(Path(roundedRect: track, cornerRadius: 2), with: .color(Theme.inset))
            let level = x(live.rmsDb)
            if level > 1 {
                context.fill(Path(CGRect(x: 1, y: track.minY + 1, width: min(level, track.width - 2), height: track.height - 2)),
                             with: .color(live.rmsDb > -6 ? Theme.accent : Theme.good))
            }
            let peak = x(live.peakDb)
            if peak > 1 {
                context.fill(Path(CGRect(x: min(peak, track.width - 2), y: track.minY, width: 2, height: track.height)),
                             with: .color(live.peakDb > -1 ? Theme.warn : Theme.text))
            }
            context.stroke(Path(roundedRect: track, cornerRadius: 2), with: .color(Theme.line), lineWidth: 1)
            for db in stride(from: -48.0, through: 0, by: 12) {
                context.fill(Path(CGRect(x: x(db) - 0.5, y: track.maxY + 2, width: 1, height: 3)), with: .color(Theme.faint))
            }

            let lamp = CGRect(x: size.width - 36, y: 11, width: 36, height: 14)
            context.fill(Path(roundedRect: lamp, cornerRadius: 3), with: .color(live.clipped ? Theme.warn : Theme.inset))
            context.stroke(Path(roundedRect: lamp, cornerRadius: 3), with: .color(live.clipped ? Theme.warn : Theme.line), lineWidth: 1)
            context.draw(Text("CLIP").font(Theme.label(9)).foregroundColor(live.clipped ? Theme.background : Theme.faint),
                         at: CGPoint(x: lamp.midX, y: lamp.midY), anchor: .center)
        }
    }
}

/// Starts and stops a recording, and shows where the last one went.
private struct RecordControl: View {
    @ObservedObject var model: AppModel

    var body: some View {
        HStack(spacing: 10) {
            if let url = model.lastRecording ?? model.recordingURL {
                Button { model.revealRecording() } label: {
                    Text((model.isRecording ? "Recording to " : "Saved ") + Self.short(url))
                        .font(Theme.body(11))
                        .foregroundStyle(Theme.dim)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 330, alignment: .trailing)
                }
                .buttonStyle(.plain)
                .focusable(false)
                .help("Show in Finder: \(url.path)")
            }
            Button { model.toggleRecording() } label: {
                HStack(spacing: 7) {
                    if model.isRecording {
                        RoundedRectangle(cornerRadius: 1).fill(Theme.warn).frame(width: 8, height: 8)
                        Text("Stop").font(Theme.body(12).weight(.medium)).foregroundStyle(Theme.text)
                        if let since = model.recordingSince {
                            Text(since, style: .timer).font(Theme.digits(12)).foregroundStyle(Theme.warn)
                        }
                    } else {
                        Circle().fill(Theme.warn).frame(width: 8, height: 8)
                        Text("Record").font(Theme.body(12).weight(.medium)).foregroundStyle(Theme.text)
                    }
                }
                .padding(.horizontal, 10)
                .frame(height: 28)
                .background(Theme.inset, in: RoundedRectangle(cornerRadius: 4))
                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(model.isRecording ? Theme.warn : Theme.line, lineWidth: 1))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable(false)
            .help("Records the app's output to a 48 kHz 24-bit WAV in ~/Music/EngineSound")
        }
    }

    private static func short(_ url: URL) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let path = url.path
        return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
    }
}
