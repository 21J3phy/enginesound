import Foundation

/// Small numeric helpers shared by the controls and the drawing code.
func clamp01(_ v: Double) -> Double { min(max(v, 0), 1) }

func clamp(_ v: Double, _ lower: Double, _ upper: Double) -> Double { min(max(v, lower), upper) }

/// `value` wrapped into 0..<period.
func wrap(_ value: Double, _ period: Double) -> Double {
    let r = value.truncatingRemainder(dividingBy: period)
    return r < 0 ? r + period : r
}

/// Moves `value` towards `target` by at most `rise` when going up and `fall` when going down.
func approach(_ value: Double, _ target: Double, rise: Double, fall: Double) -> Double {
    target > value ? min(target, value + rise) : max(target, value - fall)
}
