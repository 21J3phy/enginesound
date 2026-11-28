import Foundation

/// What the driver is holding down or has set, from the keyboard and the on-screen controls.
struct DrivingInput {
    var throttleKey = false
    var halfThrottle = false
    var brakeKey = false
    var brakeButton = false
    var clutchKey = false
    var starterKey = false
    var starterButton = false
    /// The on-screen throttle slider: a steady opening that stays where it is put.
    var steadyThrottle = 0.0
    /// The on-screen clutch slider: 1 is the pedal fully down.
    var clutchSlider = 0.0

    mutating func releaseHeld() {
        throttleKey = false
        halfThrottle = false
        brakeKey = false
        brakeButton = false
        clutchKey = false
        starterKey = false
        starterButton = false
    }
}

/// Turns the driver's input into pedal positions and a gear, once per frame.
/// Holds the throttle ramps, the rule that a gear change needs the clutch, and the auto clutch.
struct DrivingControls {
    var input = DrivingInput()
    var autoClutch = true

    private(set) var throttle = 0.0
    private(set) var brake = 0.0
    /// 0 engaged, 1 pedal fully down.
    private(set) var clutch = 0.0
    /// 0 is neutral.
    private(set) var gear = 0
    /// 1 just after a gear change was refused, falling to 0.
    private(set) var gearRefused = 0.0
    var starter: Bool { input.starterKey || input.starterButton }

    private struct GearChange {
        var target: Int
        var liftThrottle: Bool
        var elapsed = 0.0
        var done = false
    }

    private var keyThrottle = 0.0
    private var keyClutch = 0.0
    private var autoPedal = 0.0
    private var lift = 0.0
    private var change: GearChange?
    /// True while the auto clutch is holding or slipping the clutch near idle, as when pulling away.
    private var pullingAway = false

    private static let throttleRise = 0.15
    private static let throttleFall = 0.10
    /// An auto clutch gear change: pedal down, gear in, pedal up.
    private static let changeHold = 0.17
    private static let changeTime = 0.26

    mutating func reset() {
        let auto = autoClutch
        self = DrivingControls()
        autoClutch = auto
    }

    mutating func shift(by step: Int, gearCount: Int) {
        requestGear((change?.target ?? gear) + step, gearCount: gearCount)
    }

    mutating func requestGear(_ wanted: Int, gearCount: Int) {
        let target = min(max(wanted, 0), max(gearCount, 0))
        guard target != (change?.target ?? gear) else { return }
        if autoClutch {
            if var pending = change, !pending.done {
                pending.target = target
                change = pending
            } else {
                change = GearChange(target: target, liftThrottle: gear != 0 && target > gear)
            }
        } else if clutch > 0.5 {
            gear = target
        } else {
            gearRefused = 1
        }
    }

    mutating func step(dt rawDt: Double, rpm: Double, idleRpm: Double, speedKmh: Double) {
        let dt = clamp(rawDt, 0, 0.1)

        let keyTarget = input.throttleKey ? (input.halfThrottle ? 0.5 : 1.0) : 0.0
        keyThrottle = approach(keyThrottle, keyTarget, rise: dt / Self.throttleRise, fall: dt / Self.throttleFall)
        keyClutch = approach(keyClutch, input.clutchKey ? 1 : 0, rise: dt / 0.06, fall: dt / 0.12)
        let manualPedal = max(keyClutch, clamp01(input.clutchSlider))

        var pedalTarget = 0.0
        var holdForChange = false
        var lifting = false
        if autoClutch {
            if var c = change {
                c.elapsed += dt
                if !c.done, max(autoPedal, manualPedal) > 0.5 {
                    let fromRest = gear == 0 || speedKmh < 3
                    gear = c.target
                    c.done = true
                    pullingAway = gear != 0 && (fromRest || rpm < idleRpm * 1.12)
                }
                holdForChange = !c.done || c.elapsed < Self.changeHold
                lifting = c.liftThrottle && holdForChange
                change = c.done && c.elapsed >= Self.changeTime ? nil : c
            }
            if gear != 0 {
                if !pullingAway, rpm < idleRpm * 1.12 { pullingAway = true }
                if pullingAway {
                    // The clutch bites as the throttle opens and the engine pulls clear of idle; with more throttle
                    // it is let in over a wider range of speed, so a hard start slips the clutch at higher revs.
                    let range = idleRpm * (0.5 + 0.8 * throttle)
                    let bite = clamp01(throttle * 4) * clamp01((rpm - idleRpm * 1.05) / max(range, 1))
                    pedalTarget = 1 - bite
                    if bite >= 1, autoPedal < 0.02 { pullingAway = false }
                }
            } else {
                pullingAway = false
            }
            if holdForChange { pedalTarget = 1 }
        } else {
            change = nil
            pullingAway = false
        }
        let changing = change != nil
        autoPedal = approach(autoPedal, pedalTarget, rise: dt / (changing ? 0.06 : 0.12), fall: dt / (changing ? 0.08 : 0.5))
        clutch = max(manualPedal, autoPedal)

        lift = approach(lift, lifting ? 1 : 0, rise: dt / 0.04, fall: dt / 0.06)
        throttle = max(keyThrottle, clamp01(input.steadyThrottle)) * (1 - lift)

        let braking = input.brakeKey || input.brakeButton
        brake = approach(brake, braking ? 1 : 0, rise: dt / 0.08, fall: dt / 0.08)
        gearRefused = max(0, gearRefused - dt / 0.7)
    }
}
