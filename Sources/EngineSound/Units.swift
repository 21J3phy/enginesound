import Foundation

/// The units figures are shown in. The simulation works in SI throughout; only what is drawn changes.
enum Units: String, CaseIterable {
    case metric
    case imperial

    var title: String { self == .metric ? "Metric" : "Imperial" }

    // MARK: speed

    var speedUnit: String { self == .metric ? "km/h" : "mph" }

    func speed(kmh: Double) -> Double { self == .metric ? kmh : kmh / 1.609344 }

    /// The speedometer's full scale for a stage of `AppModel`'s scale, which is held in km/h.
    func speedScale(kmh: Double) -> Double {
        guard self == .imperial else { return kmh }
        let mph = kmh / 1.609344
        return Self.mphScales.first { $0 >= mph - 1e-6 } ?? (mph / 20).rounded(.up) * 20
    }

    /// Round mph scales that cover each of the km/h ones: 120, 200, 280 and 360 km/h.
    private static let mphScales: [Double] = [80, 140, 180, 240]

    // MARK: engine output

    var powerUnit: String { self == .metric ? "kW" : "hp" }

    /// Mechanical horsepower, 745.7 W, as power is quoted in the US and UK.
    func power(kw: Double) -> Double { self == .metric ? kw : kw / 0.745699872 }

    var torqueUnit: String { self == .metric ? "N·m" : "lb·ft" }

    func torque(nm: Double) -> Double { self == .metric ? nm : nm / 1.3558179483 }

    // MARK: pressure

    var pressureUnit: String { self == .metric ? "bar" : "psi" }

    func pressure(bar: Double) -> Double { self == .metric ? bar : bar * 14.503773773 }

    /// Format for a pressure figure: hundredths of a bar, tenths of a psi.
    var pressureFormat: String { self == .metric ? "%.2f" : "%.1f" }

    // MARK: length

    var distanceUnit: String { self == .metric ? "m" : "ft" }

    func distance(metres: Double) -> Double { self == .metric ? metres : metres / 0.3048 }

    // MARK: persistence

    private static let defaultsKey = "units"

    static var saved: Units {
        UserDefaults.standard.string(forKey: defaultsKey).flatMap(Units.init(rawValue:)) ?? .metric
    }

    func save() { UserDefaults.standard.set(rawValue, forKey: Self.defaultsKey) }
}
