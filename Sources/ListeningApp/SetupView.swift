import AppKit
import SwiftUI

/// Experimenter settings: audio / results folders, audio output, MIDI ports.
struct SetupView: View {
    @EnvironmentObject private var exp: Experiment
    @Environment(\.palette) private var pal
    @Environment(\.dismiss) private var dismiss
    /// Observed directly so port lists and "last in" refresh live.
    @ObservedObject var midi: MidiHub

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text("Setup").font(.system(size: 24, weight: .bold))
                Spacer()
                Button("Done") { dismiss() }.buttonStyle(BigButtonStyle(kind: .primary, compact: true))
                    .keyboardShortcut(.cancelAction)
            }

            section("Files") {
                folderRow("Audio folder", exp.audioFolder?.path ?? "(none)") { exp.audioFolderPath = $0 }
                Text("Experiment: \(exp.config.tracks.count) tracks · \(exp.config.conditions.count) conditions · from \(exp.configSource)")
                    .foregroundStyle(pal.muted)
                if !exp.missingFiles.isEmpty {
                    Text("Missing: \(exp.missingFiles.joined(separator: ", "))").foregroundStyle(Palette.yellow)
                }
                folderRow("Results folder", exp.resultsFolder.path) { exp.resultsFolderPath = $0 }
                HStack {
                    Button("Write experiment.json to audio folder") { exp.writeConfigTemplate() }
                    Button("Reload experiment.json") { exp.reloadConfig() }
                    Button("Export Stream Deck label files") { exp.exportDeckLabels() }
                }
                .buttonStyle(BigButtonStyle(kind: .secondary, compact: true))
            }

            section("Audio — passenger seat") {
                let devices = exp.outputDevices
                Picker("Output", selection: $exp.outputUID) {
                    Text("System output").tag("")
                    ForEach(devices) { d in Text("\(d.name) (\(d.channels) ch)").tag(d.uid) }
                    if !exp.outputUID.isEmpty && !devices.contains(where: { $0.uid == exp.outputUID }) {
                        Text(exp.outputUID == StimulusPlayer.bridgeUID ? "Immerse Auto bridge (not connected)" : "\(exp.outputUID) (not connected)")
                            .tag(exp.outputUID)
                    }
                }
                .frame(maxWidth: 560)
                Text("Playing to: \(exp.player.routeDescription)").foregroundStyle(pal.muted)
                Text("On the Immerse Auto bridge the stimulus plays only in the passenger block (outputs 17–32); on any other device on outputs 1–2.")
                    .font(.system(size: 12)).foregroundStyle(pal.faint)
                HStack {
                    Text("Level")
                    Slider(value: $exp.level, in: 0...1).frame(width: 260)
                    Text("\(Int(exp.level * 100))%").monospacedDigit()
                }
            }

            section("MIDI") {
                let outs = midi.destinations.map(\.name)
                let ins = midi.sources.map(\.name)
                Picker("Conditions → Immerse", selection: $exp.midiOut) {
                    Text("(only the \"\(MidiHub.virtualName)\" port)").tag("")
                    ForEach(withCurrent(outs, exp.midiOut), id: \.self) { Text($0).tag($0) }
                }.frame(maxWidth: 520)
                Picker("Feedback → Stream Deck", selection: $exp.midiFeedback) {
                    Text("(off)").tag("")
                    ForEach(withCurrent(outs, exp.midiFeedback), id: \.self) { Text($0).tag($0) }
                }.frame(maxWidth: 520)
                Picker("Listen to", selection: $exp.midiInFilter) {
                    Text("All MIDI inputs").tag("")
                    ForEach(withCurrent(ins, exp.midiInFilter), id: \.self) { Text($0).tag($0) }
                }.frame(maxWidth: 520)
                Text("Condition messages go out on MIDI channel \(exp.config.channel) (passenger) — set midiChannel in experiment.json to change it.")
                    .foregroundStyle(pal.muted)
                Text(midi.status).foregroundStyle(pal.muted)
                if let (m, src) = midi.lastIn {
                    Text("Last in: \(m.label) from \(src)").foregroundStyle(pal.muted)
                }
                Text("Stream Deck: dial CC\(Deck.dial) · buttons CC\(Deck.firstButton)–\(Deck.firstButton + exp.slotCount - 1) · submit CC\(Deck.submit) · latch feedback CC\(Deck.firstLatch)–\(Deck.firstLatch + exp.slotCount - 1) · track CC\(Deck.trackInfo) · score CC\(Deck.score)")
                    .font(.system(size: 12)).foregroundStyle(pal.faint)
            }

            section("Experimenter") {
                Toggle("Show condition labels under the buttons (don't use with a listener)", isOn: $exp.showLabels)
            }
            Spacer(minLength: 0)
        }
        .foregroundStyle(pal.text)
        .padding(28)
        .frame(width: 820, height: 760)
        .background(pal.pane)
    }

    private func withCurrent(_ list: [String], _ current: String) -> [String] {
        current.isEmpty || list.contains(current) ? list : list + [current]
    }

    @ViewBuilder
    private func section<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.system(size: 15, weight: .semibold)).foregroundStyle(pal.muted)
            content()
        }
        .card()
    }

    private func folderRow(_ label: String, _ path: String, set: @escaping (String) -> Void) -> some View {
        HStack {
            Text(label).frame(width: 120, alignment: .leading)
            Text(path).lineLimit(1).truncationMode(.middle).foregroundStyle(pal.muted)
            Spacer()
            Button("Choose…") {
                let p = NSOpenPanel()
                p.canChooseDirectories = true
                p.canChooseFiles = false
                p.canCreateDirectories = true
                if p.runModal() == .OK, let u = p.url { set(u.path) }
            }
            .buttonStyle(BigButtonStyle(kind: .secondary, compact: true))
        }
    }
}
