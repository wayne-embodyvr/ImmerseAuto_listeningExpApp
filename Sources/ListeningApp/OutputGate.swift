// Taken unchanged from the Soundboard app (only the seat-count reference and queue label differ).
import AudioToolbox
import AVFoundation
import CoreAudio
import os

/// Where an engine's output should go right now. `pinned`: a device picked in the app that is connected, so
/// the engine stays on it whatever the Mac's default output does; otherwise it follows the system output.
struct OutputTarget: Equatable {
    let device: AudioDeviceID
    let pinned: Bool

    static func system() -> OutputTarget { OutputTarget(device: SystemAudio.defaultOutputDevice(), pinned: false) }
}

/// Tries again to put an output back after it failed: soon at first, then every 2 s, and after 10 s every 5 s
/// for as long as something still waits for the output (the owner's retry ends the chain when nothing does).
/// Reports once it has been failing for 2 s. Output changes and new requests try again too.
struct OutputRetry {
    private var count = 0
    private var since = Date()
    private var reported = false
    private var pending: DispatchWorkItem?

    mutating func cancel() {
        pending?.cancel()
        pending = nil
    }

    /// The output works again, or nothing waits for it any more.
    mutating func reset() {
        cancel()
        count = 0
        reported = false
    }

    /// Schedules `retry` (main thread); true when the failure should be reported now.
    mutating func failed(retry: @escaping () -> Void) -> Bool {
        cancel()
        let now = Date()
        if count == 0 { since = now }
        count += 1
        let failing = now.timeIntervalSince(since)
        let report = failing >= 2 && !reported
        if report { reported = true }
        let item = DispatchWorkItem(block: retry)
        pending = item
        let delay = failing < 10 ? min(2, 0.25 * pow(2, Double(count - 1))) : 5
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        return report
    }
}

enum OutputError: LocalizedError {
    case unavailable
    case unverified
    case coreAudio(OSStatus)

    var errorDescription: String? {
        switch self {
        case .unavailable: return "No audio output is available."
        case .unverified: return "The audio output didn't take the selected device."
        case .coreAudio(let status): return "Core Audio error \(status)."
        }
    }
}

/// macOS moves a running engine's output unit to a new default output device by itself, even after the app
/// bound it to another device: about half a second after the default changes it plays 10–40 ms there, then
/// stops the engine and posts a configuration change. Rebinding after that can't take the audio back, so each
/// engine's unit carries a gate that zeroes what it renders from the moment such a move is possible (the default
/// changes while the engine is pinned, or the unit lands on another device) until its owner has put the unit
/// back and checked it. Core Audio's threads only shut it; the owner opens it, on main, after checking.
final class OutputGate {
    /// What the render thread reads. Never freed: the render notify can run at any time.
    fileprivate struct Shared {
        let lock: UnsafeMutablePointer<os_unfair_lock>
        let open: UnsafeMutablePointer<UInt32>
    }
    private let shared: UnsafeMutablePointer<Shared>
    private weak var engine: AVAudioEngine?

    // Guarded by shared.lock. No Core Audio calls are made while holding it.
    private var unit: AudioUnit?
    private var expected = AudioDeviceID(0)
    private var pinned = false
    private var generation = 0
    private var quietUntil = DispatchTime(uptimeNanoseconds: 0)
    /// The new default macOS is expected to move the unit to (0: none), the change it belongs to, and how long
    /// to wait for that move; `resolved`: the latest change whose move was seen.
    private var awaited = AudioDeviceID(0)
    private var awaitedChange = DispatchTime(uptimeNanoseconds: 0)
    private var awaitUntil = DispatchTime(uptimeNanoseconds: 0)
    private var resolved = DispatchTime(uptimeNanoseconds: 0)
    private var waiting: Int?
    private var reverifyQueued = false

    /// Main thread: the owner checks its output again (it reopens the gate, or keeps it shut and says why).
    var onReverify: (() -> Void)?

    /// How long a pinned engine stays silent after the default output changes: macOS moves it ~0.45–0.56 s later.
    static let quietTime = 0.75
    /// Longest wait for that move before opening anyway (should macOS not move the unit this time).
    static let awaitTime = 2.0
    /// Before the owner rechecks after the unit was moved (macOS stops the engine and reports it ~0.15 s later).
    static let settleTime = 0.35

    /// Under the lock: when an opening may next happen (nil: now). A pinned unit waits out the quiet time, and
    /// for macOS's move to the new default (that move shuts the gate again and the owner rechecks).
    private func openingDeadline() -> DispatchTime? {
        guard pinned else { return nil }
        let now = DispatchTime.now()
        if now < quietUntil { return quietUntil }
        if awaited != 0 && now < awaitUntil { return awaitUntil }
        return nil
    }

    init(engine: AVAudioEngine) {
        let lock = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
        let open = UnsafeMutablePointer<UInt32>.allocate(capacity: 1)
        open.initialize(to: 0)
        shared = .allocate(capacity: 1)
        shared.initialize(to: Shared(lock: lock, open: open))
        self.engine = engine
        Self.register(self)
    }

    private func locked<T>(_ body: () -> T) -> T {
        os_unfair_lock_lock(shared.pointee.lock)
        defer { os_unfair_lock_unlock(shared.pointee.lock) }
        return body()
    }

    private func shutLocked() {
        shared.pointee.open.pointee = 0
        generation += 1
        waiting = nil
    }

    /// Puts the gate on the engine's output unit (again, if the engine has a new one). Main thread, before the
    /// engine starts; throws if it can't, so nothing plays ungated.
    func install() throws {
        guard let current = engine?.outputNode.audioUnit else { throw OutputError.unverified }
        guard locked({ current != unit }) else { return }
        locked { shutLocked() }
        let refCon = UnsafeMutableRawPointer(shared)
        let notify = AudioUnitAddRenderNotify(current, outputGateRender, refCon)
        guard notify == noErr else { throw OutputError.coreAudio(notify) }
        let listener = AudioUnitAddPropertyListener(current, kAudioOutputUnitProperty_CurrentDevice, outputGateMoved,
                                                    Unmanaged.passUnretained(self).toOpaque())
        guard listener == noErr else {
            AudioUnitRemoveRenderNotify(current, outputGateRender, refCon)
            throw OutputError.coreAudio(listener)
        }
        locked { unit = current }
    }

    /// The device the owner binds the unit to, and whether it's pinned there. Main thread, before binding, so the
    /// unit moving there isn't taken for a stray move. An engine following the system output waits for nothing;
    /// one pinned shortly after a default change it wasn't pinned for (the picked device just came back or was
    /// just picked) waits as if it had been pinned all along, since macOS may still move it to that default.
    func expect(_ target: OutputTarget) {
        let change = Self.lastChange()
        locked {
            expected = target.device
            pinned = target.pinned
            guard target.pinned, let change, change.device != target.device, change.at > resolved,
                  DispatchTime.now() < change.at + Self.awaitTime else { return }
            quietUntil = max(quietUntil, change.at + Self.quietTime)
            if awaited == 0 { awaitMove(to: change.device, after: change.at) }
        }
    }

    /// Under the lock.
    private func awaitMove(to device: AudioDeviceID, after change: DispatchTime) {
        awaited = device
        awaitedChange = change
        awaitUntil = change + Self.awaitTime
    }

    /// The gate sits on the engine's current output unit (so opening it controls what that unit plays).
    func covers(_ engine: AVAudioEngine) -> Bool {
        let current = engine.outputNode.audioUnit
        return locked { current != nil && current == unit }
    }

    /// Silences the unit until the owner opens it again. Main thread.
    func shut() { locked { shutLocked() } }

    /// Taken before the owner checks its output; `open` refuses it if anything shut the gate since.
    func ticket() -> Int { locked { generation } }

    /// Main thread, once the owner has checked that the unit is on its device. After a default change it waits
    /// (see openingDeadline), then checks the unit's device again before opening.
    func open(_ ticket: Int) {
        enum Opening { case opened, refused, wait(DispatchTime), notInstalled }
        let opening = locked { () -> Opening in
            guard unit != nil else { return .notInstalled }
            guard ticket == generation else { return .refused }
            if let deadline = openingDeadline() {
                waiting = ticket
                return .wait(deadline)
            }
            shared.pointee.open.pointee = 1
            return .opened
        }
        switch opening {
        case .opened, .notInstalled: break
        case .refused: reverify(after: 0)
        case .wait(let deadline):
            DispatchQueue.main.asyncAfter(deadline: deadline) { [weak self] in self?.openWaiting() }
        }
    }

    private func openWaiting() {
        let read = locked { unit }
        let device = read.flatMap { Self.device(of: $0) }
        enum Opening { case opened, again(DispatchTime), recheck, none }
        let opening = locked { () -> Opening in
            guard let ticket = waiting else { return .none }
            guard ticket == generation, let read, read == unit, device == expected else {
                waiting = nil
                return .recheck
            }
            if let deadline = openingDeadline() { return .again(deadline) }
            waiting = nil
            shared.pointee.open.pointee = 1
            return .opened
        }
        switch opening {
        case .opened: NSLog("%@", "Soundboard output: unmuted on \(device ?? 0) after checking it")
        case .none: break
        case .recheck: reverify(after: 0)
        case .again(let deadline):
            DispatchQueue.main.asyncAfter(deadline: deadline) { [weak self] in self?.openWaiting() }
        }
    }

    /// Asks the owner to check its output again, on main, once any quiet time has passed.
    private func reverify(after delay: Double) {
        let deadline = locked { () -> DispatchTime? in
            guard !reverifyQueued else { return nil }
            reverifyQueued = true
            return max(quietUntil, .now() + delay)
        }
        guard let deadline else { return }
        DispatchQueue.main.asyncAfter(deadline: deadline) { [weak self] in
            guard let self else { return }
            self.locked { self.reverifyQueued = false }
            self.onReverify?()
        }
    }

    /// The Mac's default output changed (the gates' queue). A pinned engine elsewhere is about to be moved there.
    /// `confirmed`: the default really is another device now. A notification that reads the same default may be
    /// a quick flip and back, so it still gets the quiet time, but no wait for a move.
    fileprivate func defaultChanged(to device: AudioDeviceID, confirmed: Bool, at time: DispatchTime) {
        let pinnedTo = locked { () -> AudioDeviceID? in
            guard unit != nil, pinned, device != expected else { return nil }
            shutLocked()
            quietUntil = max(quietUntil, time + Self.quietTime)
            if confirmed { awaitMove(to: device, after: time) }
            return expected
        }
        guard let pinnedTo else { return }
        NSLog("%@", "Soundboard output: default output changed to \(device) while pinned to \(pinnedTo): muted")
        reverify(after: 0)
    }

    /// The unit's device changed (any thread). Anywhere but where a pinned owner bound it is the system's doing.
    fileprivate func unitMoved(_ source: AudioUnit, to device: AudioDeviceID) {
        let pinnedTo = locked { () -> AudioDeviceID? in
            guard source == unit else { return nil }
            if device == awaited {
                awaited = 0
                resolved = max(resolved, awaitedChange)
            }
            guard pinned, device != expected else { return nil }
            shutLocked()
            return expected
        }
        guard let pinnedTo else { return }
        DispatchQueue.main.async { NSLog("%@", "Soundboard output: unit moved to \(device), pinned to \(pinnedTo): muted") }
        reverify(after: Self.settleTime)
    }

    // MARK: Device of an output unit

    static func device(of unit: AudioUnit) -> AudioDeviceID? {
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                   &device, &size) == noErr, device != 0 else { return nil }
        return device
    }

    static func device(of engine: AVAudioEngine) -> AudioDeviceID? { engine.outputNode.audioUnit.flatMap { device(of: $0) } }

    /// Binds the stopped engine's output unit to `device` and reads it back.
    static func bind(_ engine: AVAudioEngine, to device: AudioDeviceID) throws {
        guard device != 0, let unit = engine.outputNode.audioUnit else { throw OutputError.unavailable }
        var d = device
        let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                          &d, UInt32(MemoryLayout<AudioDeviceID>.size))
        guard status == noErr else { throw OutputError.coreAudio(status) }
        guard Self.device(of: unit) == device else { throw OutputError.unverified }
    }

    /// The engine's format for the device it was just bound to. Right after a move it can still report a stale
    /// narrow format, which on a seat device would put every seat's audio on its first outputs.
    static func checkFormat(_ hw: AVAudioFormat, of device: AudioDeviceID) throws {
        guard hw.channelCount > 0, hw.sampleRate > 0 else { throw OutputError.unverified }
        let real = SystemAudio.outputChannels(of: device)
        if real >= StimulusPlayer.seatChannels && Int(hw.channelCount) != real { throw OutputError.unverified }
    }

    // MARK: Default-output listener shared by every gate

    private static let queue = DispatchQueue(label: "co.embodyvr.listening-test.output-gate", qos: .userInteractive)
    private static let registry = NSLock()
    private static var gates: [OutputGate] = []
    /// The last real default-output change (under `registry`), for gates that get pinned after it.
    private static var change: (device: AudioDeviceID, at: DispatchTime)?

    private static func lastChange() -> (device: AudioDeviceID, at: DispatchTime)? {
        registry.lock()
        defer { registry.unlock() }
        return change
    }

    /// Last default output seen by the listener (touched only on `queue` once it's registered).
    private final class LastDefault { var device: AudioDeviceID; init(_ d: AudioDeviceID) { device = d } }

    private static func defaultOutput() -> AudioDeviceID {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil,
                                         &size, &device) == noErr else { return 0 }
        return device
    }

    /// Gates live as long as the app: Core Audio may call into them at any time.
    private static func register(_ gate: OutputGate) {
        registry.lock()
        defer { registry.unlock() }
        gates.append(gate)
        guard gates.count == 1 else { return }
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        let last = LastDefault(defaultOutput())
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue) { _, _ in
            let device = defaultOutput()
            guard device != 0 else { return }
            let time = DispatchTime.now()
            let confirmed = device != last.device
            if confirmed {
                last.device = device
                registry.lock()
                change = (device, time)
                registry.unlock()
            }
            all().forEach { $0.defaultChanged(to: device, confirmed: confirmed, at: time) }
        }
    }

    private static func all() -> [OutputGate] {
        registry.lock()
        defer { registry.unlock() }
        return gates
    }
}

/// Post-render: zero the unit's output while its gate is shut. Never blocks: the lock is only tried, a bounded
/// number of times (other threads hold it for a few instructions); if it stays taken the gate reads as shut.
private let outputGateRender: AURenderCallback = { refCon, flags, _, _, _, ioData in
    guard flags.pointee.contains(.unitRenderAction_PostRender), let ioData else { return noErr }
    let shared = refCon.assumingMemoryBound(to: OutputGate.Shared.self).pointee
    var open = false
    var tries = 0
    while tries < 64 {
        if os_unfair_lock_trylock(shared.lock) {
            open = shared.open.pointee != 0
            os_unfair_lock_unlock(shared.lock)
            break
        }
        tries += 1
    }
    guard !open else { return noErr }
    for buffer in UnsafeMutableAudioBufferListPointer(ioData) {
        if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
    }
    flags.pointee.insert(.unitRenderAction_OutputIsSilence)
    return noErr
}

private let outputGateMoved: AudioUnitPropertyListenerProc = { refCon, unit, _, _, _ in
    guard let device = OutputGate.device(of: unit) else { return }
    Unmanaged<OutputGate>.fromOpaque(refCon).takeUnretainedValue().unitMoved(unit, to: device)
}
