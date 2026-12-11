import AppKit
import Foundation
import SwiftUI

/// Stream Deck MIDI map (same as ListeningExp.m and the lstExp Stream Deck profile).
enum Deck {
    static let dial = 20            // in: score 0–100 for the active condition
    static let firstButton = 21     // in: CC21… = condition buttons 1…n
    static let submit = 26          // in: submit
    static let firstLatch = 51      // out: CC51… = button n lit (127) / off (0)
    static let trackInfo = 56       // out: track / metric step, see trackinfo_translation.xml
    static let score = 58           // out: active score 0–100, 101 = not rated yet
    /// The Stream Deck profile's MIDI channel (in and feedback).
    static let channel = 1
}

/// One listening session: the state machine from ListeningExp.m, driven by the touch screen or the Stream Deck.
final class Experiment: ObservableObject {
    enum Stage { case welcome, running, done }

    // Settings (kept between launches)
    @AppStorage("audioFolder") var audioFolderPath = "" { didSet { objectWillChange.send(); reloadConfig() } }
    @AppStorage("resultsFolder") var resultsFolderPath = "" { didSet { objectWillChange.send() } }
    @AppStorage("midiOut") var midiOut = "IAC Driver Bus 1" { didSet { objectWillChange.send() } }
    @AppStorage("midiFeedback") var midiFeedback = "" { didSet { objectWillChange.send() } }
    @AppStorage("midiInFilter") var midiInFilter = "" { didSet { objectWillChange.send() } }
    /// Picked output device (UID); "" follows the system output. Defaults to the Immerse Auto bridge (as the Soundboard).
    @AppStorage("outputDeviceUID") var outputUID = StimulusPlayer.bridgeUID { didSet { objectWillChange.send(); player.restore(force: true) } }
    @AppStorage("showLabels") var showLabels = false { didSet { objectWillChange.send() } }

    @Published private(set) var config = ExperimentConfig.fallback
    @Published private(set) var configSource = "built-in"
    @Published private(set) var stage = Stage.welcome
    @Published var subjectID = ""
    @Published private(set) var track = 0
    @Published private(set) var metricIndex = 0
    /// orders[track][slot] = condition id behind button slot+1.
    @Published private(set) var orders: [[String]] = []
    /// scores[track][metricKey][conditionID]
    @Published private(set) var scores: [[String: [String: Int]]] = []
    @Published private(set) var activeSlot: Int?
    @Published private(set) var status = ""
    @Published private(set) var statusIsError = false
    @Published private(set) var savedFile: URL?
    @Published var level: Double = 1 { didSet { player.level = Float(level) } }

    let midi = MidiHub()
    let player = StimulusPlayer()
    private var startedAt = Date()
    private var lastDial = -1
    private var dialArmed = false

    init() {
        midi.onMessage = { [weak self] m, src in self?.handle(m, from: src) }
        if midiFeedback.isEmpty { midiFeedback = Self.pickFeedbackPort(midi.destinations.map(\.name)) }
        player.target = { [weak self] in self?.outputTarget() }
        player.onOutputFailure = { [weak self] msg in self?.report("Audio output problem: \(msg)", error: true) }
        // A device coming or going (the bridge plugged in, the default changing): put the loop back where it belongs.
        SystemAudio.onOutputsChange { [weak self] in self?.player.restore(); self?.objectWillChange.send() }
        reloadConfig()
        subjectID = suggestedSubjectID()
    }

    // MARK: Folders

    var audioFolder: URL? {
        if !audioFolderPath.isEmpty { return URL(fileURLWithPath: audioFolderPath) }
        return Bundle.main.resourceURL.map { $0.appendingPathComponent("Audio") }
            .flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
    }

    var resultsFolder: URL {
        if !resultsFolderPath.isEmpty { return URL(fileURLWithPath: resultsFolderPath) }
        return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ListeningTest")
    }

    func reloadConfig() {
        (config, configSource) = ExperimentConfig.load(from: audioFolder)
    }

    /// Files the config names that aren't in the audio folder.
    var missingFiles: [String] {
        guard let f = audioFolder else { return config.tracks.map(\.file) }
        return config.tracks.map(\.file).filter { !FileManager.default.fileExists(atPath: f.appendingPathComponent($0).path) }
    }

    func suggestedSubjectID() -> String {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: resultsFolder.path)) ?? []
        let nums = names.compactMap { n -> Int? in
            guard n.hasPrefix("subject_") else { return nil }
            return Int(n.dropFirst(8).prefix(3))
        }
        return String(format: "subject_%03d", (nums.max() ?? 0) + 1)
    }

    // MARK: Output device

    var outputDevices: [SystemAudio.Device] { SystemAudio.outputDevices() }

    /// The picked device while it's connected (pinned there), otherwise the system output.
    func outputTarget() -> OutputTarget {
        if !outputUID.isEmpty, let d = SystemAudio.device(withUID: outputUID) { return OutputTarget(device: d, pinned: true) }
        return .system()
    }

    /// The picked device isn't connected, so audio follows the system output instead.
    var outputMissing: Bool { !outputUID.isEmpty && SystemAudio.device(withUID: outputUID) == nil }

    var outputName: String {
        if outputUID == StimulusPlayer.bridgeUID, !outputMissing { return "Immerse · Passenger" }
        return SystemAudio.name(of: outputTarget().device)
    }

    // MARK: Session

    var metricKey: String { config.tracks[track].metrics[metricIndex] }
    var metric: ExperimentConfig.Metric { config.metric(metricKey) }
    var slotCount: Int { config.conditions.count }

    /// Overall progress 0–1, counting each (track, metric) step.
    var progress: Double {
        let steps = config.tracks.map(\.metrics.count)
        let total = steps.reduce(0, +)
        guard total > 0 else { return 0 }
        let done = steps.prefix(track).reduce(0, +) + metricIndex
        return stage == .done ? 1 : Double(done) / Double(total)
    }

    func score(slot: Int) -> Int? {
        guard stage == .running, track < orders.count, slot < orders[track].count else { return nil }
        return scores[track][metricKey]?[orders[track][slot]]
    }

    func conditionID(slot: Int) -> String {
        guard track < orders.count, slot < orders[track].count else { return "?" }
        return orders[track][slot]
    }

    func start() {
        reloadConfig()
        let missing = missingFiles
        guard missing.isEmpty else {
            report("Missing audio in \(audioFolder?.path ?? "(no audio folder)"): \(missing.joined(separator: ", "))", error: true)
            return
        }
        guard !config.tracks.isEmpty, !config.conditions.isEmpty else { report("The experiment has no tracks or conditions.", error: true); return }
        let ids = config.conditions.map(\.id)
        orders = config.tracks.map { _ in (config.shuffle ?? true) ? ids.shuffled() : ids }
        scores = config.tracks.map { t in Dictionary(uniqueKeysWithValues: t.metrics.map { ($0, [String: Int]()) }) }
        track = 0
        metricIndex = 0
        savedFile = nil
        startedAt = Date()
        stage = .running
        resetStep()
        startTrackAudio()
        report("Track 1 — pick a version and rate it.")
    }

    /// Ends the session early (results so far stay in the in-progress file).
    func abort() {
        player.stop()
        stage = .welcome
        activeSlot = nil
        sendLatch(nil)
        report("Session stopped. Partial results are in the in-progress file.")
    }

    func newSession() {
        stage = .welcome
        subjectID = suggestedSubjectID()
        status = ""
    }

    private func startTrackAudio() {
        guard let folder = audioFolder else { return }
        let url = folder.appendingPathComponent(config.tracks[track].file)
        do {
            try player.load(url, lowpassHz: config.anchorLowpassHz)
            let activeID = activeSlot.map { conditionID(slot: $0) }
            let anchor = config.conditions.first { $0.id == activeID }?.lowpassHz != nil
            try player.start(anchor: anchor)
        } catch {
            report("Audio error: \(error.localizedDescription)", error: true)
        }
    }

    private func resetStep() {
        activeSlot = nil
        dialArmed = false
        sendLatch(nil)
        sendFeedback(Deck.score, 101)
        let step = config.tracks.prefix(track).map(\.metrics.count).reduce(0, +) + metricIndex
        sendFeedback(Deck.trackInfo, min(127, step))
    }

    /// Picks the condition behind button `slot` (0-based): switches the renderer and the audio.
    func select(slot: Int) {
        guard stage == .running, slot >= 0, slot < slotCount else { return }
        let id = conditionID(slot: slot)
        guard let cond = config.conditions.first(where: { $0.id == id }) else { return }
        // As the Soundboard sends room changes: a fresh press, except a CC that turns something off.
        for c in cond.midi {
            let m = c.message(channel: config.channel)
            if m.kind == .cc && m.value == 0 { midi.send(m, to: midiOut) } else { midi.press(m, to: midiOut) }
        }
        player.setAnchor(cond.lowpassHz != nil)
        activeSlot = slot
        dialArmed = false
        sendLatch(slot)
        sendFeedback(Deck.score, score(slot: slot) ?? 101)
        report("Playing version \(slot + 1)")
    }

    /// Sets the score of `slot` (selecting it first if it isn't the one playing).
    func setScore(_ value: Int, slot: Int) {
        guard stage == .running else { return }
        if activeSlot != slot { select(slot: slot) }
        let v = max(0, min(100, value))
        scores[track][metricKey, default: [:]][conditionID(slot: slot)] = v
        sendFeedback(Deck.score, v)
    }

    var allRated: Bool { (0..<slotCount).allSatisfy { score(slot: $0) != nil } }

    func submit() {
        guard stage == .running else { return }
        guard allRated else {
            let left = (0..<slotCount).filter { score(slot: $0) == nil }.map { String($0 + 1) }
            report("Please rate every version first (not yet rated: \(left.joined(separator: ", "))).", error: true)
            return
        }
        writeResults(final: false)
        if metricIndex + 1 < config.tracks[track].metrics.count {
            metricIndex += 1
            resetStep()
            report("Same music — now rate \(metric.label).")
        } else if track + 1 < config.tracks.count {
            track += 1
            metricIndex = 0
            resetStep()
            startTrackAudio()
            report("Track \(track + 1) of \(config.tracks.count).")
        } else {
            player.stop()
            writeResults(final: true)
            stage = .done
            sendLatch(nil)
            report("Experiment complete. Results saved.")
        }
    }

    // MARK: MIDI in (Stream Deck)

    private func handle(_ m: MidiMessage, from source: String) {
        guard m.kind == .cc else { return }
        if !midiInFilter.isEmpty && source != midiInFilter { return }
        guard stage == .running else { return }
        switch m.number {
        case Deck.dial:
            guard let slot = activeSlot else { return }
            // After a switch, ignore the dial until it actually moves (as in ListeningExp.m).
            if !dialArmed {
                if lastDial < 0 || abs(m.value - lastDial) > 1 { dialArmed = true } else { return }
            }
            lastDial = m.value
            setScore(m.value, slot: slot)
        case Deck.firstButton..<(Deck.firstButton + slotCount) where m.value > 0:
            select(slot: m.number - Deck.firstButton)
        case Deck.submit where m.value > 0:
            submit()
        default:
            break
        }
    }

    // MARK: MIDI out (Stream Deck feedback)

    private func sendFeedback(_ cc: Int, _ value: Int) {
        guard !midiFeedback.isEmpty else { return }
        midi.send(MidiMessage(kind: .cc, channel: Deck.channel, number: cc, value: max(0, min(127, value))), to: midiFeedback)
    }

    private func sendLatch(_ slot: Int?) {
        for k in 0..<slotCount { sendFeedback(Deck.firstLatch + k, k == slot ? 127 : 0) }
    }

    static func pickFeedbackPort(_ names: [String]) -> String {
        names.first { $0.localizedCaseInsensitiveContains("Daw2StreamDeck") }
            ?? names.first { $0.contains("IAC Driver Bus 1") } ?? ""
    }

    // MARK: Results

    private var stamp: String {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd_HHmmss"
        return f.string(from: startedAt)
    }

    private var safeSubject: String {
        let s = subjectID.trimmingCharacters(in: .whitespaces)
        let cleaned = s.map { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" ? $0 : "_" }
        return cleaned.isEmpty ? "unknown" : String(cleaned)
    }

    /// Same CSV layout as ListeningExp.m (analyzeResults.m reads it), plus an order file that records
    /// which condition sat behind which button. In-progress results go to a separate file that
    /// analyzeResults.m's *_results_*.csv pattern doesn't pick up; it is removed once the final file is written.
    private func writeResults(final: Bool) {
        let ids = config.conditions.map(\.id)
        var csv = "Track,Metric," + ids.map { "Score\($0)" }.joined(separator: ",") + "\n"
        for (t, tr) in config.tracks.enumerated() {
            for key in tr.metrics {
                let row = ids.map { scores[t][key]?[$0].map(String.init) ?? "NaN" }
                csv += "\(t + 1),\(config.metric(key).label),\(row.joined(separator: ","))\n"
            }
        }
        var order = "Track,File," + (1...slotCount).map { "Button\($0)" }.joined(separator: ",") + "\n"
        for (t, tr) in config.tracks.enumerated() {
            order += "\(t + 1),\(tr.file),\(orders[t].joined(separator: ","))\n"
        }
        let dir = resultsFolder
        let partial = dir.appendingPathComponent("\(safeSubject)_inprogress_\(stamp).csv")
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try order.write(to: dir.appendingPathComponent("\(safeSubject)_order_\(stamp).csv"), atomically: true, encoding: .utf8)
            if final {
                let url = dir.appendingPathComponent("\(safeSubject)_results_\(stamp).csv")
                try csv.write(to: url, atomically: true, encoding: .utf8)
                try? FileManager.default.removeItem(at: partial)
                savedFile = url
            } else {
                try csv.write(to: partial, atomically: true, encoding: .utf8)
            }
        } catch {
            report("Couldn't save results: \(error.localizedDescription)", error: true)
        }
    }

    /// Writes the Stream Deck MIDI-steps label files (track/metric and score) for this experiment.
    func exportDeckLabels() {
        var steps = ""
        var v = 0
        for (t, tr) in config.tracks.enumerated() {
            for key in tr.metrics {
                let label = config.metric(key).label.replacingOccurrences(of: " ", with: "&#xA;")
                steps += "    <Step value=\"\(v)\" display=\"Track \(t + 1)/\(config.tracks.count)&#xA;&#xA;\(label)\"/>\n"
                v += 1
            }
        }
        var score = ""
        for s in 0...100 { score += "    <Step value=\"\(s)\" display=\"Score&#xA;\(s)&#xA;&#xA;\(qualityWord(s))\"/>\n" }
        score += "    <Step value=\"101\" display=\"Score&#xA;--\"/>\n"
        func wrap(_ body: String) -> String {
            "<?xml version=\"1.0\" encoding=\"utf-8\" ?>\n<MidiSteps version=\"1.1\">\n" +
            "  <Default send=\"no\" receive=\"yes\" displayonsend=\"yes\" useclosestvalueonreceive=\"yes\"/>\n" +
            "  <StepValues>\n" + body + "  </StepValues>\n</MidiSteps>\n"
        }
        do {
            try FileManager.default.createDirectory(at: resultsFolder, withIntermediateDirectories: true)
            try wrap(steps).write(to: resultsFolder.appendingPathComponent("trackinfo_translation.xml"), atomically: true, encoding: .utf8)
            try wrap(score).write(to: resultsFolder.appendingPathComponent("score_translation.xml"), atomically: true, encoding: .utf8)
            report("Stream Deck label files written to \(resultsFolder.path)")
            NSWorkspace.shared.activateFileViewerSelecting([resultsFolder.appendingPathComponent("trackinfo_translation.xml")])
        } catch {
            report("Couldn't write label files: \(error.localizedDescription)", error: true)
        }
    }

    func writeConfigTemplate() {
        guard let folder = audioFolder else { report("Pick an audio folder first.", error: true); return }
        let url = folder.appendingPathComponent("experiment.json")
        do {
            try config.write(to: url)
            configSource = "experiment.json"
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } catch {
            report("Couldn't write experiment.json: \(error.localizedDescription)", error: true)
        }
    }

    private func report(_ s: String, error: Bool = false) {
        status = s
        statusIsError = error
    }
}
