import Foundation

/// An Engine definition: the data describing one engine and the car it sits in, from which its sound is produced.
/// Lengths in metres, volumes in cubic metres, angles in crank degrees, temperatures in kelvin.
public struct EngineDefinition: Codable {
    public var name: String
    public var summary: String
    public var layout: String
    public var notes: [String]?
    public var engine: Engine
    public var nodes: [Node]
    public var outlets: [Outlet]
    public var pipes: [Pipe]
    public var orifices: [Orifice]
    public var turbo: Turbo?
    public var supercharger: Supercharger?
    public var sourceGainsDb: [String: Double]?
    public var outputGainDb: Double?            // recording level for this car, so that its loudest moments fit
    public var cellScale: Double?               // finite-volume cell size relative to about 13 mm; smaller is finer and costs more
    public var mechanical: Mechanical
    public var car: Car

    public struct Valve: Codable {
        public var diameter: Double, lift: Double
        public var open: Double      // intake: degrees before top dead centre; exhaust: degrees before bottom dead centre
        public var close: Double     // intake: degrees after bottom dead centre; exhaust: degrees after top dead centre
        public var count: Int
    }
    public struct Engine: Codable {
        public var cylinders: Int
        public var bore: Double, stroke: Double, rod: Double, compression: Double
        public var firingDeg: [Double]          // crank angle 0..720 at which each cylinder fires
        public var bankDeg: [Double]            // for drawing: tilt of each cylinder from upright, positive to the right
        public var idleRpm: Double, redlineRpm: Double, inertia: Double
        public var friction: [Double]           // Pa = a + b rpm + c rpm^2
        public var intakeValve: Valve, exhaustValve: Valve
        public var portVolumeIn: Double, portVolumeEx: Double
        public var sparkAdvance: Double, burnDuration: Double, afr: Double, combustionEfficiency: Double
        public var ccvIdle: Double, ccvLoad: Double, cylinderSpread: Double
        public var wallTemp: Double
        public var highCam: HighCam?            // a second cam profile that takes over above a speed
        public var idleSpark: Double?           // spark timing at idle, degrees before top dead centre (negative = after)
        public var carburettor: Bool?           // fuel keeps flowing when the throttle shuts
        public var overrunPops: Double?         // 0 = plain fuel cut on overrun, 1 = a long, loud crackle
    }
    public struct HighCam: Codable {
        public var switchRpm: Double
        public var intakeLift: Double, intakeOpen: Double, intakeClose: Double
        public var exhaustLift: Double, exhaustOpen: Double, exhaustClose: Double
    }
    public struct Node: Codable { public var id: String; public var volume: Double; public var wallTemp: Double; public var wallRate: Double? }
    public struct Outlet: Codable { public var id: String; public var source: String; public var position: [Double] }
    public struct Pipe: Codable {
        public var from: String, to: String
        public var kind: String                 // "nonlinear" or "linear"
        public var length: Double, diameter: Double, wallTemp: Double
        public var lining: Double?              // share of sound amplitude a packed, perforated pipe absorbs per pass
        public var noise: String?               // Flow noise group for gas squeezing into this pipe
    }
    public struct Orifice: Codable {
        public var kind: String                 // "fixed", "throttle", "wastegate", "blowoff", "bypass"
        public var from: String, to: String
        public var area: Double
        public var noise: String?               // Flow noise group: exhaustRestrictions, throttleIntake, boostValves
    }
    public struct Turbo: Codable {
        public var turbineFrom: String, turbineTo: String, turbineArea: Double
        public var compressorFrom: String, compressorTo: String, compressorDiameter: Double, compressorBlades: Int
        public var inertia: Double, wastegateBar: Double, efficiency: Double
        // The compressor's air given mass, so that it can surge (flutter) when the throttle shuts at boost
        public var ductLength: Double?, ductArea: Double?
        public var surgeFlow: Double?           // flow coefficient at the surge line, mass flow / (rho U D^2)
        public var chokeRatio: Double?          // flow at choke over flow at the surge line
        public var workCoefficient: Double?     // ideal pressure rise at the surge line as a share of tip speed squared
    }
    /// A crank-driven Roots or twin-screw blower.
    public struct Supercharger: Codable {
        public var from: String, to: String
        public var displacement: Double         // m3 per rotor turn
        public var driveRatio: Double           // rotor turns per crank turn
        public var lobes: Int                   // per rotor
        public var leakArea: Double             // m2
        public var efficiency: Double           // adiabatic
        public var whineLevel: Double?          // the case's own whine, 1 = default
    }
    public struct Mechanical: Codable {
        public var modesHz: [Double], modesQ: [Double], modesGain: [Double]
        public var combustionLevel: Double, slapLevel: Double, valveLevel: Double
        public var fanBlades: Double?, fanRatio: Double?, fanLevel: Double?
        public var position: [Double]
        public var bayLowpassHz: Double
    }
    public struct Car: Codable {
        public var name: String
        public var mass: Double
        public var gears: [Double], finalDrive: Double
        public var tyreRadius: Double, cda: Double, crr: Double
        public var clutchTorque: Double
        public var length: Double, width: Double
        public var grip: Double?                // tyre friction coefficient
        public var drivenFraction: Double?      // share of the weight on the driven wheels, 1 for all-wheel drive
        public var wheelInertia: Double?        // kg m2
        public var source: String?              // where the car's figures come from
        public var gearbox: String?             // "manual" (default) or "paddle": an automated clutch worked from paddles
    }
}

/// What the interface needs to know about an engine without building it.
public struct EngineInfo: Identifiable, Hashable {
    public let id: String                 // file name without extension
    public let name: String
    public let summary: String
    public let layout: String
    public let notes: [String]
    public let cylinders: Int
    public let bore: Double, stroke: Double, rod: Double
    public let firingDeg: [Double]
    public let bankDeg: [Double]
    public let idleRpm: Double, redlineRpm: Double
    public let gearCount: Int
    public let forcedInduction: Bool
    public let maxBoostBar: Double          // most boost the definition is set up for, for the gauge
    public let carName: String
    public let carLength: Double, carWidth: Double
    public let exhaustOutlets: [[Double]]   // x, y, z on the car
    public let intakeOutlets: [[Double]]
    public let enginePosition: [Double]
    public let intakeValve: EngineDefinition.Valve
    public let exhaustValve: EngineDefinition.Valve
    public let gearRatios: [Double]
    public let paddleShift: Bool          // the car's own gearbox is changed with paddles
    public static func == (a: EngineInfo, b: EngineInfo) -> Bool { a.id == b.id }
    public func hash(into h: inout Hasher) { h.combine(id) }
}

public enum EngineLibrary {
    /// Folders searched for Engine definitions, in order.
    public static func folders() -> [URL] {
        var out: [URL] = []
        if let env = ProcessInfo.processInfo.environment["ENGINESOUND_ENGINES"] { out.append(URL(fileURLWithPath: env)) }
        if let res = Bundle.main.resourceURL { out.append(res.appendingPathComponent("Engines")) }
        let exe = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()
        out.append(exe.appendingPathComponent("Engines"))
        out.append(URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Engines"))
        // when run straight from the build folder: walk up until the package's Engines folder appears
        var up = exe
        for _ in 0..<6 {
            up = up.deletingLastPathComponent()
            let cand = up.appendingPathComponent("Engines")
            if FileManager.default.fileExists(atPath: up.appendingPathComponent("Package.swift").path) { out.append(cand); break }
        }
        if let sup = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            out.append(sup.appendingPathComponent("EngineSound/Engines"))
        }
        return out
    }

    public static func url(for id: String) -> URL? {
        for f in folders() {
            let u = f.appendingPathComponent(id + ".json")
            if FileManager.default.fileExists(atPath: u.path) { return u }
        }
        return nil
    }

    public static func load(_ id: String) throws -> EngineDefinition {
        guard let u = url(for: id) else { throw EngineError.notFound(id) }
        return try JSONDecoder().decode(EngineDefinition.self, from: Data(contentsOf: u))
    }

    /// Every Engine definition found, sorted by name. Files that fail to parse are skipped.
    public static func available() -> [EngineInfo] {
        var seen = Set<String>(), out: [EngineInfo] = []
        for f in folders() {
            guard let items = try? FileManager.default.contentsOfDirectory(at: f, includingPropertiesForKeys: nil) else { continue }
            for u in items where u.pathExtension == "json" {
                let id = u.deletingPathExtension().lastPathComponent
                if seen.contains(id) { continue }
                guard let d = try? JSONDecoder().decode(EngineDefinition.self, from: Data(contentsOf: u)) else { continue }
                seen.insert(id); out.append(info(id: id, d))
            }
        }
        return out.sorted { $0.name < $1.name }
    }

    public static func info(id: String, _ d: EngineDefinition) -> EngineInfo {
        EngineInfo(id: id, name: d.name, summary: d.summary, layout: d.layout, notes: d.notes ?? [], cylinders: d.engine.cylinders,
                   bore: d.engine.bore, stroke: d.engine.stroke, rod: d.engine.rod, firingDeg: d.engine.firingDeg, bankDeg: d.engine.bankDeg,
                   idleRpm: d.engine.idleRpm, redlineRpm: d.engine.redlineRpm, gearCount: d.car.gears.count, forcedInduction: d.turbo != nil || d.supercharger != nil,
                   maxBoostBar: d.turbo?.wastegateBar ?? d.supercharger.map { _ in 1.0 } ?? 0,
                   carName: d.car.name, carLength: d.car.length, carWidth: d.car.width,
                   exhaustOutlets: d.outlets.filter { $0.source == "exhaust" }.map { $0.position },
                   intakeOutlets: d.outlets.filter { $0.source == "intake" }.map { $0.position },
                   enginePosition: d.mechanical.position, intakeValve: d.engine.intakeValve, exhaustValve: d.engine.exhaustValve,
                   gearRatios: d.car.gears, paddleShift: d.car.gearbox == "paddle")
    }
}

public enum EngineError: Error, CustomStringConvertible {
    case notFound(String), invalid(String)
    public var description: String {
        switch self {
        case .notFound(let s): return "Engine definition \"\(s)\" was not found"
        case .invalid(let s): return "Engine definition is invalid: \(s)"
        }
    }
}
