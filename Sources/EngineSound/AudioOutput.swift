import AVFoundation
import Accelerate
import EngineKit

enum AudioError: Error, CustomStringConvertible {
    case noFormat
    var description: String { "the 48 kHz stereo format could not be made" }
}

/// Plays one Simulator through the default output at 48 kHz stereo and measures what it plays.
@MainActor
final class AudioOutput {
    struct Levels {
        var peak: Float = 0        // decaying peak, 1 = full scale
        var meanSquare: Float = 0  // smoothed
        var clippedBlocks: Float = 0
        var faultyBlocks: Float = 0
    }

    private let engine = AVAudioEngine()
    private let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)
    private var source: AVAudioSourceNode?
    private var outputWired = false
    private var configurationObserver: NSObjectProtocol?
    /// Four floats written only by the audio thread and read by the main thread. Never freed: a render may still be using it.
    private let meter: UnsafeMutablePointer<Float>

    var mixer: AVAudioMixerNode { engine.mainMixerNode }

    init() {
        meter = .allocate(capacity: 4)
        meter.initialize(repeating: 0, count: 4)
    }

    /// Stops the output, swaps in `simulator` and starts again. The previous simulator is released once its node is gone.
    func install(_ simulator: Simulator) throws {
        guard let format else { throw AudioError.noFormat }
        if engine.isRunning { engine.pause() }
        if let old = source {
            engine.disconnectNodeOutput(old)
            engine.detach(old)
            source = nil
        }
        let node = makeSourceNode(simulator: simulator, format: format, meter: meter)
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        if !outputWired {
            engine.connect(engine.mainMixerNode, to: engine.outputNode, format: format)
            outputWired = true
            configurationObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.restart() }
            }
        }
        source = node
        engine.prepare()
        try engine.start()
    }

    /// Volume of the simulator's node on the mixer, which smooths the change. Used to fade out before a swap.
    func fade(to volume: Float) {
        source?.volume = volume
    }

    func levels() -> Levels {
        Levels(peak: meter[0], meanSquare: meter[1], clippedBlocks: meter[2], faultyBlocks: meter[3])
    }

    /// The output device changed (headphones, sample rate): the engine has stopped itself.
    private func restart() {
        guard source != nil, !engine.isRunning else { return }
        try? engine.start()
    }
}

/// Builds the node whose render block runs on the audio thread. A free function so the block belongs to no actor.
/// The block touches only the simulator, its two output buffers and the meter: no allocation and no locks.
private func makeSourceNode(simulator: Simulator, format: AVAudioFormat, meter: UnsafeMutablePointer<Float>) -> AVAudioSourceNode {
    let rate = Float(format.sampleRate)
    return AVAudioSourceNode(format: format) { _, _, frameCount, audioBufferList -> OSStatus in
        let buffers = UnsafeMutableAudioBufferListPointer(audioBufferList)
        guard buffers.count == 2, let l = buffers[0].mData, let r = buffers[1].mData else { return noErr }
        let left = l.assumingMemoryBound(to: Float.self)
        let right = r.assumingMemoryBound(to: Float.self)
        let length = vDSP_Length(frameCount)
        simulator.render(left: left, right: right, frames: Int(frameCount))

        var peakL: Float = 0, peakR: Float = 0, meanL: Float = 0, meanR: Float = 0
        vDSP_maxmgv(left, 1, &peakL, length)
        vDSP_maxmgv(right, 1, &peakR, length)
        vDSP_measqv(left, 1, &meanL, length)
        vDSP_measqv(right, 1, &meanR, length)
        let peak = max(peakL, peakR)
        let mean = 0.5 * (meanL + meanR)
        guard peak.isFinite, mean.isFinite else {
            // Never send a broken block to the loudspeakers.
            vDSP_vclr(left, 1, length)
            vDSP_vclr(right, 1, length)
            meter[3] += 1
            return noErr
        }
        if peak > 1 {
            var low: Float = -1, high: Float = 1
            vDSP_vclip(left, 1, &low, &high, left, 1, length)
            vDSP_vclip(right, 1, &low, &high, right, 1, length)
            meter[2] += 1
        }
        let seconds = Float(frameCount) / rate
        meter[0] = max(peak, meter[0] * exp2f(-seconds / 0.25))
        meter[1] += (mean - meter[1]) * (1 - expf(-seconds / 0.12))
        return noErr
    }
}
