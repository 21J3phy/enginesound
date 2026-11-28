import AppKit
import QuartzCore

/// Calls `onFrame` once per display refresh on the main thread, with the time since the last call.
@MainActor
final class FrameClock: NSObject {
    var onFrame: ((Double) -> Void)?

    private var link: CADisplayLink?
    private var timer: Timer?
    private var last: CFTimeInterval = 0

    // With ENGINESOUND_FRAMELOG=1 in the environment, prints frames per second and the longest gap once a second.
    private let logging = ProcessInfo.processInfo.environment["ENGINESOUND_FRAMELOG"] == "1"
    private var logFrames = 0
    private var logWorst = 0.0
    private var logSince: CFTimeInterval = 0

    func start() {
        guard link == nil, timer == nil else { return }
        last = CACurrentMediaTime()
        if let screen = NSScreen.main {
            let link = screen.displayLink(target: self, selector: #selector(displayTick(_:)))
            // 60 frames a second also on a 120 Hz display: the time is better spent on the sound.
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 60, preferred: 60)
            // The common modes keep frames coming while a slider is being dragged.
            link.add(to: .main, forMode: .common)
            self.link = link
        } else {
            let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }
    }

    @objc private func displayTick(_ link: CADisplayLink) { tick() }

    private func tick() {
        let now = CACurrentMediaTime()
        let dt = min(max(now - last, 0), 0.1)
        if logging { log(now: now, gap: now - last) }
        last = now
        onFrame?(dt)
    }

    private func log(now: CFTimeInterval, gap: Double) {
        logFrames += 1
        logWorst = max(logWorst, gap)
        guard now - logSince >= 1 else { return }
        if logSince > 0 {
            let line = String(format: "frames %.1f/s, longest gap %.1f ms\n", Double(logFrames) / (now - logSince), logWorst * 1000)
            FileHandle.standardError.write(Data(line.utf8))
        }
        logFrames = 0
        logWorst = 0
        logSince = now
    }
}
