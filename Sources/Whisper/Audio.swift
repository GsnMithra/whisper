import AVFoundation
import AudioToolbox
import CoreAudio

enum RecorderError: LocalizedError {
    case noInput, converter, unreadableFile
    var errorDescription: String? {
        switch self {
        case .noInput: return "No microphone input is available."
        case .converter: return "Could not set up audio conversion."
        case .unreadableFile: return "Could not read that audio file."
        }
    }
}

/// Captures microphone audio as 24 kHz mono Float32 samples (the rate OpenAI's streaming API takes)
/// and reports a live level for the waveform.
final class AudioRecorder {
    static let sampleRate: Double = 24_000

    var onLevel: ((Float) -> Void)?
    /// Called on the audio thread with each converted chunk, for streaming while the user talks.
    var onChunk: (([Float]) -> Void)?
    private(set) var isRecording = false

    private var engine = AVAudioEngine()
    private var converter: AVAudioConverter?
    private let outputFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: AudioRecorder.sampleRate,
                                             channels: 1, interleaved: false)!
    private var samples: [Float] = []
    private let lock = NSLock()

    func start(deviceUID: String) throws {
        guard !isRecording else { return }
        engine = AVAudioEngine() // a fresh engine picks up device changes (headsets plugged in, etc.)
        let input = engine.inputNode

        if !deviceUID.isEmpty, let deviceID = AudioDevices.deviceID(forUID: deviceUID), let unit = input.audioUnit {
            var id = deviceID
            let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                              &id, UInt32(MemoryLayout<AudioDeviceID>.size))
            if status != noErr { Log.error("Could not select input device (\(status)); using system default") }
        }

        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else { throw RecorderError.noInput }
        guard let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else { throw RecorderError.converter }
        self.converter = converter

        lock.lock(); samples.removeAll(keepingCapacity: true); lock.unlock()
        input.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] buffer, _ in
            self?.handle(buffer)
        }
        engine.prepare()
        try engine.start()
        isRecording = true
    }

    func stop() -> [Float] {
        guard isRecording else { return [] }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        isRecording = false
        lock.lock()
        let captured = samples
        samples = []
        lock.unlock()
        return captured
    }

    private func handle(_ buffer: AVAudioPCMBuffer) {
        if let channel = buffer.floatChannelData?[0], buffer.frameLength > 0 {
            let count = Int(buffer.frameLength)
            var sum: Float = 0
            for i in 0..<count { sum += channel[i] * channel[i] }
            let rms = sqrt(sum / Float(count))
            let decibels = 20 * log10(max(rms, 1e-7))
            let level = min(max((decibels + 55) / 45, 0), 1) // -55 dB → 0, -10 dB → 1
            DispatchQueue.main.async { [weak self] in self?.onLevel?(level) }
        }

        guard let converter else { return }
        let ratio = outputFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .noDataNow // keep converter state between buffers
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, let data = output.floatChannelData?[0], output.frameLength > 0 else { return }
        let converted = Array(UnsafeBufferPointer(start: data, count: Int(output.frameLength)))
        lock.lock()
        samples.append(contentsOf: converted)
        lock.unlock()
        onChunk?(converted)
    }
}

enum AudioAnalysis {
    /// True when at least ~200 ms of the clip is louder than about -46 dBFS.
    /// Skipping silent clips saves an API call and avoids made-up "Thanks for watching" transcripts.
    static func containsSpeech(_ samples: [Float]) -> Bool {
        let window = Int(AudioRecorder.sampleRate * 0.05)
        guard samples.count >= window else { return false }
        var loudWindows = 0
        var start = 0
        while start + window <= samples.count {
            var sum: Float = 0
            for i in start..<(start + window) { sum += samples[i] * samples[i] }
            if sqrt(sum / Float(window)) > 0.005 {
                loudWindows += 1
                if loudWindows >= 4 { return true }
            }
            start += window
        }
        return false
    }
}

enum WAV {
    /// 16-bit PCM mono WAV.
    static func encode(_ samples: [Float], sampleRate: Int) -> Data {
        let pcm = samples.map { Int16(max(-1, min(1, $0)) * Float(Int16.max)).littleEndian }
        let pcmBytes = pcm.count * 2
        var data = Data(capacity: 44 + pcmBytes)
        func append32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        func append16(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8)); append32(UInt32(36 + pcmBytes))
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8)); append32(16)
        append16(1); append16(1)                         // PCM, mono
        append32(UInt32(sampleRate)); append32(UInt32(sampleRate * 2))
        append16(2); append16(16)                         // block align, bits per sample
        data.append(contentsOf: Array("data".utf8)); append32(UInt32(pcmBytes))
        pcm.withUnsafeBytes { data.append(contentsOf: $0) }
        return data
    }
}

enum AudioFileLoader {
    /// Reads any audio file macOS understands and converts it to mono Float32 at the recorder's rate.
    static func loadMono(_ url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let inputFormat = file.processingFormat
        guard let input = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw RecorderError.unreadableFile
        }
        try file.read(into: input)
        let outputFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: AudioRecorder.sampleRate,
                                         channels: 1, interleaved: false)!
        guard let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else { throw RecorderError.converter }
        let capacity = AVAudioFrameCount(Double(input.frameLength) * AudioRecorder.sampleRate / inputFormat.sampleRate) + 1024
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { throw RecorderError.converter }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if supplied { inputStatus.pointee = .endOfStream; return nil }
            supplied = true
            inputStatus.pointee = .haveData
            return input
        }
        guard status != .error, let data = output.floatChannelData?[0] else { throw error ?? RecorderError.converter }
        return Array(UnsafeBufferPointer(start: data, count: Int(output.frameLength)))
    }
}

struct AudioInputDevice: Identifiable, Hashable {
    let id: AudioDeviceID
    let uid: String
    let name: String
}

enum AudioDevices {
    static func inputDevices() -> [AudioInputDevice] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap { id in
            guard inputChannelCount(id) > 0,
                  let uid = stringProperty(id, kAudioDevicePropertyDeviceUID),
                  let name = stringProperty(id, kAudioObjectPropertyName) else { return nil }
            return AudioInputDevice(id: id, uid: uid, name: name)
        }
    }

    static func deviceID(forUID uid: String) -> AudioDeviceID? {
        inputDevices().first { $0.uid == uid }?.id
    }

    private static func inputChannelCount(_ id: AudioDeviceID) -> Int {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration,
                                                 mScope: kAudioDevicePropertyScopeInput,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func stringProperty(_ id: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }
}
