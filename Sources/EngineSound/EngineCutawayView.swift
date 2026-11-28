import SwiftUI

/// The engine seen end-on and cut open: one slice per position along the crankshaft, drawn every frame from the crank angle.
struct EngineCutawayView: View {
    let layout: EngineLayout
    @ObservedObject var live: LiveState

    var body: some View {
        Canvas { context, size in
            let grid = layout.grid(in: size)
            guard grid.scale > 0 else { return }
            let cellWidth = size.width / CGFloat(grid.columns), cellHeight = size.height / CGFloat(grid.rows)
            let midX = (layout.minX + layout.maxX) / 2, midY = (layout.minY + layout.maxY) / 2
            for (k, slice) in layout.slices.enumerated() {
                let inRow = min(grid.columns, layout.slices.count - (k / grid.columns) * grid.columns)
                let shift = CGFloat(grid.columns - inRow) * cellWidth / 2   // centres a short last row
                let cx = (CGFloat(k % grid.columns) + 0.5) * cellWidth + shift
                let cy = (CGFloat(k / grid.columns) + 0.5) * cellHeight
                let origin = CGPoint(x: cx - CGFloat(midX * grid.scale), y: cy + CGFloat(midY * grid.scale))
                draw(slice: slice, origin: origin, scale: grid.scale, in: &context)
            }
        }
    }

    // MARK: colours

    private static let block = Color(white: 0.20)
    private static let blockEdge = Color(white: 0.34)
    private static let piston = Color(white: 0.63)
    private static let pistonEdge = Color(white: 0.30)
    private static let rod = Color(white: 0.47)
    private static let web = Color(white: 0.33)
    private static let journal = Color(white: 0.72)
    private static let valve = Color(white: 0.80)

    /// Dark at atmospheric pressure, cooler below it, through amber to bright orange at combustion pressure.
    private static func chamberColour(bar: Double) -> Color {
        let rest = (r: 0.09, g: 0.11, b: 0.14)
        let target: (r: Double, g: Double, b: Double)
        let t: Double
        if bar < 1 {
            target = (0.10, 0.22, 0.36)
            t = clamp01(1 - bar)
        } else {
            target = (0.99, 0.50, 0.16)
            t = pow(clamp01(log(max(bar, 1)) / log(80)), 1.5)
        }
        return Color(red: rest.r + (target.r - rest.r) * t, green: rest.g + (target.g - rest.g) * t, blue: rest.b + (target.b - rest.b) * t)
    }

    // MARK: drawing

    /// Maps a cylinder's own coordinates (u across the bore, v along the axis from the crank centre) to the canvas.
    private struct Frame {
        let origin: CGPoint
        let scale: Double
        let ax: Double, ay: Double

        init(origin: CGPoint, scale: Double, bank: Double) {
            self.origin = origin
            self.scale = scale
            ax = sin(bank)
            ay = cos(bank)
        }

        func point(_ u: Double, _ v: Double) -> CGPoint {
            let x = u * ay + v * ax, y = -u * ax + v * ay
            return CGPoint(x: origin.x + CGFloat(x * scale), y: origin.y - CGFloat(y * scale))
        }

        func polygon(_ points: [(Double, Double)]) -> Path {
            var path = Path()
            for (k, p) in points.enumerated() {
                if k == 0 { path.move(to: point(p.0, p.1)) } else { path.addLine(to: point(p.0, p.1)) }
            }
            path.closeSubpath()
            return path
        }

        func box(_ u0: Double, _ v0: Double, _ u1: Double, _ v1: Double) -> Path {
            polygon([(u0, v0), (u1, v0), (u1, v1), (u0, v1)])
        }

        func circle(_ u: Double, _ v: Double, _ radius: Double) -> Path {
            let c = point(u, v), r = CGFloat(radius * scale)
            return Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r))
        }
    }

    private func draw(slice: [Int], origin: CGPoint, scale: Double, in context: inout GraphicsContext) {
        let b = layout.bore, r = layout.crankRadius
        let upright = Frame(origin: origin, scale: scale, bank: 0)
        let line = max(1, CGFloat(0.012 * b * scale))

        // Crankcase.
        context.fill(upright.circle(0, 0, layout.caseRadius), with: .color(Theme.inset))
        context.stroke(upright.circle(0, 0, layout.caseRadius), with: .color(Self.blockEdge), lineWidth: line)

        let members = slice.compactMap { layout.cylinders.indices.contains($0) ? layout.cylinders[$0] : nil }
        for c in members {
            drawCylinder(c, frame: Frame(origin: origin, scale: scale, bank: c.bank), line: line, in: &context)
        }

        // Crank webs and counterweights, one per crankpin position in this slice.
        var pins: [(u: Double, v: Double)] = []
        for c in members {
            // The pin leads the cylinder axis by the phase, turning from the right bank towards the left.
            let a = c.bank - layout.phase(of: c, crankDeg: live.crankDeg) * .pi / 180
            let pin = (u: r * sin(a), v: r * cos(a))
            if !pins.contains(where: { hypot($0.u - pin.u, $0.v - pin.v) < r * 0.05 }) { pins.append(pin) }
        }
        for pin in pins {
            let dx = pin.u / r, dy = pin.v / r
            var weight = Path()
            let away = atan2(-dy, -dx)
            let centre = upright.point(0, 0)
            weight.move(to: centre)
            // The canvas's y points down and the engine's up, so the angle changes sign.
            weight.addArc(center: centre, radius: CGFloat((r + 0.26 * b) * scale),
                          startAngle: .radians(-away - 0.95), endAngle: .radians(-away + 0.95), clockwise: false)
            weight.closeSubpath()
            context.fill(weight, with: .color(Self.web))
            var arm = Path()
            arm.move(to: centre)
            arm.addLine(to: upright.point(pin.u, pin.v))
            context.stroke(arm, with: .color(Self.web), style: StrokeStyle(lineWidth: CGFloat(0.40 * b * scale), lineCap: .round))
        }

        // Connecting rods, from each crankpin to its piston pin.
        for c in members {
            let phase = layout.phase(of: c, crankDeg: live.crankDeg)
            let frame = Frame(origin: origin, scale: scale, bank: c.bank)
            let a = phase * .pi / 180
            let big = frame.point(-r * sin(a), r * cos(a))
            let small = frame.point(0, Kinematics.pinHeight(phase: phase, crankRadius: r, rod: layout.rod))
            var shank = Path()
            shank.move(to: big)
            shank.addLine(to: small)
            context.stroke(shank, with: .color(Self.rod), style: StrokeStyle(lineWidth: CGFloat(0.15 * b * scale), lineCap: .round))
            let bigR = CGFloat(0.25 * b * scale), smallR = CGFloat(0.13 * b * scale)
            context.fill(Path(ellipseIn: CGRect(x: big.x - bigR, y: big.y - bigR, width: 2 * bigR, height: 2 * bigR)), with: .color(Self.rod))
            context.fill(Path(ellipseIn: CGRect(x: small.x - smallR, y: small.y - smallR, width: 2 * smallR, height: 2 * smallR)), with: .color(Self.rod))
            let pinR = CGFloat(0.08 * b * scale)
            context.fill(Path(ellipseIn: CGRect(x: small.x - pinR, y: small.y - pinR, width: 2 * pinR, height: 2 * pinR)), with: .color(Self.journal))
        }
        for pin in pins {
            context.fill(upright.circle(pin.u, pin.v, 0.16 * b), with: .color(Self.journal))
        }
        context.fill(upright.circle(0, 0, 0.20 * b), with: .color(Self.journal))
        context.stroke(upright.circle(0, 0, 0.20 * b), with: .color(Self.pistonEdge), lineWidth: line)
    }

    private func drawCylinder(_ c: EngineLayout.Cylinder, frame: Frame, line: CGFloat, in context: inout GraphicsContext) {
        let b = layout.bore, half = b / 2, wall = layout.wall
        let deck = layout.deck, bottom = layout.linerBottom
        let phase = layout.phase(of: c, crankDeg: live.crankDeg)
        let pin = Kinematics.pinHeight(phase: phase, crankRadius: layout.crankRadius, rod: layout.rod)
        let crown = pin + layout.pinToCrown
        let pressure = live.chamberBar.indices.contains(c.index) ? live.chamberBar[c.index] : 1

        // Bore, and the gas above the piston tinted by its pressure.
        context.fill(frame.box(-half, bottom, half, deck), with: .color(Theme.inset))
        context.fill(frame.box(-half, crown, half, deck), with: .color(Self.chamberColour(bar: pressure)))

        // Liner walls and head.
        let headTop = deck + layout.headHeight
        context.fill(frame.box(-half - wall, bottom, -half, deck), with: .color(Self.block))
        context.fill(frame.box(half, bottom, half + wall, deck), with: .color(Self.block))
        let head = frame.box(-half - wall, deck, half + wall, headTop)
        context.fill(head, with: .color(Self.block))

        // The intake side faces the middle of the engine, so the banks of a V breathe from the valley.
        let intakeSide: Double = c.bank > 0.01 ? -1 : 1
        let intakeLift = Kinematics.intakeLift(layout.intake, phase: phase)
        let exhaustLift = Kinematics.exhaustLift(layout.exhaust, phase: phase)
        let valves: [(side: Double, share: Double, valve: Double, lift: Double, tint: Color)] = [
            (intakeSide, intakeLift, layout.intake.diameter, layout.intake.lift, Theme.intake),
            (-intakeSide, exhaustLift, layout.exhaust.diameter, layout.exhaust.lift, Theme.exhaust),
        ]
        for v in valves {
            let centre = 0.25 * b
            let halfHead = min(max(v.valve, 0.1 * b), 0.42 * b) / 2
            let s = v.side
            // Port: from the valve seat up and out through the side of the head.
            let port = frame.polygon([
                (s * (centre - halfHead * 0.8), deck), (s * (centre + halfHead * 0.8), deck),
                (s * (half + wall), deck + 0.10 * b), (s * (half + wall), deck + 0.31 * b),
                (s * (centre - halfHead * 0.8), deck + 0.22 * b),
            ])
            context.fill(port, with: .color(Theme.inset))
            context.fill(port, with: .color(v.tint.opacity(0.10 + 0.55 * v.share)))
        }
        context.stroke(head, with: .color(Self.blockEdge), lineWidth: line)
        context.stroke(frame.box(-half - wall, bottom, half + wall, deck), with: .color(Self.blockEdge), lineWidth: line)

        // Spark plug, with the spark around firing top dead centre.
        context.fill(frame.box(-0.025 * b, deck - 0.02 * b, 0.025 * b, headTop + 0.10 * b), with: .color(Self.blockEdge))
        if live.telemetry.running, !live.telemetry.fuelCut, phase < 14 || phase > 712 {
            context.fill(frame.circle(0, deck - 0.04 * b, 0.05 * b), with: .color(Color(red: 1, green: 0.93, blue: 0.75)))
        }

        // Valves: head, stem and spring cap, dropping into the chamber by their lift.
        let thickness = 0.04 * b
        for v in valves {
            let centre = v.side * 0.25 * b
            let halfHead = min(max(v.valve, 0.1 * b), 0.42 * b) / 2
            let room = max(deck - crown - thickness - 0.01 * b, 0)
            let drop = min(max(v.lift, 0) * v.share, room)
            context.fill(frame.box(centre - 0.022 * b, deck - drop, centre + 0.022 * b, headTop + 0.13 * b - drop), with: .color(Self.valve))
            context.fill(frame.box(centre - 0.07 * b, headTop + 0.10 * b - drop, centre + 0.07 * b, headTop + 0.14 * b - drop), with: .color(Self.valve))
            context.fill(frame.polygon([
                (centre - halfHead, deck - drop - thickness), (centre + halfHead, deck - drop - thickness),
                (centre + halfHead * 0.55, deck - drop), (centre - halfHead * 0.55, deck - drop),
            ]), with: .color(Self.valve))
        }

        // Piston with two ring grooves.
        let body = frame.box(-0.48 * b, pin - layout.skirt, 0.48 * b, crown)
        context.fill(body, with: .color(Self.piston))
        context.stroke(body, with: .color(Self.pistonEdge), lineWidth: line)
        for groove in [0.07, 0.14] {
            var ring = Path()
            ring.move(to: frame.point(-0.48 * b, crown - groove * b))
            ring.addLine(to: frame.point(0.48 * b, crown - groove * b))
            context.stroke(ring, with: .color(Self.pistonEdge), lineWidth: line)
        }

        context.draw(Text("\(c.index + 1)").font(Theme.label(10)).foregroundColor(Theme.dim),
                     at: frame.point(0, headTop + 0.36 * b), anchor: .center)
    }
}
