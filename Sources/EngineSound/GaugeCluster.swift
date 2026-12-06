import EngineKit
import SwiftUI

/// Tachometer, gear, speedometer and the smaller read-outs beneath them.
struct GaugeCluster: View {
    let info: EngineInfo
    let speedScale: Double
    let units: Units
    let live: LiveState

    var body: some View {
        VStack(spacing: 10) {
            HStack(alignment: .center, spacing: 14) {
                DialGauge(spec: .tachometer(redlineRpm: info.redlineRpm), live: live,
                          value: { $0.telemetry.rpm },
                          readout: { String(format: "%.0f", ($0.shown.rpm / 10).rounded() * 10) })
                GearAndPedals(live: live)
                    .frame(width: 104)
                DialGauge(spec: .speedometer(maximum: units.speedScale(kmh: speedScale), unit: units.speedUnit), live: live,
                          value: { [units] in units.speed(kmh: $0.telemetry.speedKmh) },
                          readout: { [units] in String(format: "%.0f", units.speed(kmh: $0.shown.speedKmh)) })
            }
            .frame(maxHeight: .infinity)

            HStack(spacing: 10) {
                BarGauge(title: "Manifold", units: units, maximumBar: info.forcedInduction ? max(2.5, (info.maxBoostBar + 1.5).rounded(.up)) : 1.25, markBar: 1, tint: Theme.intake, live: live) { $0.telemetry.manifoldBar }
                if info.forcedInduction {
                    BarGauge(title: "Boost", units: units, maximumBar: max(1.5, (info.maxBoostBar + 0.5).rounded(.up)), markBar: nil, tint: Theme.accent, live: live) { $0.telemetry.boostBar }
                }
                Readout(title: "Torque", unit: units.torqueUnit, live: live) { [units] in String(format: "%.0f", units.torque(nm: $0.shown.torqueNm)) }
                Readout(title: "Power", unit: units.powerUnit, live: live) { [units] in String(format: "%.0f", units.power(kw: $0.shown.powerKw)) }
                FuelCutLamp(live: live)
            }
            .frame(height: 46)
        }
    }
}

/// The gear in a box that flashes when a change is refused, with throttle and clutch bars beside it.
private struct GearAndPedals: View {
    @ObservedObject var live: LiveState

    var body: some View {
        Canvas { context, size in
            let refused = live.gearRefused > 0 && Int(live.gearRefused * 7) % 2 == 0
            let box = CGRect(x: (size.width - 76) / 2, y: 4, width: 76, height: 84)
            context.fill(Path(roundedRect: box, cornerRadius: 5), with: .color(refused ? Theme.warn.opacity(0.28) : Theme.inset))
            context.stroke(Path(roundedRect: box, cornerRadius: 5), with: .color(refused ? Theme.warn : Theme.line), lineWidth: refused ? 2 : 1)
            context.draw(Text("GEAR").font(Theme.label(9)).foregroundColor(Theme.faint), at: CGPoint(x: box.midX, y: box.minY + 12), anchor: .center)
            let numeral = Text(live.gear == 0 ? "N" : "\(live.gear)")
                .font(.system(size: 46, weight: .semibold, design: .rounded))
                .foregroundColor(refused ? Theme.warn : (live.gear == 0 ? Theme.dim : Theme.text))
            context.draw(numeral, at: CGPoint(x: box.midX, y: box.midY + 8), anchor: .center)

            let top = box.maxY + 14, bottom = size.height - 18
            guard bottom - top > 20 else { return }
            let bars: [(String, Double, Color)] = [("CLUTCH", live.clutch, Theme.dim), ("THROTTLE", live.telemetry.throttle, Theme.accent)]
            for (k, bar) in bars.enumerated() {
                let x = size.width * (k == 0 ? 0.27 : 0.73)
                let track = CGRect(x: x - 7, y: top, width: 14, height: bottom - top)
                context.fill(Path(roundedRect: track, cornerRadius: 2), with: .color(Theme.inset))
                context.stroke(Path(roundedRect: track, cornerRadius: 2), with: .color(Theme.line), lineWidth: 1)
                let h = (track.height - 2) * CGFloat(clamp01(bar.1))
                if h > 0.5 {
                    context.fill(Path(CGRect(x: track.minX + 1, y: track.maxY - 1 - h, width: track.width - 2, height: h)), with: .color(bar.2))
                }
                context.draw(Text(bar.0).font(Theme.label(8)).foregroundColor(Theme.faint), at: CGPoint(x: x, y: size.height - 7), anchor: .center)
            }
        }
    }
}

/// A horizontal bar with a pressure in figures. The bar's length and mark are in bar whatever the figures are in.
private struct BarGauge: View {
    let title: String
    let units: Units
    let maximumBar: Double
    let markBar: Double?
    let tint: Color
    @ObservedObject var live: LiveState
    let valueBar: (LiveState) -> Double

    var body: some View {
        Canvas { context, size in
            let v = valueBar(live)
            let maximum = maximumBar, mark = markBar
            context.draw(Text(title.uppercased()).font(Theme.label(9)).foregroundColor(Theme.faint), at: CGPoint(x: 0, y: 7), anchor: .leading)
            let figures = Text(String(format: units.pressureFormat, units.pressure(bar: v))).font(Theme.digits(15, weight: .semibold)).foregroundColor(Theme.text)
                + Text(" \(units.pressureUnit)").font(Theme.label(9)).foregroundColor(Theme.faint)
            context.draw(figures, at: CGPoint(x: size.width, y: 22), anchor: .trailing)

            let track = CGRect(x: 0, y: size.height - 9, width: size.width, height: 6)
            context.fill(Path(roundedRect: track, cornerRadius: 2), with: .color(Theme.inset))
            context.stroke(Path(roundedRect: track, cornerRadius: 2), with: .color(Theme.line), lineWidth: 1)
            let w = (track.width - 2) * CGFloat(clamp01(v / maximum))
            if w > 0.5 {
                context.fill(Path(CGRect(x: track.minX + 1, y: track.minY + 1, width: w, height: track.height - 2)), with: .color(tint))
            }
            if let mark {
                let x = track.minX + 1 + (track.width - 2) * CGFloat(clamp01(mark / maximum))
                context.fill(Path(CGRect(x: x - 0.5, y: track.minY - 3, width: 1, height: track.height + 6)), with: .color(Theme.dim))
            }
        }
        .frame(minWidth: 90, maxWidth: 260)
    }
}

/// A figure with a title and a unit.
private struct Readout: View {
    let title: String
    let unit: String
    @ObservedObject var live: LiveState
    let text: (LiveState) -> String

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title.uppercased()).font(Theme.label(9)).foregroundStyle(Theme.faint)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(text(live)).font(Theme.digits(22, weight: .semibold)).foregroundStyle(Theme.text)
                Text(unit).font(Theme.label(9)).foregroundStyle(Theme.faint)
            }
        }
        .frame(width: 96, alignment: .leading)
    }
}

private struct FuelCutLamp: View {
    @ObservedObject var live: LiveState

    var body: some View {
        let on = live.telemetry.fuelCut
        Text("FUEL CUT")
            .font(Theme.label(10))
            .tracking(0.8)
            .foregroundStyle(on ? Theme.background : Theme.faint)
            .padding(.horizontal, 9)
            .frame(height: 24)
            .background(on ? Theme.warn : Theme.inset, in: RoundedRectangle(cornerRadius: 4))
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(on ? Theme.warn : Theme.line, lineWidth: 1))
    }
}
