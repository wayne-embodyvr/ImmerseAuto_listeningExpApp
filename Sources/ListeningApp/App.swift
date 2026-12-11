import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@main
struct ListeningApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var exp = Experiment()

    var body: some Scene {
        Window("Listening Test", id: "main") {
            RootView()
                .environmentObject(exp)
                .frame(minWidth: 1280, minHeight: 760)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1600, height: 960)
    }
}

struct RootView: View {
    @EnvironmentObject private var exp: Experiment
    @AppStorage("nightMode") private var night = true
    @State private var setup = false

    var body: some View {
        let pal = night ? Palette.dark : Palette.day
        VStack(spacing: 0) {
            TopBar(night: $night, setup: $setup)
            Group {
                switch exp.stage {
                case .welcome: WelcomeView()
                case .running: TestView()
                case .done: DoneView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(pal.bg)
        .ignoresSafeArea(.container, edges: .top)
        .environment(\.palette, pal)
        .preferredColorScheme(night ? .dark : .light)
        .sheet(isPresented: $setup) {
            SetupView(midi: exp.midi).environmentObject(exp).environment(\.palette, pal)
        }
        .background {
            // ⌘, opens Setup; Return submits.
            Button("") { setup = true }.keyboardShortcut(",").opacity(0).frame(width: 0, height: 0)
        }
    }
}
