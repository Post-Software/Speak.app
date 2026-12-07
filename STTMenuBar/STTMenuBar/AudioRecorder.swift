import Foundation
import AVFoundation

/// Records the default microphone to a 16 kHz mono 16-bit WAV file.
///
/// Built on AVAudioEngine instead of AVAudioRecorder because AVAudioRecorder
/// drops whatever audio is still in flight when `stop()` is called (often the
/// last word or two) and silently records nothing when the input device changes
/// mid-recording (for example when Bluetooth headphones switch profiles).
final class AudioRecorder {
    struct Summary {
        let url: URL
        let frames: Int64
        let peak: Float
        let inputDeviceName: String

        var duration: TimeInterval { Double(frames) / AudioRecorder.sampleRate }

        /// True when the microphone delivered no samples or only near-digital silence.
        var looksSilent: Bool { frames == 0 || peak < AudioRecorder.silencePeakThreshold }
    }

    enum RecorderError: LocalizedError {
        case noInputDevice
        case alreadyRecording
        case notRecording
        case setupFailed(String)

        var errorDescription: String? {
            switch self {
            case .noInputDevice:
                return "No microphone is available. Check the input device in System Settings > Sound."
            case .alreadyRecording:
                return "A recording is already in progress."
            case .notRecording:
                return "No recording is in progress."
            case .setupFailed(let detail):
                return "Could not start the microphone: \(detail)"
            }
        }
    }

    static let sampleRate: Double = 16_000
    /// How long to keep capturing after the stop gesture so the final word is not clipped.
    static let defaultTailDuration: TimeInterval = 0.4
    /// Peak below roughly -60 dBFS means the mic delivered silence.
    static let silencePeakThreshold: Float = 0.001

    private(set) var outputURL: URL?

    private var engine: AVAudioEngine?
    private var configObserver: NSObjectProtocol?
    private let writeQueue = DispatchQueue(label: "speak.audio.writer")

    // Accessed only on writeQueue.
    private var file: AVAudioFile?
    private var converter: AVAudioConverter?
    private var framesWritten: Int64 = 0
    private var peak: Float = 0

    // Level for the on-screen meter, written on writeQueue and read on main.
    private let levelLock = NSLock()
    private var lastRMS: Float = 0

    private var isStopping = false

    private let fileFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: AudioRecorder.sampleRate,
        channels: 1,
        interleaved: false
    )!

    var isRecording: Bool { engine != nil && !isStopping }

    func requestMicrophoneAccess(completion: @escaping (Bool) -> Void) {
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            DispatchQueue.main.async {
                completion(granted)
            }
        }
    }

    func startRecording() throws -> URL {
        guard engine == nil else { throw RecorderError.alreadyRecording }

        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("stt_recording_\(UUID().uuidString).wav")

        let diskSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: AudioRecorder.sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsFloatKey: false
        ]

        let newFile: AVAudioFile
        do {
            newFile = try AVAudioFile(
                forWriting: fileURL,
                settings: diskSettings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
        } catch {
            throw RecorderError.setupFailed(error.localizedDescription)
        }

        let newEngine = AVAudioEngine()
        writeQueue.sync {
            self.file = newFile
            self.converter = nil
            self.framesWritten = 0
            self.peak = 0
        }
        setLevel(0)

        do {
            try installTap(on: newEngine)
            newEngine.prepare()
            try newEngine.start()
        } catch {
            newEngine.inputNode.removeTap(onBus: 0)
            writeQueue.sync { self.file = nil }
            try? FileManager.default.removeItem(at: fileURL)
            if let recorderError = error as? RecorderError { throw recorderError }
            throw RecorderError.setupFailed(error.localizedDescription)
        }

        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: newEngine,
            queue: .main
        ) { [weak self] _ in
            self?.handleConfigurationChange()
        }

        engine = newEngine
        isStopping = false
        outputURL = fileURL
        NSLog("AudioRecorder: started input=%@ format=%@", currentInputDeviceName(), newEngine.inputNode.inputFormat(forBus: 0).description)
        return fileURL
    }

    /// Keeps capturing for `tail` seconds so the last word is not clipped, then
    /// finalizes the file and reports what was captured. Completion runs on main.
    func stopRecording(
        tail: TimeInterval = AudioRecorder.defaultTailDuration,
        completion: @escaping (Result<Summary, Error>) -> Void
    ) {
        guard let engine, !isStopping, let url = outputURL else {
            completion(.failure(RecorderError.notRecording))
            return
        }
        isStopping = true
        let deviceName = currentInputDeviceName()

        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, tail)) { [weak self] in
            guard let self else { return }
            if let observer = self.configObserver {
                NotificationCenter.default.removeObserver(observer)
                self.configObserver = nil
            }
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            self.engine = nil
            self.isStopping = false
            self.setLevel(0)

            self.writeQueue.async {
                self.flushConverterOnQueue()
                let summary = Summary(
                    url: url,
                    frames: self.framesWritten,
                    peak: self.peak,
                    inputDeviceName: deviceName
                )
                // Releasing the AVAudioFile finalizes the WAV header.
                self.file = nil
                self.converter = nil
                NSLog(
                    "AudioRecorder: stopped frames=%lld duration=%.2fs peak=%.4f input=%@",
                    summary.frames,
                    summary.duration,
                    summary.peak,
                    deviceName
                )
                DispatchQueue.main.async {
                    completion(.success(summary))
                }
            }
        }
    }

    /// Current input level mapped to 0...1, for an on-screen level meter.
    func normalizedLevel() -> Float {
        guard isRecording else { return 0 }
        levelLock.lock()
        let rms = lastRMS
        levelLock.unlock()
        guard rms > 0 else { return 0 }
        let decibels = 20 * log10(rms)
        let floor: Float = -50
        guard decibels > floor else { return 0 }
        let linear = (decibels - floor) / -floor
        return min(1, max(0, linear * linear * 1.4))
    }

    // MARK: - Private

    private func installTap(on engine: AVAudioEngine) throws {
        let input = engine.inputNode
        let inputFormat = input.inputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw RecorderError.noInputDevice
        }

        input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { [weak self] buffer, _ in
            guard let self, let copy = buffer.deepCopy() else { return }
            self.writeQueue.async {
                self.appendOnQueue(copy)
            }
        }
    }

    private func handleConfigurationChange() {
        guard let engine else { return }
        NSLog("AudioRecorder: input configuration changed, now %@; restarting capture", currentInputDeviceName())
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        writeQueue.async {
            // Drain the old resampler; a new one is built for the new input format.
            self.flushConverterOnQueue()
            self.converter = nil
        }
        do {
            try installTap(on: engine)
            engine.prepare()
            try engine.start()
        } catch {
            NSLog("AudioRecorder: failed to restart after configuration change: %@", error.localizedDescription)
        }
    }

    private func appendOnQueue(_ buffer: AVAudioPCMBuffer) {
        guard file != nil, buffer.frameLength > 0 else { return }

        if converter == nil || converter?.inputFormat != buffer.format {
            flushConverterOnQueue()
            guard let newConverter = AVAudioConverter(from: buffer.format, to: fileFormat) else {
                NSLog("AudioRecorder: cannot convert from %@", buffer.format.description)
                return
            }
            newConverter.downmix = true
            converter = newConverter
        }
        guard let converter else { return }

        let ratio = fileFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1024
        guard let output = AVAudioPCMBuffer(pcmFormat: fileFormat, frameCapacity: capacity) else { return }

        var delivered = false
        var conversionError: NSError?
        let status = converter.convert(to: output, error: &conversionError) { _, inputStatus in
            if delivered {
                inputStatus.pointee = .noDataNow
                return nil
            }
            delivered = true
            inputStatus.pointee = .haveData
            return buffer
        }

        if status == .error {
            NSLog("AudioRecorder: conversion failed: %@", conversionError?.localizedDescription ?? "unknown")
            return
        }
        writeOnQueue(output)
    }

    private func flushConverterOnQueue() {
        guard let converter, file != nil,
              let output = AVAudioPCMBuffer(pcmFormat: fileFormat, frameCapacity: 4096) else { return }
        var conversionError: NSError?
        _ = converter.convert(to: output, error: &conversionError) { _, inputStatus in
            inputStatus.pointee = .endOfStream
            return nil
        }
        writeOnQueue(output)
        self.converter = nil
    }

    private func writeOnQueue(_ output: AVAudioPCMBuffer) {
        guard let file, output.frameLength > 0 else { return }

        if let samples = output.floatChannelData?[0] {
            var bufferPeak: Float = 0
            var sumSquares: Float = 0
            for index in 0..<Int(output.frameLength) {
                let value = abs(samples[index])
                bufferPeak = max(bufferPeak, value)
                sumSquares += value * value
            }
            peak = max(peak, bufferPeak)
            setLevel((sumSquares / Float(output.frameLength)).squareRoot())
        }

        do {
            try file.write(from: output)
            framesWritten += Int64(output.frameLength)
        } catch {
            NSLog("AudioRecorder: write failed: %@", error.localizedDescription)
        }
    }

    private func setLevel(_ value: Float) {
        levelLock.lock()
        lastRMS = value
        levelLock.unlock()
    }

    private func currentInputDeviceName() -> String {
        AVCaptureDevice.default(for: .audio)?.localizedName ?? "unknown input"
    }
}

private extension AVAudioPCMBuffer {
    func deepCopy() -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameLength) else { return nil }
        copy.frameLength = frameLength
        let source = UnsafeMutableAudioBufferListPointer(mutableAudioBufferList)
        let destination = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        for (from, to) in zip(source, destination) {
            guard let fromData = from.mData, let toData = to.mData else { continue }
            memcpy(toData, fromData, Int(min(from.mDataByteSize, to.mDataByteSize)))
        }
        return copy
    }
}
