import CoreGraphics
import EngineKit
import Foundation

/// Piston and valve motion for one cylinder from its phase: crank degrees after firing top dead centre, 0..720.
enum Kinematics {
    /// Distance from the crank centre to the piston pin along the cylinder axis (slider-crank).
    static func pinHeight(phase: Double, crankRadius r: Double, rod l: Double) -> Double {
        let a = phase * .pi / 180
        let s = r * sin(a)
        return r * cos(a) + max(l * l - s * s, 0).squareRoot()
    }

    /// Share of full lift, 0..1. The intake valve opens before the gas-exchange top dead centre (360) and closes after the next bottom dead centre (540).
    static func intakeLift(_ valve: EngineDefinition.Valve, phase: Double) -> Double {
        lift(phase: phase, opens: 360 - valve.open, closes: 540 + valve.close)
    }

    /// The exhaust valve opens before bottom dead centre of the power stroke (180) and closes after the gas-exchange top dead centre (360).
    static func exhaustLift(_ valve: EngineDefinition.Valve, phase: Double) -> Double {
        lift(phase: phase, opens: 180 - valve.open, closes: 360 + valve.close)
    }

    private static func lift(phase: Double, opens: Double, closes: Double) -> Double {
        let duration = closes - opens
        guard duration > 0 else { return 0 }
        let since = wrap(phase - opens, 720)
        guard since < duration else { return 0 }
        let s = sin(.pi * since / duration)
        return s * s
    }
}

/// How an engine is laid out for the end-on cutaway: one slice per position along the crankshaft,
/// each showing the cylinders of every bank at that position.
struct EngineLayout {
    struct Cylinder {
        let index: Int
        /// Tilt from upright in radians, positive to the right.
        let bank: Double
        /// Crank angle at which this cylinder is at firing top dead centre.
        let firing: Double
    }

    let cylinders: [Cylinder]
    /// Cylinder indices per slice.
    let slices: [[Int]]
    let bore: Double
    let crankRadius: Double
    let rod: Double
    let intake: EngineDefinition.Valve
    let exhaust: EngineDefinition.Valve

    // Lengths along a cylinder axis, measured from the crank centre.
    let pinToCrown: Double
    let skirt: Double
    let linerBottom: Double
    let deck: Double
    let headHeight: Double
    let top: Double
    let wall: Double
    let caseRadius: Double

    // Extent of one slice with the crank centre at the origin, y up.
    let minX: Double, maxX: Double, minY: Double, maxY: Double

    init(_ info: EngineInfo) {
        let count = max(info.cylinders, 0)
        let b = max(info.bore, 0.01)
        let r = max(info.stroke, 0.01) / 2
        let l = max(info.rod, r * 1.5)
        bore = b
        crankRadius = r
        rod = l
        intake = info.intakeValve
        exhaust = info.exhaustValve

        let bankDeg = (0..<count).map { info.bankDeg.indices.contains($0) ? info.bankDeg[$0] : 0 }
        let firingDeg = (0..<count).map { info.firingDeg.indices.contains($0) ? info.firingDeg[$0] : Double($0) * 720 / Double(max(count, 1)) }
        cylinders = (0..<count).map { Cylinder(index: $0, bank: bankDeg[$0] * .pi / 180, firing: firingDeg[$0]) }

        pinToCrown = 0.38 * b
        skirt = 0.30 * b
        wall = 0.08 * b
        caseRadius = r + 0.34 * b
        linerBottom = max(l - r - 0.12 * b, caseRadius * 0.9)
        deck = r + l + pinToCrown + max(info.stroke, 0.01) / 9
        headHeight = 0.40 * b
        top = deck + 0.95 * b

        slices = Self.slices(bankDeg: bankDeg, firingDeg: firingDeg)

        var x0 = -caseRadius, x1 = caseRadius, y0 = -caseRadius, y1 = caseRadius
        let half = b / 2 + wall
        for c in cylinders {
            let ax = sin(c.bank), ay = cos(c.bank)
            for (u, v) in [(-half, linerBottom), (half, linerBottom), (-half, top), (half, top)] {
                let x = u * ay + v * ax, y = -u * ax + v * ay
                x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y)
            }
        }
        minX = x0; maxX = x1; minY = y0; maxY = y1
    }

    func phase(of cylinder: Cylinder, crankDeg: Double) -> Double {
        wrap(crankDeg - cylinder.firing, 720)
    }

    /// Columns, rows and points per metre that draw every slice as large as fits in `size`.
    func grid(in size: CGSize) -> (columns: Int, rows: Int, scale: Double) {
        let count = slices.count
        let width = maxX - minX, height = maxY - minY
        guard count > 0, width > 0, height > 0, size.width > 0, size.height > 0 else { return (1, 1, 0) }
        var best = (columns: count, rows: 1, scale: 0.0)
        for rows in 1...min(count, 3) {
            let columns = Int((Double(count) / Double(rows)).rounded(.up))
            let scale = min(Double(size.width) / Double(columns) / width, Double(size.height) / Double(rows) / height) * 0.94
            if scale > best.scale * 1.02 { best = (columns, rows, scale) }
        }
        return best
    }

    /// Cylinders sharing a tilt form a bank. A slice takes one cylinder from each bank: where it can, the one on the same
    /// crankpin (a V engine), or for banks lying opposite each other the one on the opposed crankpin (a boxer).
    /// The Engine definition does not say where a cylinder sits along the crankshaft, so this pairing is for the drawing only.
    private static func slices(bankDeg: [Double], firingDeg: [Double]) -> [[Int]] {
        var banks: [(angle: Double, members: [Int])] = []
        for i in bankDeg.indices {
            if let k = banks.firstIndex(where: { abs($0.angle - bankDeg[i]) < 0.5 }) {
                banks[k].members.append(i)
            } else {
                banks.append((bankDeg[i], [i]))
            }
        }
        guard let first = banks.first else { return [] }
        let rows = banks.map { $0.members.count }.max() ?? 0
        var slices = Array(repeating: [Int](), count: rows)
        for (row, i) in first.members.enumerated() { slices[row].append(i) }

        // With the crank turning as drawn, a cylinder's crankpin sits at (bank + firing) when the crank angle is 0.
        func pin(_ i: Int) -> Double { wrap(bankDeg[i] + firingDeg[i], 360) }
        func apart(_ a: Double, _ b: Double) -> Double { abs(wrap(a - b + 180, 360) - 180) }

        for bank in banks.dropFirst() {
            var free = bank.members
            let opposite = abs(abs(bank.angle - first.angle) - 180) < 1
            for row in 0..<rows where !free.isEmpty {
                var pick = 0
                if row < first.members.count {
                    let reference = pin(first.members[row])
                    let same = free.firstIndex { apart(pin($0), reference) < 1 }
                    let across = free.firstIndex { apart(pin($0), reference + 180) < 1 }
                    pick = (opposite ? across ?? same : same ?? across) ?? 0
                }
                slices[row].append(free.remove(at: pick))
            }
        }
        return slices
    }
}

/// Cylinder pressure remembered by crank phase, so the slow motion view can tint each chamber for the angle it is drawing
/// rather than the angle the engine is really at.
struct ChamberPressureMap {
    private static let bins = 48
    private var values: [Double] = []
    private var known: [Bool] = []
    private var cylinders = 0

    mutating func reset(cylinders count: Int) {
        cylinders = max(count, 0)
        values = Array(repeating: 1, count: cylinders * Self.bins)
        known = Array(repeating: false, count: cylinders * Self.bins)
    }

    mutating func record(cylinder: Int, phase: Double, bar: Double) {
        guard cylinder >= 0, cylinder < cylinders else { return }
        let k = cylinder * Self.bins + min(Int(wrap(phase, 720) / 720 * Double(Self.bins)), Self.bins - 1)
        values[k] = known[k] ? values[k] + (bar - values[k]) * 0.5 : bar
        known[k] = true
    }

    /// Pressure at `phase`, interpolated between the bins on either side; 1 bar where nothing has been seen yet.
    func bar(cylinder: Int, phase: Double) -> Double {
        guard cylinder >= 0, cylinder < cylinders else { return 1 }
        let position = wrap(phase, 720) / 720 * Double(Self.bins) - 0.5
        let lower = Int(position.rounded(.down))
        let t = position - Double(lower)
        let a = cylinder * Self.bins + (lower + Self.bins) % Self.bins
        let b = cylinder * Self.bins + (lower + 1 + Self.bins) % Self.bins
        return values[a] * (1 - t) + values[b] * t
    }
}
