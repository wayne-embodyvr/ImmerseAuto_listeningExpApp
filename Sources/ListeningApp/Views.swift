import SwiftUI

// MARK: - Top bar (the Soundboard's: 76 pt, big pills, drag the empty part to move the window)

struct TopBar: View {
    @EnvironmentObject private var exp: Experiment
    @Binding var night: Bool
    @Binding var setup: Bool
    static let height: CGFloat = 76

    var body: some View {
        HStack(spacing: 10) {
            Color.clear.frame(width: 72, height: 1)   // traffic lights
            Text("Listening Test").font(.system(size: 20, weight: .bold))
            if exp.stage != .welcome {
                Text(exp.subjectID).font(.system(size: 16, weight: .medium)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            if exp.stage == .running {
                Text("Track \(exp.track + 1) / \(exp.config.tracks.count)").font(.system(size: 17, weight: .semibold))
                ProgressView(value: exp.progress).frame(width: 200).tint(Palette.accent)
                Spacer(minLength: 12)
            }
            BarPill(icon: "speaker.wave.2", title: exp.outputName,
                    tint: exp.outputMissing ? Palette.yellow : nil)
            Button { night.toggle() } label: { BarPill(icon: night ? "sun.max" : "moon") }
                .buttonStyle(PressScale())
            Button { setup = true } label: { BarPill(icon: "slider.horizontal.3") }
                .buttonStyle(PressScale())
        }
        .padding(.horizontal, 16)
        .frame(height: Self.height)
        .frame(maxWidth: .infinity)
        .background { DragArea() }
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
    }
}

// MARK: - Welcome

struct WelcomeView: View {
    @EnvironmentObject private var exp: Experiment
    @Environment(\.palette) private var pal

    var body: some View {
        VStack(spacing: 28) {
            Spacer()
            VStack(alignment: .leading, spacing: 14) {
                Text("You will listen to several versions of the same music.")
                    .font(.system(size: 28, weight: .semibold))
                Text("Switch freely between versions while the music keeps playing, and move your head a little as you would naturally. Rate each version on the attribute shown. There is no correct answer — rely on what you hear.")
                    .font(.system(size: 19)).foregroundStyle(pal.muted)
                ForEach(exp.config.metrics, id: \.key) { m in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(m.label).font(.system(size: 18, weight: .semibold)).frame(width: 200, alignment: .leading)
                        Text(m.hint).font(.system(size: 17)).foregroundStyle(pal.muted)
                    }
                }
            }
            .foregroundStyle(pal.text)
            .frame(maxWidth: 960)
            .card()

            HStack(spacing: 14) {
                Text("Subject").font(.system(size: 18)).foregroundStyle(pal.muted)
                TextField("subject_001", text: $exp.subjectID)
                    .textFieldStyle(.roundedBorder).font(.system(size: 20)).frame(width: 240)
                Button { exp.start() } label: { Text("Start").frame(minWidth: 160) }
                    .buttonStyle(BigButtonStyle(kind: .primary))
                    .keyboardShortcut(.defaultAction)
                    .disabled(exp.subjectID.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            StatusLine()
            if !exp.missingFiles.isEmpty {
                Text("Audio folder is missing: \(exp.missingFiles.joined(separator: ", ")) — choose it in Setup.")
                    .font(.system(size: 15)).foregroundStyle(Palette.yellow)
            }
            if exp.outputMissing {
                Text("The Immerse bridge isn't connected — audio goes to \(SystemAudio.name(of: exp.outputTarget().device)).")
                    .font(.system(size: 15)).foregroundStyle(Palette.yellow)
            }
            Spacer()
        }
        .padding(32)
    }
}

// MARK: - Test

struct TestView: View {
    @EnvironmentObject private var exp: Experiment
    @Environment(\.palette) private var pal

    var body: some View {
        VStack(spacing: 20) {
            VStack(spacing: 6) {
                Text(exp.metric.label).font(.system(size: 36, weight: .bold)).foregroundStyle(pal.text)
                Text(exp.metric.hint).font(.system(size: 18)).foregroundStyle(pal.muted)
                    .multilineTextAlignment(.center).frame(maxWidth: 1000)
            }
            .padding(.top, 6)

            HStack(alignment: .top, spacing: 0) {
                ScaleLabels().frame(width: 100)
                HStack(spacing: 24) {
                    ForEach(0..<exp.slotCount, id: \.self) { slot in
                        ConditionColumn(slot: slot)
                    }
                }
            }
            .frame(maxHeight: .infinity)

            HStack(spacing: 16) {
                StatusLine()
                Spacer()
                Button("Stop session") { exp.abort() }
                    .buttonStyle(BigButtonStyle(kind: .secondary, compact: true))
                Button { exp.submit() } label: { Text("Submit").frame(minWidth: 260) }
                    .buttonStyle(BigButtonStyle(kind: .primary))
                    .keyboardShortcut(.defaultAction)
                    .opacity(exp.allRated ? 1 : 0.5)
            }
        }
        .padding(.horizontal, 32)
        .padding(.vertical, 20)
        .background {
            // Number keys 1…n pick a version (handy when testing without the touch screen or Stream Deck).
            ForEach(0..<min(9, exp.slotCount), id: \.self) { k in
                Button("") { exp.select(slot: k) }
                    .keyboardShortcut(KeyEquivalent(Character(String(k + 1))), modifiers: [])
                    .opacity(0).frame(width: 0, height: 0)
            }
        }
    }
}

/// The MUSHRA word bands beside the faders.
private struct ScaleLabels: View {
    @Environment(\.palette) private var pal
    var body: some View {
        GeometryReader { g in
            let h = g.size.height - ConditionColumn.headerHeight - ConditionColumn.footerHeight
            ZStack(alignment: .topTrailing) {
                ForEach(0..<5, id: \.self) { i in
                    Text(["Excellent", "Good", "Fair", "Poor", "Bad"][i])
                        .font(.system(size: 15, weight: .medium)).foregroundStyle(pal.muted)
                        .frame(width: 90, height: h / 5, alignment: .trailing)
                        .offset(y: ConditionColumn.headerHeight + CGFloat(i) * h / 5)
                }
            }
        }
    }
}

struct ConditionColumn: View {
    static let headerHeight: CGFloat = 110
    static let footerHeight: CGFloat = 60

    @EnvironmentObject private var exp: Experiment
    @Environment(\.palette) private var pal
    let slot: Int

    var body: some View {
        let active = exp.activeSlot == slot
        let score = exp.score(slot: slot)
        VStack(spacing: 0) {
            // Switches on touch-down, so A/B comparisons feel instant.
            VStack(spacing: 2) {
                Text("\(slot + 1)").font(.system(size: 40, weight: .bold))
                if exp.showLabels {
                    Text(exp.conditionID(slot: slot)).font(.system(size: 13, weight: .medium)).opacity(0.7)
                }
            }
            .foregroundStyle(active ? Color.black : pal.text)
            .frame(maxWidth: .infinity)
            .frame(height: Self.headerHeight - 16)
            .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(active ? Palette.yellow : pal.cardAlt))
            .overlay(alignment: .topTrailing) {
                if active {
                    Image(systemName: "speaker.wave.2.fill").font(.system(size: 16)).foregroundStyle(.black).padding(12)
                }
            }
            .onTouchDown { exp.select(slot: slot) }
            .padding(.bottom, 16)

            VerticalScoreSlider(value: score, active: active) { exp.setScore($0, slot: slot) }

            Text(score.map(String.init) ?? "--")
                .font(.system(size: 30, weight: .bold, design: .rounded)).monospacedDigit()
                .foregroundStyle(score == nil ? pal.faint : pal.text)
                .frame(height: Self.footerHeight)
        }
        .frame(maxWidth: .infinity)
    }
}

/// A touch fader, 0–100. Touching anywhere on it sets the score there and follows the finger.
/// Reports only when the whole-number score changes, so a drag doesn't flood the model, MIDI or redraws.
struct VerticalScoreSlider: View {
    @Environment(\.palette) private var pal
    let value: Int?
    let active: Bool
    let onChange: (Int) -> Void
    @State private var last: Int?

    var body: some View {
        GeometryReader { g in
            let h = g.size.height
            let frac = CGFloat(value ?? 0) / 100
            ZStack(alignment: .bottom) {
                RoundedRectangle(cornerRadius: 16, style: .continuous).fill(pal.card)
                ForEach(1..<5, id: \.self) { i in
                    Rectangle().fill(pal.line).frame(height: 1).offset(y: -h * CGFloat(i) / 5)
                }
                if value != nil {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(active ? Palette.accent : Palette.accent.opacity(0.45))
                        .frame(height: max(10, h * frac))
                }
            }
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(active ? Palette.yellow : pal.line, lineWidth: active ? 3 : 1))
            .transaction { $0.animation = nil }      // follow the finger exactly, no easing
            .contentShape(Rectangle())
            .highPriorityGesture(DragGesture(minimumDistance: 0)
                .onChanged { d in
                    let v = max(0, min(100, Int(((1 - d.location.y / max(1, h)) * 100).rounded())))
                    guard v != last else { return }
                    last = v
                    onChange(v)
                }
                .onEnded { _ in last = nil })
        }
        .frame(maxWidth: 150)
    }
}

struct StatusLine: View {
    @EnvironmentObject private var exp: Experiment
    @Environment(\.palette) private var pal
    var body: some View {
        Text(exp.status)
            .font(.system(size: 16, weight: exp.statusIsError ? .semibold : .regular))
            .foregroundStyle(exp.statusIsError ? Palette.red : pal.muted)
            .lineLimit(2)
    }
}

// MARK: - Done

struct DoneView: View {
    @EnvironmentObject private var exp: Experiment
    @Environment(\.palette) private var pal

    var body: some View {
        VStack(spacing: 22) {
            Image(systemName: "checkmark.circle.fill").font(.system(size: 76)).foregroundStyle(Palette.green)
            Text("Thank you!").font(.system(size: 36, weight: .bold)).foregroundStyle(pal.text)
            Text("The test is complete.").font(.system(size: 19)).foregroundStyle(pal.muted)
            if let f = exp.savedFile {
                Button("Show results file") { NSWorkspace.shared.activateFileViewerSelecting([f]) }
                    .buttonStyle(BigButtonStyle(kind: .secondary, compact: true))
                Text(f.path).font(.system(size: 12)).foregroundStyle(pal.faint).textSelection(.enabled)
            }
            Button { exp.newSession() } label: { Text("Next participant").frame(minWidth: 220) }
                .buttonStyle(BigButtonStyle(kind: .primary))
            StatusLine()
        }
    }
}
