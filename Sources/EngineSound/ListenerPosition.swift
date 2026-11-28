import Foundation

/// The Listening position on the car's axes, metres: x forward, y to the car's left, z up,
/// origin on the road under the middle of the car.
struct ListenerPosition: Equatable {
    var x: Double
    var y: Double
    var z: Double

    static let nearest = 0.5
    static let farthest = 10.0
    static let heights = 0.3...1.8

    /// 3 m behind the car, 1 m to the left of its centre line, at standing ear height.
    static func standard(carLength: Double) -> ListenerPosition {
        ListenerPosition(x: -(max(carLength, 0) / 2 + 3), y: 1, z: 1.6)
    }

    /// Distance in plan from the car's outline; 0 inside it.
    func distance(carLength: Double, carWidth: Double) -> Double {
        let hx = max(carLength, 0) / 2, hy = max(carWidth, 0) / 2
        return hypot(x - clamp(x, -hx, hx), y - clamp(y, -hy, hy))
    }

    /// The same position moved, if need be, to lie between 0.5 and 10 m from the car and within the height range.
    func kept(carLength: Double, carWidth: Double) -> ListenerPosition {
        let hx = max(carLength, 0) / 2, hy = max(carWidth, 0) / 2
        let height = clamp(z, Self.heights.lowerBound, Self.heights.upperBound)
        let qx = clamp(x, -hx, hx), qy = clamp(y, -hy, hy)
        let dx = x - qx, dy = y - qy
        let d = hypot(dx, dy)
        guard d > 1e-9 else {
            // Inside the outline: leave by the nearest side.
            let sides = [(hx - x, 0), (x + hx, 1), (hy - y, 2), (y + hy, 3)]
            let nearestSide = sides.min { $0.0 < $1.0 }?.1 ?? 1
            switch nearestSide {
            case 0: return ListenerPosition(x: hx + Self.nearest, y: y, z: height)
            case 2: return ListenerPosition(x: x, y: hy + Self.nearest, z: height)
            case 3: return ListenerPosition(x: x, y: -hy - Self.nearest, z: height)
            default: return ListenerPosition(x: -hx - Self.nearest, y: y, z: height)
            }
        }
        let k = clamp(d, Self.nearest, Self.farthest) / d
        return ListenerPosition(x: qx + dx * k, y: qy + dy * k, z: height)
    }
}
