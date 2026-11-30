import Foundation
import EngineCore

/// One running engine. `render` is called from the audio thread; everything else from any thread.
public final class Simulator {
    public let info: EngineInfo
    public let definition: EngineDefinition
    public let outputRate: Double
    private let core: OpaquePointer
    private let outputGain: Double
    private let realtime: Bool

    public struct Telemetry {
        public var rpm = 0.0, crankDeg = 0.0, speedKmh = 0.0
        public var manifoldBar = 1.0, boostBar = 0.0, turboRpm = 0.0, surge = 0.0
        public var torqueNm = 0.0, powerKw = 0.0
        public var throttle = 0.0, cpuLoad = 0.0, peak = 0.0, exhaustTempK = 0.0
        public var gear = 0
        public var running = false, fuelCut = false
        public var cylinderPressureBar: [Double] = []
        public init() {}
    }

    /// `realtime`: the simulation runs on its own thread and `render` only collects what is ready (for the app).
    /// `threads`: processor cores given to the pipes. `cellScale`: finite-volume cell size relative to the default.
    public init(engineID: String, solverRate: Double = 96_000, outputRate: Double = 48_000, seed: UInt32 = 1,
                realtime: Bool = false, threads: Int = 1, cellScale: Double? = nil) throws {
        let d = try EngineLibrary.load(engineID)
        definition = d
        info = EngineLibrary.info(id: engineID, d)
        self.outputRate = outputRate
        outputGain = pow(10, (d.outputGainDb ?? 0) / 20)
        self.realtime = realtime
        var cfg = ESConfig(solver_rate: Float(solverRate), output_rate: Float(outputRate), seed: seed, threads: Int32(threads), cell_scale: Float(cellScale ?? d.cellScale ?? 1))
        guard let c = es_create(&cfg) else { throw EngineError.invalid("could not create the core") }
        core = c
        do { try Simulator.build(c, d) } catch { es_destroy(c); throw error }
        if realtime { es_start(c, 1536) }
    }

    deinit { es_destroy(core) }

    // MARK: audio thread
    @inline(__always)
    public func render(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int) {
        if realtime { _ = es_read(core, left, right, Int32(frames)) } else { es_render(core, left, right, Int32(frames)) }
    }

    // MARK: controls
    public func setThrottle(_ v: Double) { es_set_throttle(core, Float(min(max(v, 0), 1))) }
    /// 0 = clutch engaged, 1 = pedal fully down
    public func setClutch(_ v: Double) { es_set_clutch(core, Float(min(max(v, 0), 1))) }
    public func setBrake(_ v: Double) { es_set_brake(core, Float(min(max(v, 0), 1))) }
    /// 0 = neutral
    public func setGear(_ g: Int) { es_set_gear(core, Int32(min(max(g, 0), info.gearCount))) }
    public func setIgnition(_ on: Bool) { es_set_ignition(core, on ? 1 : 0) }
    public func setStarter(_ on: Bool) { es_set_starter(core, on ? 1 : 0) }
    /// Listening position on the car's axes, metres: x forward, y to the car's left, z up, origin on the road under the middle of the car.
    public func setListener(x: Double, y: Double, z: Double) { es_set_listener(core, Float(x), Float(y), Float(z)) }
    public func setMix(exhaust: Double, intake: Double, mechanical: Double, master: Double) {
        es_set_mix(core, Float(exhaust), Float(intake), Float(mechanical), Float(master * outputGain))
    }
    public func setFlowNoise(_ on: Bool) { es_set_flow_noise(core, on ? 1 : 0) }
    public func setRoadReflection(_ on: Bool) { es_set_road_reflection(core, on ? 1 : 0) }
    /// false: two ears at the Listening position. true: a phone or camera microphone there.
    public func setMicrophone(_ on: Bool) { es_set_microphone(core, on ? 1 : 0) }
    /// Share of cylinders whose spark is cut, 0...1: a paddle-shift gearbox's torque cut during an upshift.
    public func setSparkCut(_ share: Double) { es_set_spark_cut(core, Float(min(max(share, 0), 1))) }

    public func telemetry() -> Telemetry {
        var t = ESTelemetry()
        es_get_telemetry(core, &t)
        var out = Telemetry()
        out.rpm = Double(t.rpm); out.crankDeg = Double(t.crank_deg); out.speedKmh = Double(t.speed_mps) * 3.6
        out.manifoldBar = Double(t.manifold_pa) / 1e5; out.boostBar = Double(t.boost_pa) / 1e5; out.turboRpm = Double(t.turbo_rpm); out.surge = Double(t.surge)
        out.torqueNm = Double(t.torque_nm); out.powerKw = Double(t.power_w) / 1000
        out.throttle = Double(t.throttle_eff); out.cpuLoad = Double(t.cpu_load); out.peak = Double(t.peak); out.exhaustTempK = Double(t.exhaust_temp_k)
        out.gear = Int(t.gear); out.running = t.running != 0; out.fuelCut = t.fuel_cut != 0
        withUnsafeBytes(of: &t.cyl_pressure) { raw in
            let p = raw.bindMemory(to: Float.self)
            out.cylinderPressureBar = (0..<info.cylinders).map { Double(p[$0]) / 1e5 }
        }
        return out
    }

    // MARK: building the Gas path from the definition
    private static func build(_ c: OpaquePointer, _ d: EngineDefinition) throws {
        let e = d.engine
        guard e.cylinders >= 1, e.cylinders <= Int(ES_MAX_CYL), e.firingDeg.count == e.cylinders else { throw EngineError.invalid("cylinder count and firingDeg disagree") }
        var s = ESEngineSpec()
        s.cylinders = Int32(e.cylinders); s.bore = Float(e.bore); s.stroke = Float(e.stroke); s.rod = Float(e.rod); s.compression = Float(e.compression)
        withUnsafeMutableBytes(of: &s.bank) { raw in let p = raw.bindMemory(to: UInt8.self); for (i, a) in e.bankDeg.prefix(Int(ES_MAX_CYL)).enumerated() { p[i] = a < 0 ? 1 : 0 } }
        withUnsafeMutableBytes(of: &s.firing_deg) { raw in
            let p = raw.bindMemory(to: Float.self)
            for i in 0..<e.cylinders { p[i] = Float(e.firingDeg[i]) }
        }
        s.idle_rpm = Float(e.idleRpm); s.redline_rpm = Float(e.redlineRpm); s.inertia = Float(e.inertia)
        s.fmep_a = Float(e.friction[0]); s.fmep_b = Float(e.friction[1]); s.fmep_c = Float(e.friction[2])
        s.in_dia = Float(e.intakeValve.diameter); s.in_lift = Float(e.intakeValve.lift); s.in_open_btdc = Float(e.intakeValve.open)
        s.in_close_abdc = Float(e.intakeValve.close); s.in_count = Int32(e.intakeValve.count)
        s.ex_dia = Float(e.exhaustValve.diameter); s.ex_lift = Float(e.exhaustValve.lift); s.ex_open_bbdc = Float(e.exhaustValve.open)
        s.ex_close_atdc = Float(e.exhaustValve.close); s.ex_count = Int32(e.exhaustValve.count)
        s.port_in_volume = Float(e.portVolumeIn); s.port_ex_volume = Float(e.portVolumeEx)
        s.spark_advance_deg = Float(e.sparkAdvance); s.burn_duration_deg = Float(e.burnDuration); s.afr = Float(e.afr); s.combustion_eff = Float(e.combustionEfficiency)
        s.ccv_idle = Float(e.ccvIdle); s.ccv_load = Float(e.ccvLoad); s.cyl_spread = Float(e.cylinderSpread); s.wall_temp = Float(e.wallTemp)
        if let h = e.highCam {
            s.cam_switch_rpm = Float(h.switchRpm)
            s.in_lift_hi = Float(h.intakeLift); s.in_open_btdc_hi = Float(h.intakeOpen); s.in_close_abdc_hi = Float(h.intakeClose)
            s.ex_lift_hi = Float(h.exhaustLift); s.ex_open_bbdc_hi = Float(h.exhaustOpen); s.ex_close_atdc_hi = Float(h.exhaustClose)
        }
        if let i = e.idleSpark { s.idle_spark_deg = Float(i); s.has_idle_spark = 1 }
        s.carburettor = (e.carburettor ?? false) ? 1 : 0; s.overrun_pops = Float(e.overrunPops ?? 0)
        es_set_engine(c, &s)

        var ids: [String: Int32] = ["ambient": ES_AMBIENT]
        for i in 0..<e.cylinders { ids["in:\(i)"] = Int32(1000 + i); ids["ex:\(i)"] = Int32(2000 + i) }
        for n in d.nodes { ids[n.id] = es_add_volume(c, Float(n.volume), Float(n.wallTemp), Float(n.wallRate ?? 3)) }
        for o in d.outlets {
            guard o.position.count == 3 else { throw EngineError.invalid("outlet \(o.id) needs a position of three numbers") }
            let src = o.source == "intake" ? ES_SRC_INTAKE : ES_SRC_EXHAUST
            ids[o.id] = es_add_outlet(c, Int32(src), Float(o.position[0]), Float(o.position[1]), Float(o.position[2]))
        }
        func node(_ name: String) throws -> Int32 {
            guard let v = ids[name] else { throw EngineError.invalid("unknown node \"\(name)\"") }
            return v
        }
        let noiseGroups: [String: Int32] = ["exhaustValves": 0, "exhaustRestrictions": 1, "throttleIntake": 2, "boostValves": 3, "tailpipeJet": 4]
        for p in d.pipes {
            let kind = p.kind == "nonlinear" ? ES_PIPE_NONLINEAR : ES_PIPE_LINEAR
            let pid = es_add_pipe(c, Int32(kind), try node(p.from), try node(p.to), Float(p.length), Float(p.diameter), Float(p.wallTemp))
            if let l = p.lining { es_set_pipe_lining(c, pid, Float(l)) }
            if let n = p.noise, let g = noiseGroups[n] { es_set_pipe_noise(c, pid, g) }
        }
        let groups: [String: Int32] = ["exhaustValves": 0, "exhaustRestrictions": 1, "throttleIntake": 2, "boostValves": 3, "tailpipeJet": 4]
        let kinds: [String: Int32] = ["fixed": 0, "throttle": 1, "wastegate": 2, "blowoff": 3, "bypass": 4]
        for o in d.orifices {
            guard let k = kinds[o.kind] else { throw EngineError.invalid("unknown orifice kind \"\(o.kind)\"") }
            _ = es_add_orifice(c, k, try node(o.from), try node(o.to), Float(o.area), o.noise.flatMap { groups[$0] } ?? -1)
        }
        for (k, v) in d.sourceGainsDb ?? [:] { if let g = groups[k] { es_set_source_gain_db(c, g, Float(v)) } }
        if let t = d.turbo {
            var ts = ESTurboSpec()
            ts.turbine_from = try node(t.turbineFrom); ts.turbine_to = try node(t.turbineTo); ts.turbine_area = Float(t.turbineArea)
            ts.comp_from = try node(t.compressorFrom); ts.comp_to = try node(t.compressorTo); ts.comp_diameter = Float(t.compressorDiameter)
            ts.comp_blades = Int32(t.compressorBlades); ts.inertia = Float(t.inertia); ts.wastegate_pa = Float(t.wastegateBar * 1e5); ts.efficiency = Float(t.efficiency)
            ts.duct_length = Float(t.ductLength ?? 0); ts.duct_area = Float(t.ductArea ?? 0)
            ts.surge_flow = Float(t.surgeFlow ?? 0); ts.choke_ratio = Float(t.chokeRatio ?? 0); ts.work_coef = Float(t.workCoefficient ?? 0)
            es_set_turbo(c, &ts)
        }
        if let k = d.supercharger {
            var ks = ESSuperchargerSpec()
            ks.from = try node(k.from); ks.to = try node(k.to); ks.displacement = Float(k.displacement); ks.drive_ratio = Float(k.driveRatio)
            ks.lobes = Int32(k.lobes); ks.leak_area = Float(k.leakArea); ks.efficiency = Float(k.efficiency); ks.whine_level = Float(k.whineLevel ?? 1)
            es_set_supercharger(c, &ks)
        }
        let m = d.mechanical
        var ms = ESMechSpec()
        ms.modes = Int32(min(m.modesHz.count, Int(ES_MAX_MODES)))
        withUnsafeMutableBytes(of: &ms.mode_hz) { r in let p = r.bindMemory(to: Float.self); for i in 0..<Int(ms.modes) { p[i] = Float(m.modesHz[i]) } }
        withUnsafeMutableBytes(of: &ms.mode_q) { r in let p = r.bindMemory(to: Float.self); for i in 0..<Int(ms.modes) { p[i] = Float(m.modesQ[min(i, m.modesQ.count - 1)]) } }
        withUnsafeMutableBytes(of: &ms.mode_gain) { r in let p = r.bindMemory(to: Float.self); for i in 0..<Int(ms.modes) { p[i] = Float(m.modesGain[min(i, m.modesGain.count - 1)]) } }
        ms.combustion_level = Float(m.combustionLevel); ms.slap_level = Float(m.slapLevel); ms.valve_level = Float(m.valveLevel)
        ms.fan_blades = Float(m.fanBlades ?? 0); ms.fan_ratio = Float(m.fanRatio ?? 0); ms.fan_level = Float(m.fanLevel ?? 0)
        ms.x = Float(m.position[0]); ms.y = Float(m.position[1]); ms.z = Float(m.position[2]); ms.bay_lowpass_hz = Float(m.bayLowpassHz)
        es_set_mechanical(c, &ms)
        var cs = ESCarSpec()
        cs.mass = Float(d.car.mass); cs.gears = Int32(min(d.car.gears.count, Int(ES_MAX_GEARS))); cs.final_drive = Float(d.car.finalDrive)
        withUnsafeMutableBytes(of: &cs.ratio) { r in let p = r.bindMemory(to: Float.self); for i in 0..<Int(cs.gears) { p[i] = Float(d.car.gears[i]) } }
        cs.tyre_radius = Float(d.car.tyreRadius); cs.cda = Float(d.car.cda); cs.crr = Float(d.car.crr); cs.clutch_torque = Float(d.car.clutchTorque)
        cs.length = Float(d.car.length); cs.width = Float(d.car.width)
        cs.grip = Float(d.car.grip ?? 1.0); cs.driven_fraction = Float(d.car.drivenFraction ?? 0.55); cs.wheel_inertia = Float(d.car.wheelInertia ?? 2.5)
        es_set_car(c, &cs)
        if es_finalize(c) != 0 { throw EngineError.invalid(String(cString: es_error(c))) }
    }
}
