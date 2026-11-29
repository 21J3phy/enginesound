import Foundation
import EngineKit

// Offline renderer: drives one Engine definition through a scripted run and writes a 48 kHz stereo WAV.
//   esrender <engine id> <idle|rev|drive|pull> [output.wav] [--listener x,y,z] [--mix exhaust,intake,mechanical] [--raw] [--no-road] [--mic] [--threads 6] [--rate 96000]
// Used to measure renders with the comparison tools and to check an Engine definition without opening the app.

func fail(_ s: String) -> Never { FileHandle.standardError.write((s + "\n").data(using: .utf8)!); exit(1) }

var args = Array(CommandLine.arguments.dropFirst())
if args.isEmpty || args[0] == "--list" {
    for e in EngineLibrary.available() { print("\(e.id)\t\(e.name)\t\(e.layout)") }
    exit(0)
}
let id = args.removeFirst()
let script = args.isEmpty || args[0].hasPrefix("--") ? "idle" : args.removeFirst()
var outPath = "\(id)-\(script).wav"
if let first = args.first, !first.hasPrefix("--") { outPath = args.removeFirst() }
var listener = [-4.5, 1.0, 1.6], mix = [1.0, 1.0, 1.0], raw = false, road = true, rate = 96_000.0, threads = 6, mic = false
while !args.isEmpty {
    let a = args.removeFirst()
    func value() -> String { if args.isEmpty { fail("\(a) needs a value") }; return args.removeFirst() }
    switch a {
    case "--listener": listener = value().split(separator: ",").compactMap { Double($0) }
    case "--mix": mix = value().split(separator: ",").compactMap { Double($0) }
    case "--raw": raw = true
    case "--no-road": road = false
    case "--rate": rate = Double(value()) ?? 96_000
    case "--threads": threads = Int(value()) ?? 6
    case "--mic": mic = true
    default: fail("unknown option \(a)")
    }
}
guard listener.count == 3, mix.count == 3 else { fail("--listener and --mix take three numbers") }

let sim: Simulator
do { sim = try Simulator(engineID: id, solverRate: rate, threads: threads) } catch { fail("\(error)") }
sim.setListener(x: listener[0], y: listener[1], z: listener[2])
sim.setMix(exhaust: mix[0], intake: mix[1], mechanical: mix[2], master: 1)
sim.setFlowNoise(!raw); sim.setRoadReflection(road); sim.setMicrophone(mic)

let fs = 48_000, block = 256
let seconds: Double = script == "idle" ? 8 : script == "drive" ? 40 : script == "pull" ? 24 : 16
let total = Int(seconds * Double(fs)) / block * block
var left = [Float](repeating: 0, count: total), right = [Float](repeating: 0, count: total)
sim.setIgnition(true); sim.setStarter(true)
var gear = 0, shiftTime = -10.0
let start = Date()
var i = 0
while i < total {
    let t = Double(i) / Double(fs), tel = sim.telemetry()
    if tel.rpm > 450 { sim.setStarter(false) }
    if script == "rev" {            // idle, three blips, a slow sweep to the limiter, lift
        var th = 0.0
        if (t > 4 && t < 4.35) || (t > 5.5 && t < 5.9) || (t > 7 && t < 7.6) { th = 1 }
        if t > 9 && t < 14 { th = 0.12 + 0.2 * (t - 9) / 5 }
        if t >= 14 && t < 14.6 { th = 1 }
        sim.setThrottle(th)
    } else if script == "drive" {   // pull away in first, then full throttle through the gears, then lift
        var th = 0.0, cl = 0.0
        if t > 3 && gear == 0 { gear = 1 }
        if t > 3 { th = t < 5 ? 0.35 : 1.0; cl = t < 3.2 ? 1 : t < 5 ? 1 - (t - 3.2) / 1.8 : 0 }
        if t > 5 && tel.rpm > 0.93 * sim.info.redlineRpm && gear < sim.info.gearCount && t - shiftTime > 1 { gear += 1; shiftTime = t }
        if t - shiftTime < 0.25 { cl = 1; th = 0 }
        if t > 30 { th = 0 }
        sim.setGear(gear); sim.setThrottle(th); sim.setClutch(cl)
    } else if script == "pull" {    // three full-throttle pulls in second gear, each ended by snapping the pedal shut at boost
        var th = 0.0, cl = 0.0
        if t > 3 && gear == 0 { gear = 2 }
        if t > 3 { cl = t < 3.3 ? 1 : t < 5 ? 1 - (t - 3.3) / 1.7 : 0 }
        let lifts = [10.0, 15.5, 21.0]
        if t > 3 { th = t < 5 ? 0.3 : 1 }
        for l in lifts where t > l && t < l + 2.5 { th = 0 }
        if t > 12.5 && t < 13.5 { th = 0.25 }       // settle before the next pull
        if t > 18 && t < 19 { th = 0.25 }
        if tel.rpm > 0.97 * sim.info.redlineRpm { th = min(th, 0.0) }
        sim.setGear(gear); sim.setThrottle(th); sim.setClutch(cl)
    }
    left.withUnsafeMutableBufferPointer { l in right.withUnsafeMutableBufferPointer { r in
        sim.render(left: l.baseAddress! + i, right: r.baseAddress! + i, frames: block)
    } }
    if (i / block) % (fs / block / (script == "pull" ? 8 : 2)) == 0 {
        let x = sim.telemetry()
        print(String(format: "t %5.1f  %6.0f rpm  throttle %.2f  manifold %.2f bar  boost %.2f  %6.0f rpm  surge %.2f  %5.1f km/h  gear %d  %6.1f N m  %6.1f kW%@",
                     t, x.rpm, x.throttle, x.manifoldBar, x.boostBar, x.turboRpm, x.surge, x.speedKmh, x.gear, x.torqueNm, x.powerKw, x.fuelCut ? "  fuel cut" : ""))
    }
    i += block
}
let elapsed = Date().timeIntervalSince(start)
var peak: Float = 0
for v in left { peak = max(peak, abs(v)) }
print(String(format: "rendered %.0f s in %.2f s (load %.0f%%), peak %.3f", seconds, elapsed, 100 * elapsed / seconds, peak))

// 16-bit WAV
var data = Data()
func put32(_ v: UInt32) { var x = v.littleEndian; withUnsafeBytes(of: &x) { data.append(contentsOf: $0) } }
func put16(_ v: UInt16) { var x = v.littleEndian; withUnsafeBytes(of: &x) { data.append(contentsOf: $0) } }
data.append("RIFF".data(using: .ascii)!); put32(UInt32(36 + total * 4)); data.append("WAVEfmt ".data(using: .ascii)!)
put32(16); put16(1); put16(2); put32(UInt32(fs)); put32(UInt32(fs * 4)); put16(4); put16(16)
data.append("data".data(using: .ascii)!); put32(UInt32(total * 4))
for k in 0..<total {
    put16(UInt16(bitPattern: Int16(max(-1, min(1, left[k])) * 32767))); put16(UInt16(bitPattern: Int16(max(-1, min(1, right[k])) * 32767)))
}
do { try data.write(to: URL(fileURLWithPath: outPath)) } catch { fail("could not write \(outPath): \(error)") }
print("wrote \(outPath)")
