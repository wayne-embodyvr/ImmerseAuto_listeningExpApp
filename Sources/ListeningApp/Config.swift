import Foundation

/// What the test runs: conditions (and the MIDI that switches Immerse to each one), the rating attributes,
/// and the tracks with the attributes each is rated on.
///
/// The built-in default matches ListeningExp_short.m. To change it without rebuilding, put an
/// `experiment.json` with the same shape next to the WAVs in the audio folder (Setup can write one).
struct ExperimentConfig: Codable {
    /// One MIDI message to Immerse, on the config's `midiChannel`.
    struct Command: Codable, Hashable {
        /// "cc" (default), "program" or "note".
        var kind: MidiMessage.Kind?
        var number: Int
        var value: Int?

        func message(channel: Int) -> MidiMessage {
            MidiMessage(kind: kind ?? .cc, channel: channel, number: number, value: value ?? 127)
        }
    }

    struct Condition: Codable, Hashable {
        /// Label in the results ("R", "A", …). Never shown to the listener.
        var id: String
        /// Sent to Immerse, in order, when this condition is picked.
        var midi: [Command]
        /// If set, the stimulus is played low-passed at this frequency (the anchor).
        var lowpassHz: Double?
    }

    struct Metric: Codable, Hashable {
        var key: String
        var label: String
        /// One-line explanation shown to the listener.
        var hint: String
    }

    struct Track: Codable, Hashable {
        /// WAV file name in the audio folder.
        var file: String
        /// Metric keys rated on this track, in order.
        var metrics: [String]
    }

    /// MIDI channel (1–16) of the condition messages to Immerse. Default 2: the passenger seat's channel in
    /// Immerse's unlink mode (the Soundboard's convention: Driver 1, Passenger 2, Rear L 3, Rear R 4).
    var midiChannel: Int?
    /// Shuffle the condition-to-button order for each track (default true).
    var shuffle: Bool?
    var conditions: [Condition]
    var metrics: [Metric]
    var tracks: [Track]

    var channel: Int { max(1, min(16, midiChannel ?? 2)) }

    func metric(_ key: String) -> Metric {
        metrics.first { $0.key == key } ?? Metric(key: key, label: key, hint: "")
    }

    /// Low-pass frequency used for the anchor copy (the first condition that has one).
    var anchorLowpassHz: Double? { conditions.compactMap(\.lowpassHz).first }

    private static func cc(_ n: Int, _ v: Int) -> Command { Command(kind: .cc, number: n, value: v) }

    static let fallback = ExperimentConfig(
        midiChannel: 2,
        shuffle: true,
        conditions: [
            Condition(id: "R", midi: [cc(103, 127), cc(102, 127)]),          // hidden reference: CTC + headtracking
            Condition(id: "A", midi: [cc(103, 127), cc(102, 127)]),          // CTC + headtracking
            Condition(id: "B", midi: [cc(103, 127), cc(102, 0)]),            // CTC, no headtracking
            Condition(id: "C", midi: [cc(104, 127)]),                        // headrest stereo
            Condition(id: "D", midi: [cc(104, 0)], lowpassHz: 3500)          // anchor
        ],
        metrics: [
            Metric(key: "SI", label: "Spatial Impression",
                   hint: "How wide and external the sound feels — outside your head (high) vs. inside / narrow (low)."),
            Metric(key: "SQ", label: "Sound Quality",
                   hint: "How natural, clear and pleasant the sound is — clear and balanced (high) vs. distorted or colored (low)."),
            Metric(key: "LO", label: "Localization",
                   hint: "How clearly and stably you can place each sound — sharp and steady (high) vs. vague or wandering (low).")
        ],
        tracks: [
            Track(file: "01_rocketman.wav", metrics: ["SI", "SQ"]),
            Track(file: "02_feelinggood.wav", metrics: ["SQ", "SI"]),
            Track(file: "03_hotelcali.wav", metrics: ["LO", "SI"])
        ])

    /// `experiment.json` in `folder` if there is one, else the built-in default.
    static func load(from folder: URL?) -> (ExperimentConfig, String) {
        if let folder {
            let u = folder.appendingPathComponent("experiment.json")
            if let d = try? Data(contentsOf: u) {
                do {
                    return (try JSONDecoder().decode(ExperimentConfig.self, from: d), "experiment.json")
                } catch {
                    return (fallback, "built-in (experiment.json unreadable: \(error.localizedDescription))")
                }
            }
        }
        return (fallback, "built-in")
    }

    func write(to url: URL) throws {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        try e.encode(self).write(to: url)
    }
}
