# Listening Test app

A native macOS app for the headrest-speaker CTC listening test, built for the car's touch screen. It runs
the `ListeningExp_short.m` experiment and borrows the Soundboard app's audio, MIDI and touch UI
(`ImmerseAuto_Soundboard/`, branch `release/mb-1.0.0.21`, used as reference only).

**Signal path:** the stimulus plays from this app into the Immerse Auto Audio Bridge, in the
**passenger seat only** (outputs 17–32; a stereo file lands on 17–18). Picking a version sends that
condition's MIDI to Immerse over the IAC bus, and Immerse switches its processing.

## Build / run

```sh
./build.sh                                # → build/Listening Test.app, with ../audioFile/*.wav bundled
swift build && .build/debug/ListeningApp  # dev run (choose the audio folder in Setup)
```

## What comes from the Soundboard

| File | From | Notes |
| --- | --- | --- |
| `OutputGate.swift` | `OutputGate.swift` | Unchanged. The output stays on the picked device, is silenced while macOS moves it, and is put back after changes. |
| `SystemAudio.swift` | `Player.swift` (SystemAudio) | Unchanged. |
| `Midi.swift` | `Midi.swift` | Own port name "Listening Test"; `onMessage` also passes the source name. |
| `StimulusPlayer.swift` | `FilePlayer.swift` | Same seat-block routing and gated, verified output. Changes: passenger block only, in-memory gapless loop, and two sample-locked nodes (original and anchor) crossfaded in about 30 ms. |
| `Theme.swift` | `Theme.swift`, `TopBar.swift`, `MusicFlow.swift` | Palette, 76 pt top bar pills, PressScale. |

## The experiment

- **Conditions:** R/A/B/C/D are shuffled behind buttons 1–5 for each track. The CCs to Immerse are the
  same as in MATLAB (R/A: CC103 127 + CC102 127; B: CC103 127 + CC102 0; C: CC104 127; D: CC104 0 plus
  a 3.5 kHz anchor low-pass).
  - **Channel:** they go out on MIDI channel **2**, the passenger channel in Immerse's unlink mode
    (Soundboard convention). Set `midiChannel` in `experiment.json` if Immerse expects another channel.
  - **Sending:** messages are sent the way the Soundboard sends room changes: a fresh "press" (CC 0 then
    the value), except a CC that sends 0.
- **Anchor:** a 6th-order Butterworth run forward and backward (like `filtfilt`). It measures −6 dB at
  3.5 kHz.
- **Stream Deck:** unchanged from MATLAB, MIDI channel 1.
  - In: dial CC20, buttons CC21–25, submit CC26.
  - Feedback: latch CC51–55, track/attribute CC56, score CC58.
  - Setup → *Export Stream Deck label files* regenerates the translation XMLs.
- **Touch:**
  - Version buttons switch on touch-down, not on release.
  - The faders follow the finger with no easing, and update only when the whole-number score changes.
  - Touching a fader also switches to that version.
  - Keys 1–5 and Return work for desk testing.
- **Results** (default `~/Documents/ListeningTest`):
  - `subject_NNN_results_<time>.csv` uses the MATLAB columns, so `analyzeResults.m` reads it.
  - `subject_NNN_order_<time>.csv` records which condition was behind each button.
  - An `…_inprogress_….csv` is saved after every Submit.
- **Changing the experiment:** Setup → *Write experiment.json to audio folder*. Edit tracks, attributes,
  conditions, CCs and the channel there, then *Reload*.
