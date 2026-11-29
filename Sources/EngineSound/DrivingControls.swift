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
/// Holds the throttle ramps, the rule that a gear change needs the clutch, the auto clutch, and the paddle-shift gearbox.
struct DrivingControls {
    var input = DrivingInput()
    var autoClutch = true
    /// Paddle shift: gear changes need no clutch. The gearbox opens and closes the clutch itself, cuts the spark on the way up
    /// and blips the throttle on the way down. It also works the clutch near idle, as the auto clutch does.
    var paddles = false
    var ratios: [Double] = []
    var redlineRpm = 8000.0

    /// Share of cylinders whose spark the gearbox is cutting, 0...1.
    private(set) var sparkCut = 0.0

    private(set) var throttle = 0.0
    /// The driver's own throttle, without the gearbox's blip: what the clutch's pulling-away rule answers to.
    private var driverThrottle = 0.0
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

    private struct PaddleShift {
        var target: Int
        var up: Bool
        /// Engine speed the new gear will want, for the blip on the way down.
        var targetRpm: Double
        var elapsed = 0.0
        var engaged = false
    }
    private var paddle: PaddleShift?
    private var blip = 0.0
    private var lastRpm = 0.0
    private var lastIdle = 800.0
    private var lastSpeed = 0.0

    /// A foot never presses a pedal the same way twice: each press and each release takes its own time.
    private var footRise = 0.15
    private var footFall = 0.10
    private var wasPressed = false
    private var sway = 0.0
    private var generator = SystemRandomNumberGenerator()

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
        let auto = autoClutch, paddles = paddles
        self = DrivingControls()
        autoClutch = auto
        self.paddles = paddles
    }

    mutating func shift(by step: Int, gearCount: Int) {
        requestGear((change?.target ?? gear) + step, gearCount: gearCount)
    }

    mutating func requestGear(_ wanted: Int, gearCount: Int) {
        let target = min(max(wanted, 0), max(gearCount, 0))
        guard target != (change?.target ?? paddle?.target ?? gear) else { return }
        if paddles, gear >= 1, target >= 1, change == nil {
            // A paddle: one gear at a time, refused while the last change is still under way or if the engine would over-rev.
            if let p = paddle, !p.engaged { return }
            let from = paddle?.target ?? gear
            guard abs(target - from) == 1, from - 1 < ratios.count, target - 1 < ratios.count else { gearRefused = 1; return }
            let predicted = lastRpm * ratios[target - 1] / ratios[from - 1]
            if target < from, predicted > redlineRpm - 100 { gearRefused = 1; return }
            gear = from
            // no blip when the lower gear wants barely more than idle: the clutch simply takes up the difference
            // ... nor at walking pace, where the clutch will stay open and there is nothing to match
            paddle = PaddleShift(target: target, up: target > from, targetRpm: predicted < lastIdle * 1.6 || lastSpeed < 12 ? 0 : predicted)
            return
        }
        if autoClutch || paddles {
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

        lastRpm = rpm
        lastIdle = idleRpm
        lastSpeed = speedKmh
        let keyTarget = input.throttleKey ? (input.halfThrottle ? 0.5 : 1.0) : 0.0
        if input.throttleKey != wasPressed {
            if input.throttleKey { footRise = Double.random(in: 0.09...0.22, using: &generator) }
            else { footFall = Double.random(in: 0.06...0.15, using: &generator) }
            wasPressed = input.throttleKey
        }
        keyThrottle = approach(keyThrottle, keyTarget, rise: dt / footRise, fall: dt / footFall)
        // and a foot holding part throttle is never quite still
        sway += dt
        let held = keyThrottle > 0.02 && keyThrottle < 0.97 && abs(keyThrottle - keyTarget) < 0.01
        let footSway = held ? 0.008 * sin(2 * .pi * 1.3 * sway) + 0.005 * sin(2 * .pi * 2.9 * sway + 1.1) : 0
        keyClutch = approach(keyClutch, input.clutchKey ? 1 : 0, rise: dt / 0.06, fall: dt / 0.12)
        let manualPedal = max(keyClutch, clamp01(input.clutchSlider))

        var pedalTarget = 0.0
        var holdForChange = false
        var lifting = false
        var cutTarget = 0.0
        var blipTarget = 0.0
        var paddleShifting = false
        if var p = paddle {
            // The paddle gearbox: clutch open in a couple of hundredths, gear across, clutch closed again.
            paddleShifting = true
            p.elapsed += dt
            if !p.engaged {
                pedalTarget = 1
                if p.up {
                    cutTarget = 1                                           // the torque cut: no flare while the clutch is open
                    if autoPedal > 0.6 || p.elapsed > 0.06 { gear = p.target; p.engaged = true; p.elapsed = 0 }
                } else {
                    // up to the speed the lower gear will need, easing off just short of it (a free engine overshoots)
                    blipTarget = rpm < p.targetRpm * 0.93 ? clamp01((p.targetRpm - rpm) / 2000) : 0
                    if (autoPedal > 0.6 && rpm >= p.targetRpm * 0.96) || p.elapsed > 0.35 { gear = p.target; p.engaged = true; p.elapsed = 0 }
                }
            } else if p.up && p.elapsed < 0.03 {
                cutTarget = 1
            }
            if p.engaged && (speedKmh < 12 || rpm < idleRpm * 1.15 || (!p.up && p.targetRpm > 0 && p.targetRpm < idleRpm * 1.3)) {
                // Nearly stopped: the gearbox hands the clutch back to its pulling-away rule rather than clamp it shut.
                paddle = nil
                paddleShifting = false
                cutTarget = 0
                pullingAway = true
            } else {
                paddle = p.engaged && autoPedal < 0.03 ? nil : p
                pullingAway = false
            }
        }
        if (autoClutch || paddles) && !paddleShifting {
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
                    let range = idleRpm * (0.5 + 0.8 * driverThrottle)
                    let bite = clamp01(driverThrottle * 4) * clamp01((rpm - idleRpm * 1.05) / max(range, 1))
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
        if paddleShifting {
            autoPedal = approach(autoPedal, pedalTarget, rise: dt / 0.025, fall: dt / ((paddle?.up ?? true) ? 0.07 : 0.10))
        } else {
            autoPedal = approach(autoPedal, pedalTarget, rise: dt / (changing ? 0.06 : 0.12), fall: dt / (changing ? 0.08 : 0.5))
        }
        clutch = max(manualPedal, autoPedal)
        sparkCut = cutTarget
        blip = approach(blip, blipTarget, rise: dt / 0.03, fall: dt / 0.05)

        lift = approach(lift, lifting ? 1 : 0, rise: dt / 0.04, fall: dt / 0.06)
        throttle = max(clamp01(keyThrottle + footSway), clamp01(input.steadyThrottle)) * (1 - lift)
        driverThrottle = throttle
        throttle = max(throttle, blip)

        let braking = input.brakeKey || input.brakeButton
        brake = approach(brake, braking ? 1 : 0, rise: dt / 0.08, fall: dt / 0.08)
        gearRefused = max(0, gearRefused - dt / 0.7)
    }
}
