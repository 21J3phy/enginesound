import AVFoundation

enum RecorderError: Error, CustomStringConvertible {
    case noMusicFolder
    var description: String { "the Music folder could not be found" }
}

/// Records what the app plays to a 48 kHz 24-bit WAV in ~/Music/EngineSound, from a tap on the main mixer.
@MainActor
final class Recorder {
    private var writer: Writer?
    private(set) var url: URL?

    var isRecording: Bool { writer != nil }

    func start(on mixer: AVAudioMixerNode, label: String) throws -> URL {
        if isRecording { _ = stop(on: mixer) }
        guard let music = FileManager.default.urls(for: .musicDirectory, in: .userDomainMask).first else {
            throw RecorderError.noMusicFolder
        }
        let folder = music.appendingPathComponent("EngineSound", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let name = "\(stamp.string(from: Date())) \(label).wav"
        let target = folder.appendingPathComponent(name)

        let writer = try Writer(url: target, input: mixer.outputFormat(forBus: 0))
        mixer.installTap(onBus: 0, bufferSize: 4096, format: nil) { buffer, _ in
            writer.write(buffer)
        }
        self.writer = writer
        url = target
        return target
    }

    /// Stops and closes the file. Returns where it was written.
    func stop(on mixer: AVAudioMixerNode) -> URL? {
        guard writer != nil else { return nil }
        mixer.removeTap(onBus: 0)
        writer = nil   // the file closes when the writer goes
        return url
    }
}

/// Owns the file. Used only from the tap's thread once recording has started.
private final class Writer: @unchecked Sendable {
    private let file: AVAudioFile
    private let converter: AVAudioConverter?

    init(url: URL, input: AVAudioFormat) throws {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 48_000.0,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 24,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        // The mixer already runs at 48 kHz stereo; convert only if a device change left it otherwise.
        converter = input == file.processingFormat ? nil : AVAudioConverter(from: input, to: file.processingFormat)
    }

    func write(_ buffer: AVAudioPCMBuffer) {
        guard let converter else {
            try? file.write(from: buffer)
            return
        }
        let ratio = file.processingFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
        guard let converted = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: capacity) else { return }
        var supplied = false
        var error: NSError?
        converter.convert(to: converted, error: &error) { _, status in
            if supplied {
                status.pointee = .noDataNow
                return nil
            }
            supplied = true
            status.pointee = .haveData
            return buffer
        }
        if error == nil, converted.frameLength > 0 { try? file.write(from: converted) }
    }
}
