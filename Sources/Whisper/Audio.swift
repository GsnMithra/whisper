import AVFoundation
import AudioToolbox
import CoreAudio

enum RecorderError: LocalizedError {
    case noInput, converter, unreadableFile
    case microphone(String, OSStatus)
    var errorDescription: String? {
        switch self {
        case .noInput: return "No microphone input is available."
        case .converter: return "Could not set up audio conversion."
        case .unreadableFile: return "Could not read that audio file."
        case .microphone(let step, let status): return "The microphone failed to \(step) (\(status))."
        }
    }
}

/// Captures microphone audio as 24 kHz mono Float32 samples (the rate OpenAI's streaming API takes)
/// and reports a live level for the waveform.
///
/// The microphone is open only while recording, and it's the one microphone chosen (see MicrophoneCapture): while a
/// Bluetooth headset's mic is open, macOS plays everything on those headphones in call quality.
final class AudioRecorder {
    static let sampleRate: Double = 24_000

    var onLevel: ((Float) -> Void)?
    /// Called off the main thread with each converted chunk, for streaming while the user talks.
    var onChunk: (([Float]) -> Void)?
    private(set) var isRecording = false

    /// Only while recording.
    private var capture: MicrophoneCapture?
    /// Converts what the microphone delivers, in order, away from its real-time thread.
    private let queue = DispatchQueue(label: "local.whisper.recorder", qos: .userInitiated)
    private var converter: AVAudioConverter?
    private let outputFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: AudioRecorder.sampleRate,
                                             channels: 1, interleaved: false)!
    private var samples: [Float] = []
    private var activity = SpeechActivity()
    private let lock = NSLock()

    /// How long the microphone has heard no speech: the user stopped talking this long ago.
    var trailingSilence: TimeInterval { lock.withLock { activity.silentSeconds } }

    func start(deviceUID: String) throws {
        guard !isRecording else { return }
        guard let device = AudioDevices.recordingDevice(chosen: deviceUID) else { throw RecorderError.noInput }
        let capture = MicrophoneCapture { [weak self] buffer in
            self?.queue.async { [weak self] in self?.handle(buffer) }
        }
        let format = try capture.open(device) // on failure the capture closes itself as it goes
        guard let converter = AVAudioConverter(from: format, to: outputFormat) else { throw RecorderError.converter }
        self.converter = converter
        lock.lock(); samples.removeAll(keepingCapacity: true); activity = SpeechActivity(); lock.unlock()
        try capture.start()
        self.capture = capture
        isRecording = true
        if device != Self.loggedDevice {
            Self.loggedDevice = device
            Log.info("Recording from \(AudioDevices.name(device) ?? "a microphone") (\(Int(format.sampleRate)) Hz)")
        }
    }

    /// The microphone last named in the log, so it's named once each time it changes rather than every recording.
    private static var loggedDevice: AudioDeviceID?

    /// Sets the microphone unit up on the device recording would use and closes it again without starting it: no
    /// audio is captured and no microphone runs. nil (skipped) when this process may not use the microphone, so the
    /// check can never bring up the permission prompt.
    static func checkSetup(deviceUID: String) throws -> (device: AudioDeviceID, format: AVAudioFormat)? {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return nil }
        guard let device = AudioDevices.recordingDevice(chosen: deviceUID) else { throw RecorderError.noInput }
        let capture = MicrophoneCapture { _ in }
        let format = try capture.open(device)
        capture.close()
        return (device, format)
    }

    func stop() -> [Float] {
        guard isRecording else { return [] }
        // Closing frees the microphone at once, and nothing calls back afterwards.
        capture?.close()
        capture = nil
        queue.sync {} // the last buffers are converted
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
        _ = activity.feed(converted)
        lock.unlock()
        onChunk?(converted)
    }
}

/// One recording's audio unit, opened on a single microphone.
///
/// Not AVAudioEngine: its input starts out on the system's default microphone and only then moves to the one asked
/// for, so with a Bluetooth headset as the default it still opened the headset's mic (the music dropped to call
/// quality while recording), and freeing an engine could crash inside AVFAudio while one of its notifications was
/// still on the way. A HAL unit set up in the order below touches no other microphone, and it stops and closes
/// synchronously.
private final class MicrophoneCapture {
    private var unit: AudioUnit?
    private var format: AVAudioFormat?
    private var list: UnsafeMutableAudioBufferListPointer?
    private var channels: [UnsafeMutablePointer<Float>] = []
    private var capacity: UInt32 = 0
    private let deliver: (AVAudioPCMBuffer) -> Void

    /// `deliver` gets each buffer on the audio thread, in the microphone's own format.
    init(deliver: @escaping (AVAudioPCMBuffer) -> Void) { self.deliver = deliver }

    deinit {
        close()
        channels.forEach { $0.deallocate() }
        if let list { free(list.unsafeMutablePointer) }
    }

    /// Sets the unit up on `device` and returns the format its audio comes in. Nothing is heard until start().
    func open(_ device: AudioDeviceID) throws -> AVAudioFormat {
        var description = AudioComponentDescription(componentType: kAudioUnitType_Output,
                                                    componentSubType: kAudioUnitSubType_HALOutput,
                                                    componentManufacturer: kAudioUnitManufacturer_Apple,
                                                    componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &description) else { throw RecorderError.noInput }
        var instance: AudioUnit?
        try check(AudioComponentInstanceNew(component, &instance), "open")
        guard let unit = instance else { throw RecorderError.noInput }
        self.unit = unit

        // Input on and output off before the device is chosen (Apple's TN2091 order): the unit then uses that one
        // microphone and never the system's default.
        var on: UInt32 = 1, off: UInt32 = 0
        let flagSize = UInt32(MemoryLayout<UInt32>.size)
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &on, flagSize),
                  "turn on input")
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &off, flagSize),
                  "turn off output")
        var id = device
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &id,
                                       UInt32(MemoryLayout<AudioDeviceID>.size)), "select the microphone")

        // Its own rate and channels, as Float32: the unit can't change the rate of what it records.
        var hardware = AudioStreamBasicDescription()
        var formatSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try check(AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &hardware,
                                       &formatSize), "read its format")
        guard hardware.mSampleRate > 0, hardware.mChannelsPerFrame > 0 else { throw RecorderError.noInput }
        let format = try Self.format(rate: hardware.mSampleRate, channels: hardware.mChannelsPerFrame)
        var client = format.streamDescription.pointee
        try check(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &client,
                                       formatSize), "set the recording format")

        var frames: UInt32 = 0
        var framesSize = UInt32(MemoryLayout<UInt32>.size)
        _ = AudioUnitGetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &frames,
                                 &framesSize)
        capacity = max(frames, 8192)
        channels = (0..<Int(format.channelCount)).map { _ in UnsafeMutablePointer<Float>.allocate(capacity: Int(capacity)) }
        list = AudioBufferList.allocate(maximumBuffers: channels.count)
        self.format = format

        var callback = AURenderCallbackStruct(inputProc: microphoneInput,
                                              inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0,
                                       &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)), "listen")
        try check(AudioUnitInitialize(unit), "get ready")
        return format
    }

    func start() throws {
        guard let unit else { throw RecorderError.noInput }
        try check(AudioOutputUnitStart(unit), "start")
    }

    /// Stops and closes the unit. Stopping waits for the audio thread, so nothing calls back once this returns.
    func close() {
        guard let unit else { return }
        AudioOutputUnitStop(unit)
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
        self.unit = nil
    }

    /// On the audio thread: pulls the new audio out of the unit and hands over a copy.
    fileprivate func render(_ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>, _ time: UnsafePointer<AudioTimeStamp>,
                            _ bus: UInt32, _ frames: UInt32) -> OSStatus {
        guard let unit, let list, let format, frames > 0, frames <= capacity else { return noErr }
        let bytes = frames * UInt32(MemoryLayout<Float>.size)
        for (index, channel) in channels.enumerated() {
            list[index] = AudioBuffer(mNumberChannels: 1, mDataByteSize: bytes, mData: UnsafeMutableRawPointer(channel))
        }
        let status = AudioUnitRender(unit, flags, time, bus, frames, list.unsafeMutablePointer)
        guard status == noErr, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
              let destination = buffer.floatChannelData else { return status }
        buffer.frameLength = frames
        for (index, channel) in channels.enumerated() { destination[index].update(from: channel, count: Int(frames)) }
        deliver(buffer)
        return noErr
    }

    private static func format(rate: Double, channels: UInt32) throws -> AVAudioFormat {
        if channels > 2, let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | channels) {
            return AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, interleaved: false, channelLayout: layout)
        }
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: min(channels, 2),
                                         interleaved: false) else { throw RecorderError.converter }
        return format
    }
}

/// The microphone unit's real-time input callback.
private let microphoneInput: AURenderCallback = { refCon, flags, time, bus, frames, _ in
    Unmanaged<MicrophoneCapture>.fromOpaque(refCon).takeUnretainedValue().render(flags, time, bus, frames)
}

private func check(_ status: OSStatus, _ step: String) throws {
    guard status == noErr else { throw RecorderError.microphone(step, status) }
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

/// Tells speech from the room's background noise, in 20 ms windows, as audio comes in. Used to notice when the
/// user has stopped talking while still holding fn, so the work after release can start early.
struct SpeechActivity {
    /// Seconds since the last window that sounded like speech (0 while the user is talking).
    private(set) var silentSeconds: Double = 0
    private var floor: Float = -1 // background noise level, following the quietest recent windows

    /// Feeds 24 kHz samples. Returns true when any of them sounded like speech.
    mutating func feed(_ samples: [Float]) -> Bool {
        let window = Int(AudioRecorder.sampleRate * 0.02)
        var heard = false
        var start = 0
        while start < samples.count {
            let end = min(start + window, samples.count)
            var sum: Float = 0
            for i in start..<end { sum += samples[i] * samples[i] }
            let rms = sqrt(sum / Float(end - start))
            // The floor drops to any quieter window at once and creeps up slowly, so speech never becomes "noise".
            floor = floor < 0 ? rms : min(rms, floor + 0.00002)
            if rms > max(0.004, floor * 3) {
                heard = true
                silentSeconds = 0
            } else {
                silentSeconds += Double(end - start) / AudioRecorder.sampleRate
            }
            start = end
        }
        return heard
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

    /// The microphone to record from: the one chosen in Settings while it's connected; otherwise (Automatic) the
    /// system's, unless that's a Bluetooth headset's. Recording from a headset's mic switches the headphones from music
    /// to call quality for everything they play, so the Mac's own microphone is used instead (it hears you better
    /// too), or a wired USB one; the headset's only when there's no other. nil only when there's no microphone at all.
    static func recordingDevice(chosen uid: String) -> AudioDeviceID? {
        let inputs = inputDevices()
        if !uid.isEmpty, let chosen = inputs.first(where: { $0.uid == uid }) { return chosen.id }
        guard let current = defaultInput() else { return inputs.first?.id }
        guard isBluetooth(current) else { return current }
        for transport in [kAudioDeviceTransportTypeBuiltIn, kAudioDeviceTransportTypeUSB] {
            if let wired = inputs.first(where: { transportType($0.id) == transport }) { return wired.id }
        }
        return current
    }

    /// The system's default input.
    static func defaultInput() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id) == noErr,
              id != 0 else { return nil }
        return id
    }

    static func isBluetooth(_ id: AudioDeviceID) -> Bool {
        let transport = transportType(id)
        return transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
    }

    static func transportType(_ id: AudioDeviceID) -> UInt32 {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr ? value : 0
    }

    static func name(_ id: AudioDeviceID) -> String? { stringProperty(id, kAudioObjectPropertyName) }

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
