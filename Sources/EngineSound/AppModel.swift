import AppKit
import EngineKit
import SwiftUI

/// Levels of the three Sound sources and the switches beside them.
struct MixSettings: Equatable {
    var exhaust = 1.0
    var intake = 1.0
    var mechanical = 1.0
    var master = 1.0
    var muteExhaust = false
    var muteIntake = false
    var muteMechanical = false
    var flowNoise = true
    var roadReflection = true
    /// Heard through a phone or camera microphone at the Listening position instead of by ear.
    var microphone = false
}

/// The app's state. Owns the running Simulator and passes the driver's controls to it once per frame.
@MainActor
final class AppModel: ObservableObject {
    /// Processor cores given to the simulation: most of the fast cores, leaving two for drawing and the system.
    nonisolated static let solverThreads = max(1, min(6, ProcessInfo.processInfo.activeProcessorCount - 6))
    @Published private(set) var engines: [EngineInfo] = []
    @Published private(set) var selected: EngineInfo?
    @Published private(set) var loadingID: String?
    @Published private(set) var problem: String?
    @Published var ignition = false { didSet { if ignition != oldValue { simulator?.setIgnition(ignition) } } }
    @Published var autoClutch = true
    /// Gear changes from paddles, with no clutch: on by default for cars whose own gearbox works that way.
    @Published var paddleShift = false
    @Published var slowMotion = false
    /// Metric or imperial figures on the instruments, the engine notes and the Listening position. Kept between launches.
    @Published var units = Units.saved { didSet { if units != oldValue { units.save() } } }
    @Published var mix = MixSettings() { didSet { if mix != oldValue { applyMix() } } }
    @Published private(set) var listener = ListenerPosition.standard(carLength: 4.2)
    /// How far beyond the car the Listening position map shows, metres. Settled when a drag ends.
    @Published private(set) var listenerReach = AppModel.listenerReaches[0]
    /// Full scale of the speedometer, km/h. Steps up as the car goes faster.
    @Published private(set) var speedScale = AppModel.speedScales[0]
    @Published private(set) var recordingURL: URL?
    @Published private(set) var recordingSince: Date?
    @Published private(set) var lastRecording: URL?

    /// Per-frame values. Views that draw at display rate observe this, not the model.
    let live = LiveState()

    private var simulator: Simulator?
    private var controls = DrivingControls()
    private let audio = AudioOutput()
    private let recorder = Recorder()
    private let clock = FrameClock()
    private let keyboard = KeyboardMonitor()
    private var started = false
    private var loadToken = 0
    private var listenerMoved = false
    private var sentGear = 0
    private var sentStarter = false
    private var sentCut = 0.0

    private static let speedScales: [Double] = [120, 200, 280, 360]
    private static let listenerReaches: [Double] = [4.5, 7.5, ListenerPosition.farthest + 0.6]

    // MARK: start-up

    func start() {
        guard !started else { return }
        started = true
        engines = EngineLibrary.available()
        keyboard.onHold = { [weak self] key, down in self?.hold(key, down) }
        keyboard.onTap = { [weak self] key in self?.tap(key) }
        keyboard.onHalfThrottle = { [weak self] on in self?.controls.input.halfThrottle = on }
        keyboard.start()
        clock.onFrame = { [weak self] dt in self?.frame(dt) }
        clock.start()
        // ENGINESOUND_ENGINE=<id> in the environment opens with that Engine definition instead of the first.
        let wanted = ProcessInfo.processInfo.environment["ENGINESOUND_ENGINE"]
        if let first = engines.first(where: { $0.id == wanted }) ?? engines.first {
            select(first)
        } else {
            problem = "No Engine definition was found. Put the Engines folder beside the app."
        }
    }

    // MARK: engines

    /// Loads an Engine definition with the ignition off. The engine being played fades out first.
    func select(_ info: EngineInfo) {
        guard loadingID != info.id else { return }
        loadToken += 1
        if selected?.id == info.id, simulator != nil {
            // Back to the engine that is still loaded: drop whatever was on its way.
            loadingID = nil
            audio.fade(to: 1)
            return
        }
        let token = loadToken
        let id = info.id
        loadingID = id
        problem = nil
        ignition = false
        controls.input.releaseHeld()
        audio.fade(to: 0)
        // Build off the main thread, after the fade has had time to finish.
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.06) { [weak self] in
            let built = Built(result: Result { try Simulator(engineID: id, realtime: true, threads: AppModel.solverThreads) })
            Task { @MainActor [weak self] in self?.finishLoading(id, built, token: token) }
        }
    }

    private struct Built: @unchecked Sendable {
        let result: Result<Simulator, Error>
    }

    private func finishLoading(_ id: String, _ built: Built, token: Int) {
        guard token == loadToken, let info = engines.first(where: { $0.id == id }) else { return }
        loadingID = nil
        switch built.result {
        case .failure(let error):
            problem = "\(info.name) could not be loaded. \(error)"
            audio.fade(to: 1)
        case .success(let fresh):
            do {
                try audio.install(fresh)
            } catch {
                problem = "Audio output could not start: \(error.localizedDescription)"
            }
            simulator = fresh
            selected = info
            controls.reset()
            sentGear = 0
            sentStarter = false
            sentCut = 0
            paddleShift = info.paddleShift
            speedScale = Self.speedScales[0]
            live.reset(for: info)
            live.clearFault()
            let wanted = listenerMoved ? listener : .standard(carLength: info.carLength)
            listener = wanted.kept(carLength: info.carLength, carWidth: info.carWidth)
            settleListenerView()
            fresh.setIgnition(false)
            fresh.setStarter(false)
            fresh.setGear(0)
            applyListener()
            applyMix()
        }
    }

    // MARK: once per frame

    private func frame(_ dt: Double) {
        live.update(levels: audio.levels(), dt: dt)
        guard let simulator, let info = selected else {
            live.publish()
            return
        }
        let telemetry = simulator.telemetry()
        controls.autoClutch = autoClutch
        controls.paddles = paddleShift
        controls.ratios = info.gearRatios
        controls.redlineRpm = info.redlineRpm
        controls.step(dt: dt, rpm: telemetry.rpm, idleRpm: info.idleRpm, speedKmh: telemetry.speedKmh)
        simulator.setThrottle(controls.throttle)
        simulator.setClutch(controls.clutch)
        simulator.setBrake(controls.brake)
        if controls.gear != sentGear {
            sentGear = controls.gear
            simulator.setGear(sentGear)
        }
        if controls.sparkCut != sentCut {
            sentCut = controls.sparkCut
            simulator.setSparkCut(sentCut)
        }
        if controls.starter != sentStarter {
            sentStarter = controls.starter
            simulator.setStarter(sentStarter)
        }
        if telemetry.speedKmh > speedScale * 0.97, let next = Self.speedScales.first(where: { $0 > speedScale }) {
            speedScale = next
        }
        live.update(telemetry: telemetry, controls: controls, slowMotion: slowMotion, dt: dt)
        live.publish()
    }

    // MARK: driving controls

    private func hold(_ key: KeyboardMonitor.Hold, _ down: Bool) {
        switch key {
        case .throttle: controls.input.throttleKey = down
        case .brake: controls.input.brakeKey = down
        case .clutch: controls.input.clutchKey = down
        case .starter: controls.input.starterKey = down
        }
    }

    private func tap(_ key: KeyboardMonitor.Tap) {
        switch key {
        case .ignition: ignition.toggle()
        case .gearUp: shift(by: 1)
        case .gearDown: shift(by: -1)
        case .neutral: neutral()
        }
    }

    func shift(by step: Int) {
        guard let info = selected else { return }
        controls.shift(by: step, gearCount: info.gearCount)
    }

    func neutral() {
        guard let info = selected else { return }
        controls.requestGear(0, gearCount: info.gearCount)
    }

    func setSteadyThrottle(_ value: Double) { controls.input.steadyThrottle = clamp01(value) }
    func setClutchSlider(_ value: Double) { controls.input.clutchSlider = clamp01(value) }
    func holdStarter(_ down: Bool) { controls.input.starterButton = down }
    func holdBrake(_ down: Bool) { controls.input.brakeButton = down }

    // MARK: Listening position and mix

    func moveListener(x: Double, y: Double) {
        guard let info = selected else { return }
        listenerMoved = true
        listener = ListenerPosition(x: x, y: y, z: listener.z).kept(carLength: info.carLength, carWidth: info.carWidth)
        applyListener()
    }

    /// Fits the map to where the listener now is. Called when a drag ends, so the map does not move under the pointer.
    func settleListenerView() {
        guard let info = selected else { return }
        let distance = listener.distance(carLength: info.carLength, carWidth: info.carWidth)
        let reach = Self.listenerReaches.first { $0 >= distance + 1 } ?? Self.listenerReaches[Self.listenerReaches.count - 1]
        if reach != listenerReach { listenerReach = reach }
    }

    func setListenerHeight(_ z: Double) {
        listenerMoved = true
        listener.z = clamp(z, ListenerPosition.heights.lowerBound, ListenerPosition.heights.upperBound)
        applyListener()
    }

    private func applyListener() {
        simulator?.setListener(x: listener.x, y: listener.y, z: listener.z)
    }

    private func applyMix() {
        guard let simulator else { return }
        simulator.setMix(exhaust: mix.muteExhaust ? 0 : mix.exhaust,
                         intake: mix.muteIntake ? 0 : mix.intake,
                         mechanical: mix.muteMechanical ? 0 : mix.mechanical,
                         master: mix.master)
        simulator.setFlowNoise(mix.flowNoise)
        simulator.setRoadReflection(mix.roadReflection)
        simulator.setMicrophone(mix.microphone)
    }

    // MARK: recording

    var isRecording: Bool { recordingURL != nil }

    func toggleRecording() {
        if recorder.isRecording {
            lastRecording = recorder.stop(on: audio.mixer)
            recordingURL = nil
            recordingSince = nil
            return
        }
        do {
            recordingURL = try recorder.start(on: audio.mixer, label: selected?.id ?? "engine")
            recordingSince = Date()
            lastRecording = nil
        } catch {
            problem = "Recording could not start: \(error)"
        }
    }

    func revealRecording() {
        guard let url = lastRecording ?? recordingURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}
