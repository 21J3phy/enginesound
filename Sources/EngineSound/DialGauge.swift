import SwiftUI

/// The scale of a round gauge.
struct DialSpec: Equatable {
    var title: String
    var unit: String
    var maximum: Double
    var majorStep: Double
    var minorPerMajor: Int
    /// The scale is red from here up.
    var redFrom: Double?
    /// Numerals show the value divided by this.
    var numeralDivisor: Double

    static func tachometer(redlineRpm: Double) -> DialSpec {
        let redline = max(redlineRpm, 1000)
        let top = max(((redline + 500) / 1000).rounded(.up) * 1000, 2000)
        return DialSpec(title: "RPM × 1000", unit: "rpm", maximum: top, majorStep: 1000, minorPerMajor: 4, redFrom: redline, numeralDivisor: 1000)
    }

    static func speedometer(maximum: Double, unit: String) -> DialSpec {
        let step = maximum > 200 ? 40.0 : maximum > 100 ? 20 : 10
        return DialSpec(title: unit, unit: unit, maximum: maximum, majorStep: step, minorPerMajor: step == 40 ? 4 : 2, redFrom: nil, numeralDivisor: 1)
    }

    /// The scale sweeps 270 degrees clockwise from lower left.
    static func angle(_ fraction: Double) -> Double { (135 + 270 * clamp01(fraction)) * .pi / 180 }
}

/// A round gauge: a face that is drawn once and a needle that is drawn every frame.
struct DialGauge: View {
    let spec: DialSpec
    let live: LiveState
    let value: (LiveState) -> Double
    let readout: (LiveState) -> String

    var body: some View {
        ZStack {
            DialFace(spec: spec).equatable()
            DialNeedle(spec: spec, live: live, value: value, readout: readout)
        }
        .aspectRatio(1, contentMode: .fit)
    }
}

private struct DialFace: View, Equatable {
    let spec: DialSpec

    var body: some View {
        Canvas { context, size in
            let centre = CGPoint(x: size.width / 2, y: size.height / 2)
            let radius = min(size.width, size.height) / 2 - 3
            guard radius > 20, spec.maximum > 0, spec.majorStep > 0 else { return }

            func point(_ value: Double, _ r: CGFloat) -> CGPoint {
                let a = DialSpec.angle(value / spec.maximum)
                return CGPoint(x: centre.x + r * CGFloat(cos(a)), y: centre.y + r * CGFloat(sin(a)))
            }
            func arc(from: Double, to: Double, _ r: CGFloat) -> Path {
                var path = Path()
                path.addArc(center: centre, radius: r,
                            startAngle: .radians(DialSpec.angle(from / spec.maximum)),
                            endAngle: .radians(DialSpec.angle(to / spec.maximum)), clockwise: false)
                return path
            }

            context.fill(Path(ellipseIn: CGRect(x: centre.x - radius, y: centre.y - radius, width: radius * 2, height: radius * 2)), with: .color(Theme.inset))
            context.stroke(arc(from: 0, to: spec.maximum, radius - 0.5), with: .color(Theme.line), lineWidth: 1)
            if let red = spec.redFrom, red < spec.maximum {
                context.stroke(arc(from: red, to: spec.maximum, radius - 4), with: .color(Theme.warn), style: StrokeStyle(lineWidth: 4))
            }

            let minor = spec.majorStep / Double(max(spec.minorPerMajor, 1))
            let steps = Int((spec.maximum / minor).rounded())
            for i in 0...max(steps, 0) {
                let v = Double(i) * minor
                let major = i % max(spec.minorPerMajor, 1) == 0
                let red = spec.redFrom.map { v >= $0 - 1e-6 } ?? false
                var tick = Path()
                tick.move(to: point(v, radius - 8))
                tick.addLine(to: point(v, radius - (major ? 20 : 13)))
                context.stroke(tick, with: .color(red ? Theme.warn : (major ? Theme.text : Theme.faint)), lineWidth: major ? 1.6 : 1)
                if major {
                    let numeral = Text(String(format: "%.0f", v / spec.numeralDivisor))
                        .font(Theme.digits(min(13, radius * 0.13)))
                        .foregroundColor(red ? Theme.warn : Theme.dim)
                    context.draw(numeral, at: point(v, radius - 33), anchor: .center)
                }
            }
            context.draw(Text(spec.title).font(Theme.label(9)).foregroundColor(Theme.faint),
                         at: CGPoint(x: centre.x, y: centre.y - radius * 0.34), anchor: .center)
        }
    }
}

private struct DialNeedle: View {
    let spec: DialSpec
    @ObservedObject var live: LiveState
    let value: (LiveState) -> Double
    let readout: (LiveState) -> String

    var body: some View {
        Canvas { context, size in
            let centre = CGPoint(x: size.width / 2, y: size.height / 2)
            let radius = min(size.width, size.height) / 2 - 3
            guard radius > 20, spec.maximum > 0 else { return }
            let a = DialSpec.angle(value(live) / spec.maximum)
            let dx = CGFloat(cos(a)), dy = CGFloat(sin(a))

            context.draw(Text(readout(live)).font(Theme.digits(radius * 0.24, weight: .semibold)).foregroundColor(Theme.text),
                         at: CGPoint(x: centre.x, y: centre.y + radius * 0.50), anchor: .center)
            context.draw(Text(spec.unit).font(Theme.label(9)).foregroundColor(Theme.faint),
                         at: CGPoint(x: centre.x, y: centre.y + radius * 0.72), anchor: .center)

            var needle = Path()
            needle.move(to: CGPoint(x: centre.x - dx * radius * 0.14, y: centre.y - dy * radius * 0.14))
            needle.addLine(to: CGPoint(x: centre.x + dx * (radius - 10), y: centre.y + dy * (radius - 10)))
            context.stroke(needle, with: .color(Theme.accent), style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
            let hub = radius * 0.07
            context.fill(Path(ellipseIn: CGRect(x: centre.x - hub, y: centre.y - hub, width: hub * 2, height: hub * 2)), with: .color(Theme.line))
            context.stroke(Path(ellipseIn: CGRect(x: centre.x - hub, y: centre.y - hub, width: hub * 2, height: hub * 2)), with: .color(Theme.faint), lineWidth: 1)
        }
    }
}
