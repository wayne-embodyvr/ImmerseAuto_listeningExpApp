// Taken from the Soundboard app; the port name and onMessage (now with the source name) differ.
import CoreMIDI
import Foundation

/// One MIDI 1.0 channel message: what a room sends to Immerse, or what a controller button sends to us.
struct MidiMessage: Codable, Hashable {
    enum Kind: String, Codable, CaseIterable, Identifiable {
        case program, cc, note
        var id: String { rawValue }
        var title: String {
            switch self {
            case .program: return "Program Change"
            case .cc: return "Control Change"
            case .note: return "Note On"
            }
        }
    }

    var kind: Kind
    /// 1–16.
    var channel: Int
    /// Program, controller or note number, 0–127.
    var number: Int
    /// CC value or note velocity, 0–127 (ignored for program changes).
    var value: Int = 127

    var label: String {
        switch kind {
        case .program: return "Ch \(channel) · PC \(number)"
        case .cc: return "Ch \(channel) · CC \(number) = \(value)"
        case .note: return "Ch \(channel) · Note \(number)"
        }
    }

    /// Short form for a controller trigger, where the value doesn't matter.
    var triggerLabel: String {
        switch kind {
        case .program: return "Ch \(channel) PC \(number)"
        case .cc: return "Ch \(channel) CC \(number)"
        case .note: return "Ch \(channel) Note \(number)"
        }
    }

    /// Same button or knob, whatever value it sent.
    func sameControl(as o: MidiMessage) -> Bool { kind == o.kind && channel == o.channel && number == o.number }

    /// Universal MIDI Packet word for this message (MIDI 1.0 channel voice, group 0).
    var umpWord: UInt32 {
        let ch = UInt32(max(0, min(15, channel - 1)))
        let n = UInt32(max(0, min(127, number))), v = UInt32(max(0, min(127, value)))
        switch kind {
        case .program: return 0x2000_0000 | (0xC0 | ch) << 16 | n << 8
        case .cc: return 0x2000_0000 | (0xB0 | ch) << 16 | n << 8 | v
        case .note: return 0x2000_0000 | (0x90 | ch) << 16 | n << 8 | max(1, v)
        }
    }

    /// Reads a MIDI 1.0 channel-voice UMP word; nil for anything else (clock, note-off, sysex…).
    init?(umpWord w: UInt32) {
        guard w >> 28 == 0x2 else { return nil }
        let status = Int((w >> 16) & 0xF0), ch = Int((w >> 16) & 0x0F) + 1
        let d1 = Int((w >> 8) & 0x7F), d2 = Int(w & 0x7F)
        switch status {
        case 0x90 where d2 > 0: self.init(kind: .note, channel: ch, number: d1, value: d2)
        case 0xB0: self.init(kind: .cc, channel: ch, number: d1, value: d2)
        case 0xC0: self.init(kind: .program, channel: ch, number: d1, value: 0)
        default: return nil
        }
    }

    init(kind: Kind, channel: Int, number: Int, value: Int = 127) {
        self.kind = kind; self.channel = channel; self.number = number; self.value = value
    }
}

/// CoreMIDI: listens to every MIDI source (controllers, the Stream Deck MIDI plugin…) and sends room
/// changes both to a chosen destination and out of our own virtual source, "Embody Demo Player".
final class MidiHub: ObservableObject {
    struct Endpoint: Identifiable, Hashable {
        let id: MIDIUniqueID
        let name: String
    }

    /// The app's own virtual MIDI port.
    static let virtualName = "Listening Test"

    @Published private(set) var sources: [Endpoint] = []
    @Published private(set) var destinations: [Endpoint] = []
    @Published private(set) var lastIn: (MidiMessage, String)?
    @Published private(set) var lastOut: MidiMessage?
    @Published private(set) var status = "MIDI starting…"

    /// Called on the main queue for every channel message received.
    var onMessage: ((MidiMessage, String) -> Void)?

    private var client = MIDIClientRef()
    private var inPort = MIDIPortRef()
    private var outPort = MIDIPortRef()
    private var virtualSource = MIDIEndpointRef()
    private var ownSourceID: MIDIUniqueID = 0
    /// What we just sent, so the copy that loops back through an IAC bus isn't taken as controller input.
    private let echoLock = NSLock()
    private var recentSends: [(word: UInt32, at: Date)] = []

    private func isEcho(_ w: UInt32) -> Bool {
        echoLock.lock(); defer { echoLock.unlock() }
        recentSends.removeAll { Date().timeIntervalSince($0.at) > 0.5 }
        guard let i = recentSends.firstIndex(where: { $0.word & 0x00FF_FFFF == w & 0x00FF_FFFF }) else { return false }
        recentSends.remove(at: i)
        return true
    }

    init() {
        var err = MIDIClientCreateWithBlock(Self.virtualName as CFString, &client) { [weak self] note in
            if note.pointee.messageID == .msgSetupChanged {
                DispatchQueue.main.async { self?.rescan() }
            }
        }
        guard err == noErr else { status = "MIDI unavailable (error \(err))"; return }
        MIDIOutputPortCreate(client, "Out" as CFString, &outPort)
        err = MIDIInputPortCreateWithProtocol(client, "In" as CFString, ._1_0, &inPort) { [weak self] list, srcRef in
            let name = srcRef.map { Unmanaged<CFString>.fromOpaque($0).takeUnretainedValue() as String } ?? "MIDI"
            var got: [MidiMessage] = []
            for p in list.unsafeSequence() {
                let n = Int(p.pointee.wordCount)
                withUnsafeBytes(of: p.pointee.words) { raw in
                    let words = raw.bindMemory(to: UInt32.self)
                    for i in 0..<min(n, words.count) {
                        if let m = MidiMessage(umpWord: words[i]), self?.isEcho(words[i]) != true { got.append(m) }
                    }
                }
            }
            guard !got.isEmpty else { return }
            DispatchQueue.main.async {
                guard let self else { return }
                for m in got {
                    self.lastIn = (m, name)
                    self.onMessage?(m, name)
                }
            }
        }
        MIDISourceCreateWithProtocol(client, Self.virtualName as CFString, ._1_0, &virtualSource)
        MIDIObjectGetIntegerProperty(virtualSource, kMIDIPropertyUniqueID, &ownSourceID)
        rescan()
    }

    /// Re-lists endpoints and listens to every source except our own.
    func rescan() {
        var srcs: [Endpoint] = []
        for i in 0..<MIDIGetNumberOfSources() {
            let ep = MIDIGetSource(i)
            let e = Self.endpoint(ep)
            guard e.id != ownSourceID else { continue }
            srcs.append(e)
            let name = e.name as CFString
            MIDIPortConnectSource(inPort, ep, Unmanaged.passRetained(name).toOpaque())
        }
        sources = srcs
        destinations = (0..<MIDIGetNumberOfDestinations()).map { Self.endpoint(MIDIGetDestination($0)) }
        status = srcs.isEmpty ? "No MIDI inputs connected" : "Listening to \(srcs.count) MIDI input\(srcs.count == 1 ? "" : "s")"
    }

    /// Sends to `destinationName` (if connected) and out of our virtual source.
    func send(_ m: MidiMessage, to destinationName: String?) {
        send(word: m.umpWord, to: destinationName)
        lastOut = m
    }

    /// A fresh button press that receivers can't mistake for "no change".
    /// CC: value 0, then the real value 30 ms later, so it ends pressed and Immerse sees a new press
    /// even if it already had that value ("trigger on press" and room selects both need this).
    /// Note: note on, then note off. Program change: sent as is.
    func press(_ m: MidiMessage, to destinationName: String?) {
        let ch = UInt32(max(0, min(15, m.channel - 1))), n = UInt32(max(0, min(127, m.number)))
        switch m.kind {
        case .cc:
            send(word: 0x2000_0000 | (0xB0 | ch) << 16 | n << 8, to: destinationName)
            lastOut = m
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in self?.send(m, to: destinationName) }
        case .note:
            send(m, to: destinationName)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                self?.send(word: 0x2000_0000 | (0x80 | ch) << 16 | n << 8, to: destinationName)
            }
        case .program:
            send(m, to: destinationName)
        }
    }

    private func send(word: UInt32, to destinationName: String?) {
        var list = MIDIEventList()
        let pkt = MIDIEventListInit(&list, ._1_0)
        var w = word
        echoLock.lock(); recentSends.append((w, Date())); echoLock.unlock()
        _ = MIDIEventListAdd(&list, MemoryLayout<MIDIEventList>.size, pkt, 0, 1, &w)
        if let destinationName {
            for i in 0..<MIDIGetNumberOfDestinations() {
                let ep = MIDIGetDestination(i)
                if Self.endpoint(ep).name == destinationName { MIDISendEventList(outPort, ep, &list) }
            }
        }
        if virtualSource != 0 { MIDIReceivedEventList(virtualSource, &list) }
    }

    private static func endpoint(_ ep: MIDIEndpointRef) -> Endpoint {
        var id: MIDIUniqueID = 0
        MIDIObjectGetIntegerProperty(ep, kMIDIPropertyUniqueID, &id)
        var name: Unmanaged<CFString>?
        MIDIObjectGetStringProperty(ep, kMIDIPropertyDisplayName, &name)
        return Endpoint(id: id, name: (name?.takeRetainedValue() as String?) ?? "MIDI \(id)")
    }
}
