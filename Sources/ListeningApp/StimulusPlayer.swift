import AudioToolbox
import AVFoundation
import CoreAudio

/// Loops one stimulus in the passenger seat, following the Soundboard's FilePlayer:
/// - On the Immerse Auto bridge (64 outputs = four 16-channel seat blocks) the mix goes through a matrix mixer
///   into the passenger block only (outputs 17–32, 7.1.4 in its first 12; a stereo file lands on 17–18).
/// - On any other device it plays plainly (stereo on outputs 1–2), for testing on a laptop.
/// - The output is guarded like the Soundboard's (OutputGate): bound to the picked device, silent while macOS
///   moves it, put back after configuration changes, at the same spot in the loop.
///
/// Two player nodes run sample-locked from one start time: the original and a low-passed copy (the anchor).
/// Picking a condition crossfades between them, so the loop never stops or restarts.
final class StimulusPlayer {
    static let seatChannels = 64
    static let bridgeUID = "co.embodyvr.ImmerseAutoAudioBridge.Device"
    /// The passenger seat's block: outputs 17–32 (0-based 16–31).
    static let passengerBlock = 16

    private let engine = AVAudioEngine()
    private lazy var gate = OutputGate(engine: engine)
    /// Where output should go now; nil: no output device.
    var target: () -> OutputTarget? = { OutputTarget.system() }
    /// Main thread: the output couldn't be put back after several tries.
    var onOutputFailure: ((String) -> Void)?
    private var retry = OutputRetry()

    private let dry = AVAudioPlayerNode()
    private let wet = AVAudioPlayerNode()
    private var dryBuf: AVAudioPCMBuffer?
    private var wetBuf: AVAudioPCMBuffer?
    /// Loop position (frames) the nodes started from.
    private var startFrame: AVAudioFramePosition = 0
    private var startedAt = Date()
    private var wantsPlay = false
    private(set) var anchorOn = false
    private var fadeGen = 0

    private enum OutMode { case plain, seats }
    private var outMode = OutMode.plain
    private var device = AudioDeviceID(0)
    private(set) var deviceChannels = 0
    private var matrix: AVAudioUnit?

    var level: Float = 1 { didSet { engine.mainMixerNode.outputVolume = level } }
    /// Playing into the bridge's passenger block.
    var seatMode: Bool { outMode == .seats }
    var isPlaying: Bool { wantsPlay && dry.isPlaying }

    init() {
        engine.attach(dry)
        engine.attach(wet)
        let desc = AudioComponentDescription(componentType: kAudioUnitType_Mixer, componentSubType: kAudioUnitSubType_MatrixMixer,
                                             componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        AVAudioUnit.instantiate(with: desc, options: []) { [weak self] unit, _ in
            DispatchQueue.main.async {
                guard let self, let unit else { return }
                var one: UInt32 = 1
                AudioUnitSetProperty(unit.audioUnit, kAudioUnitProperty_ElementCount, kAudioUnitScope_Input, 0, &one, 4)
                AudioUnitSetProperty(unit.audioUnit, kAudioUnitProperty_ElementCount, kAudioUnitScope_Output, 0, &one, 4)
                self.engine.attach(unit)
                self.matrix = unit
                // Started before the matrix was ready: rebuild for the seats now.
                if self.wantsPlay { self.restore(force: true) }
            }
        }
        NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
            DispatchQueue.main.async { self?.restore() }
        }
        gate.onReverify = { [weak self] in self?.restore() }
    }

    // MARK: Loading

    /// Reads `url` into memory (50 ms fade in/out) and makes the anchor copy. Stops playback.
    func load(_ url: URL, lowpassHz: Double?) throws {
        stop()
        let file = try AVAudioFile(forReading: url)
        guard let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))
        else { throw NSError(domain: "StimulusPlayer", code: 1, userInfo: [NSLocalizedDescriptionKey: "Can't allocate audio buffer"]) }
        try file.read(into: buf)
        let fs = file.processingFormat.sampleRate
        DSP.applyRamps(buf, seconds: 0.05, fs: fs)
        let lp = DSP.copy(buf)
        if let hz = lowpassHz, hz > 0, hz < fs / 2 {
            DSP.butterworthFiltFilt(lp, cutoff: hz, fs: fs)
            DSP.applyRamps(lp, seconds: 0.05, fs: fs)
        }
        dryBuf = buf
        wetBuf = lp
        startFrame = 0
    }

    // MARK: Transport

    /// Starts both loops from the top; `anchor` picks which one is heard.
    func start(anchor: Bool) throws {
        guard let b = dryBuf else { return }
        guard let t = target() else { throw OutputError.unavailable }
        anchorOn = anchor
        wantsPlay = true
        startFrame = 0
        startedAt = Date()
        do {
            let ready = try prepare(t, format: b.format)
            schedule(from: 0)
            gate.open(ready)
            retry.reset()
        } catch {
            outputFailed(error)
        }
    }

    func stop() {
        wantsPlay = false
        retry.reset()
        fadeGen += 1
        dry.stop()
        wet.stop()
    }

    /// Crossfades (~30 ms) to the anchor or the original, keeping the position.
    func setAnchor(_ on: Bool) {
        guard on != anchorOn else { return }
        anchorOn = on
        fadeGen += 1
        let gen = fadeGen
        let d0 = dry.volume, w0 = wet.volume
        let d1: Float = on ? 0 : 1, w1: Float = on ? 1 : 0
        let steps = 12
        for i in 1...steps {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.0025 * Double(i)) { [weak self] in
                guard let self, self.fadeGen == gen else { return }
                let k = Float(i) / Float(steps)
                self.dry.volume = d0 + (d1 - d0) * k
                self.wet.volume = w0 + (w1 - w0) * k
            }
        }
    }

    /// Where the loop is now (frames), from the engine while it renders, else from the clock.
    private var loopFrame: AVAudioFramePosition {
        guard let b = dryBuf, b.frameLength > 0 else { return 0 }
        let len = AVAudioFramePosition(b.frameLength)
        if dry.isPlaying, let nt = dry.lastRenderTime, nt.isSampleTimeValid || nt.isHostTimeValid,
           let pt = dry.playerTime(forNodeTime: nt), pt.isSampleTimeValid {
            return (startFrame + max(0, pt.sampleTime)) % len
        }
        let elapsed = AVAudioFramePosition(Date().timeIntervalSince(startedAt) * b.format.sampleRate)
        return (startFrame + elapsed) % len
    }

    /// Both nodes: the rest of the loop from `frame`, then the whole loop forever, from the same host time.
    private func schedule(from frame: AVAudioFramePosition) {
        guard let a = dryBuf, let b = wetBuf else { return }
        fadeGen += 1
        dry.stop()
        wet.stop()
        for (n, buf) in [(dry, a), (wet, b)] {
            if frame > 0, let tail = DSP.slice(buf, from: frame) { n.scheduleBuffer(tail, at: nil) }
            n.scheduleBuffer(buf, at: nil, options: .loops)
        }
        dry.volume = anchorOn ? 0 : 1
        wet.volume = anchorOn ? 1 : 0
        let t = AVAudioTime(hostTime: mach_absolute_time() + AVAudioTime.hostTime(forSeconds: 0.05))
        dry.play(at: t)
        wet.play(at: t)
        startFrame = frame
        startedAt = Date().addingTimeInterval(0.05)
    }

    // MARK: Output (as in the Soundboard's FilePlayer)

    private func outputVerified(_ dev: AudioDeviceID) -> Bool {
        engine.isRunning && device == dev && OutputGate.device(of: engine) == dev
            && Int(engine.outputNode.outputFormat(forBus: 0).channelCount) == deviceChannels && gate.covers(engine)
    }

    private func desiredMode(_ dev: AudioDeviceID) -> OutMode {
        SystemAudio.outputChannels(of: dev) >= Self.seatChannels && matrix != nil ? .seats : .plain
    }

    /// Puts the loop back on its output after the engine stopped or was moved, at the spot it had reached.
    func restore(force: Bool = false) {
        retry.cancel()
        guard let t = target() else { return }
        gate.expect(t)
        let ticket = gate.ticket()
        guard wantsPlay, let b = dryBuf else {
            retry.reset()
            if outputVerified(t.device) { gate.open(ticket) } else if engine.isRunning { dry.stop(); wet.stop(); engine.stop() }
            return
        }
        if !force, outputVerified(t.device), desiredMode(t.device) == outMode, dry.isPlaying {
            gate.open(ticket)
            retry.reset()
            return
        }
        let pos = loopFrame
        do {
            let ready = try prepare(t, format: b.format)
            schedule(from: pos)
            gate.open(ready)
            retry.reset()
        } catch {
            outputFailed(error)
        }
    }

    private func outputFailed(_ error: Error) {
        gate.shut()
        engine.stop()
        device = 0
        NSLog("%@", "Listening Test output: \(error.localizedDescription)")
        if retry.failed(retry: { [weak self] in self?.restore(force: true) }) { onOutputFailure?(error.localizedDescription) }
    }

    /// Gets the engine onto `t`'s device, checked, with the graph for its width. Returns the gate ticket to open
    /// once the loop is scheduled.
    private func prepare(_ t: OutputTarget, format: AVAudioFormat) throws -> Int {
        let dev = t.device
        let want = desiredMode(dev)
        gate.expect(t)
        if !outputVerified(dev) || want != outMode {
            gate.shut()
            dry.stop(); wet.stop()
            engine.stop()
            device = 0
            try OutputGate.bind(engine, to: dev)
            device = dev
            let hw = engine.outputNode.outputFormat(forBus: 0)
            deviceChannels = Int(hw.channelCount)
            do { try OutputGate.checkFormat(hw, of: dev) } catch { device = 0; throw error }
            outMode = .plain
            engine.disconnectNodeOutput(engine.mainMixerNode)
            if let m = matrix { engine.disconnectNodeOutput(m) }
            if want == .seats, let m = matrix, hw.channelCount >= Self.seatChannels, hw.sampleRate > 0,
               let wide = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | UInt32(hw.channelCount)) {
                // 7.1.4 → matrix mixer → every output of the device, only the passenger block open.
                engine.connect(engine.mainMixerNode, to: m,
                               format: AVAudioFormat(standardFormatWithSampleRate: hw.sampleRate, channelLayout: layout714))
                engine.connect(m, to: engine.outputNode,
                               format: AVAudioFormat(standardFormatWithSampleRate: hw.sampleRate, channelLayout: wide))
                outMode = .seats
            } else {
                engine.connect(engine.mainMixerNode, to: engine.outputNode, format: nil)
            }
        }
        for n in [dry, wet] {
            engine.disconnectNodeOutput(n)
            engine.connect(n, to: engine.mainMixerNode, format: format)
        }
        try gate.install()
        let ticket = gate.ticket()
        if !engine.isRunning { try engine.start() }
        guard OutputGate.device(of: engine) == dev else {
            engine.stop()
            device = 0
            throw OutputError.unverified
        }
        try applyMap()
        applyMatrix()
        engine.mainMixerNode.outputVolume = level
        return ticket
    }

    private func applyMap() throws {
        guard deviceChannels > 0, let au = engine.outputNode.audioUnit else { return }
        var map = (0..<deviceChannels).map { Int32($0) }
        let status = AudioUnitSetProperty(au, kAudioOutputUnitProperty_ChannelMap, kAudioUnitScope_Output, 0,
                                          &map, UInt32(map.count * MemoryLayout<Int32>.size))
        guard status != noErr else { return }
        guard deviceChannels < Self.seatChannels else { throw OutputError.coreAudio(status) }
    }

    /// 7.1.4 channel k → output (passenger block + k); every other output silent.
    private func applyMatrix() {
        guard outMode == .seats, let au = matrix?.audioUnit else { return }
        func set(_ scope: AudioUnitScope, _ el: UInt32, _ id: AudioUnitParameterID, _ v: Float) {
            AudioUnitSetParameter(au, id, scope, el, v, 0)
        }
        set(kAudioUnitScope_Global, 0xFFFF_FFFF, kMatrixMixerParam_Volume, 1)
        for i in 0..<12 { set(kAudioUnitScope_Input, UInt32(i), kMatrixMixerParam_Volume, 1) }
        for o in 0..<deviceChannels { set(kAudioUnitScope_Output, UInt32(o), kMatrixMixerParam_Volume, 1) }
        set(kAudioUnitScope_Input, 0, kMatrixMixerParam_Enable, 1)
        set(kAudioUnitScope_Output, 0, kMatrixMixerParam_Enable, 1)
        for seat in 0..<4 {
            let base = seat * 16
            let g: Float = base == Self.passengerBlock ? 1 : 0
            for k in 0..<12 where base + k < deviceChannels {
                set(kAudioUnitScope_Global, UInt32(k << 16 | (base + k)), kMatrixMixerParam_Volume, g)
            }
        }
    }

    /// The output in words, for Setup.
    var routeDescription: String {
        guard device != 0 else { return "No output" }
        let name = SystemAudio.name(of: device)
        return outMode == .seats ? "\(name) · passenger seat (outputs 17–32)" : "\(name) · outputs 1–2"
    }
}

// MARK: - DSP

enum DSP {
    static func copy(_ b: AVAudioPCMBuffer) -> AVAudioPCMBuffer {
        let c = AVAudioPCMBuffer(pcmFormat: b.format, frameCapacity: b.frameLength)!
        c.frameLength = b.frameLength
        for ch in 0..<Int(b.format.channelCount) {
            c.floatChannelData![ch].update(from: b.floatChannelData![ch], count: Int(b.frameLength))
        }
        return c
    }

    /// Frames `from`… to the end, as a new buffer.
    static func slice(_ b: AVAudioPCMBuffer, from: AVAudioFramePosition) -> AVAudioPCMBuffer? {
        let n = Int(b.frameLength) - Int(from)
        guard n > 0, let c = AVAudioPCMBuffer(pcmFormat: b.format, frameCapacity: AVAudioFrameCount(n)) else { return nil }
        c.frameLength = AVAudioFrameCount(n)
        for ch in 0..<Int(b.format.channelCount) {
            c.floatChannelData![ch].update(from: b.floatChannelData![ch] + Int(from), count: n)
        }
        return c
    }

    static func applyRamps(_ b: AVAudioPCMBuffer, seconds: Double, fs: Double) {
        let n = Int(b.frameLength)
        let r = min(Int(seconds * fs), n / 2)
        guard r > 1, let data = b.floatChannelData else { return }
        for ch in 0..<Int(b.format.channelCount) {
            let x = data[ch]
            for i in 0..<r {
                let g = Float(i) / Float(r - 1)
                x[i] *= g
                x[n - 1 - i] *= g
            }
        }
    }

    /// 6th-order Butterworth low-pass (three biquads, bilinear transform), forward then backward (as filtfilt).
    static func butterworthFiltFilt(_ b: AVAudioPCMBuffer, cutoff: Double, fs: Double) {
        guard let data = b.floatChannelData else { return }
        let n = Int(b.frameLength)
        let qs = [15.0, 45.0, 75.0].map { 1 / (2 * cos($0 * .pi / 180)) }
        let w0 = 2 * Double.pi * cutoff / fs
        let cosw = cos(w0), sinw = sin(w0)
        let sections: [[Double]] = qs.map { q in
            let alpha = sinw / (2 * q), a0 = 1 + alpha
            return [(1 - cosw) / 2 / a0, (1 - cosw) / a0, (1 - cosw) / 2 / a0, -2 * cosw / a0, (1 - alpha) / a0]
        }
        var tmp = [Double](repeating: 0, count: n)
        for ch in 0..<Int(b.format.channelCount) {
            let x = data[ch]
            for i in 0..<n { tmp[i] = Double(x[i]) }
            for pass in 0..<2 {
                if pass == 1 { tmp.reverse() }
                for s in sections {
                    var z1 = 0.0, z2 = 0.0
                    for i in 0..<n {
                        let v = tmp[i]
                        let y = s[0] * v + z1
                        z1 = s[1] * v - s[3] * y + z2
                        z2 = s[2] * v - s[4] * y
                        tmp[i] = y
                    }
                }
                if pass == 1 { tmp.reverse() }
            }
            for i in 0..<n { x[i] = Float(tmp[i]) }
        }
    }
}
