import Combine
import EngineKit
import Foundation

/// The core's telemetry as the views read it.
struct Reading {
    var rpm = 0.0
    var crankDeg = 0.0
    var speedKmh = 0.0
    var manifoldBar = 1.0
    var boostBar = 0.0
    var torqueNm = 0.0
    var powerKw = 0.0
    var throttle = 0.0
    var cpuLoad = 0.0
    var running = false
    var fuelCut = false
    var cylinderPressureBar: [Double] = []

    init() {}

    init(_ t: Simulator.Telemetry) {
        rpm = t.rpm
        crankDeg = t.crankDeg
        speedKmh = t.speedKmh
        manifoldBar = t.manifoldBar
        boostBar = t.boostBar
        torqueNm = t.torqueNm
        powerKw = t.powerKw
        throttle = t.throttle
        cpuLoad = t.cpuLoad
        running = t.running
        fuelCut = t.fuelCut
        cylinderPressureBar = t.cylinderPressureBar
    }
}

/// Everything that changes every frame: the core's telemetry, the pedals and what the meters show.
/// Filled once per frame by AppModel, which then tells the views that draw from it to redraw.
@MainActor
final class LiveState: ObservableObject {
    /// The slow motion view turns the crank this many times slower than the engine.
    static let slowMotionRatio = 40.0

    private(set) var telemetry = Reading()
    /// A copy of the telemetry refreshed ten times a second, for numbers that must stay readable.
    private(set) var shown = Reading()

    private(set) var throttle = 0.0
    private(set) var steadyThrottle = 0.0
    private(set) var clutch = 0.0
    private(set) var clutchSlider = 0.0
    private(set) var brake = 0.0
    private(set) var gear = 0
    private(set) var gearRefused = 0.0
    private(set) var starter = false

    /// The crank angle the cutaway draws, 0..720: the engine's own, or a slowed copy in the slow motion view.
    private(set) var crankDeg = 0.0
    /// Pressure in each combustion chamber at the angle being drawn, bar.
    private(set) var chamberBar: [Double] = []

    /// The core's load, 1 = no headroom, held briefly at its peaks so short spikes can be read.
    private(set) var load = 0.0
    private(set) var loadPercent = 0
    private(set) var overloaded = false

    private(set) var peakDb = -120.0
    private(set) var rmsDb = -120.0
    private(set) var clipped = false
    private(set) var faulted = false

    private var pressures = ChamberPressureMap()
    private var firing: [Double] = []
    private var frame = 0
    private var overloadHold = 0.0
    private var clipHold = 0.0
    private var clippedBlocks: Float = 0
    private var faultyBlocks: Float = 0

    func reset(for info: EngineInfo?) {
        let count = max(info?.cylinders ?? 0, 0)
        firing = (0..<count).map { i in
            guard let info, info.firingDeg.indices.contains(i) else { return 0 }
            return info.firingDeg[i]
        }
        pressures.reset(cylinders: count)
        telemetry = Reading()
        shown = telemetry
        chamberBar = Array(repeating: 1, count: count)
        crankDeg = 0
        load = 0
        loadPercent = 0
        overloadHold = 0
        overloaded = false
        drawn = nil
    }

    func update(telemetry core: Simulator.Telemetry, controls: DrivingControls, slowMotion: Bool, dt: Double) {
        let t = Reading(core)
        telemetry = t
        frame += 1
        if frame % 6 == 0 {
            shown = t
            loadPercent = Int((load * 100).rounded())
        }

        throttle = controls.throttle
        steadyThrottle = controls.input.steadyThrottle
        clutch = controls.clutch
        clutchSlider = controls.input.clutchSlider
        brake = controls.brake
        gear = controls.gear
        gearRefused = controls.gearRefused
        starter = controls.starter

        let count = min(firing.count, t.cylinderPressureBar.count)
        for i in 0..<count {
            pressures.record(cylinder: i, phase: t.crankDeg - firing[i], bar: t.cylinderPressureBar[i])
        }
        if slowMotion {
            crankDeg = wrap(crankDeg + t.rpm * 6 * dt / Self.slowMotionRatio, 720)
            chamberBar = (0..<firing.count).map { pressures.bar(cylinder: $0, phase: crankDeg - firing[$0]) }
        } else {
            crankDeg = wrap(t.crankDeg, 720)
            chamberBar = t.cylinderPressureBar
        }

        load = max(t.cpuLoad, load - dt * 0.5)
        overloadHold = t.cpuLoad > 0.9 ? 1.5 : max(0, overloadHold - dt)
        overloaded = overloadHold > 0
    }

    func update(levels: AudioOutput.Levels, dt: Double) {
        peakDb = Self.decibels(Double(levels.peak))
        rmsDb = Self.decibels(Double(levels.meanSquare).squareRoot())
        if levels.clippedBlocks != clippedBlocks {
            clippedBlocks = levels.clippedBlocks
            clipHold = 1.5
        } else {
            clipHold = max(0, clipHold - dt)
        }
        clipped = clipHold > 0
        if levels.faultyBlocks != faultyBlocks {
            faultyBlocks = levels.faultyBlocks
            faulted = true
        }
    }

    func clearFault() { faulted = false }

    /// Tells the views drawing from this object that a new frame is ready, unless it would look the same as the last:
    /// with the engine stopped and nothing pressed, nothing is redrawn.
    func publish() {
        let now = Drawn(rpm: telemetry.rpm, coreCrank: telemetry.crankDeg, crank: crankDeg, speed: telemetry.speedKmh,
                        manifold: telemetry.manifoldBar, boost: telemetry.boostBar, shownTorque: shown.torqueNm, shownPower: shown.powerKw,
                        effectiveThrottle: telemetry.throttle, fuelCut: telemetry.fuelCut, throttle: throttle, steadyThrottle: steadyThrottle,
                        clutch: clutch, clutchSlider: clutchSlider, brake: brake, gear: gear, gearRefused: gearRefused, starter: starter,
                        loadPercent: loadPercent, overloaded: overloaded, peakDb: peakDb, rmsDb: rmsDb, clipped: clipped, faulted: faulted)
        guard now != drawn else { return }
        drawn = now
        objectWillChange.send()
    }

    private struct Drawn: Equatable {
        var rpm = 0.0, coreCrank = 0.0, crank = 0.0, speed = 0.0, manifold = 0.0, boost = 0.0, shownTorque = 0.0, shownPower = 0.0
        var effectiveThrottle = 0.0
        var fuelCut = false
        var throttle = 0.0, steadyThrottle = 0.0, clutch = 0.0, clutchSlider = 0.0, brake = 0.0
        var gear = 0
        var gearRefused = 0.0
        var starter = false
        var loadPercent = 0
        var overloaded = false
        var peakDb = 0.0, rmsDb = 0.0
        var clipped = false, faulted = false
    }

    private var drawn: Drawn?

    private static func decibels(_ linear: Double) -> Double {
        linear > 1e-6 ? 20 * log10(linear) : -120
    }
}
