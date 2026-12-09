import SwiftUI

@main
struct CherriApp: App {
    @StateObject private var state = AppState()

    var body: some Scene {
        // A unique Window (not WindowGroup): "Open Cherri" focuses the one
        // existing window instead of spawning another.
        Window("Cherri", id: "main") {
            ContentView()
                .environmentObject(state)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        .commands {
            CommandMenu("Subtitles") {
                Toggle("Screen Overlay", isOn: $state.overlayEnabled)
                Divider()
                Button("Larger Text") {
                    SubtitleOverlayStyle.adjustFontSize(by: SubtitleOverlayStyle.fontSizeStep)
                }
                .keyboardShortcut("+", modifiers: [.command])
                Button("Smaller Text") {
                    SubtitleOverlayStyle.adjustFontSize(by: -SubtitleOverlayStyle.fontSizeStep)
                }
                .keyboardShortcut("-", modifiers: [.command])
            }
        }

        // Menu bar presence: filled icon while interpreting, outline when idle.
        MenuBarExtra {
            StatusBarMenu()
                .environmentObject(state)
        } label: {
            Image(systemName: state.isRunning ? "waveform.circle.fill" : "waveform.circle")
                .accessibilityLabel(state.isRunning ? "Cherri — interpreting" : "Cherri — idle")
        }
    }
}

private struct StatusBarMenu: View {
    @EnvironmentObject var state: AppState
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Group {
            Text(statusLine)

            Divider()

            Button(state.isRunning
                   ? (state.transcribeOnly ? "Stop Transcribing" : "Stop Interpreting")
                   : (state.transcribeOnly ? "Start Transcribing" : "Start Interpreting")) {
                state.toggle()
            }
            .disabled(state.isStarting || state.isViewing)

            if state.isViewing {
                if state.viewed?.audio == true {
                    Button(state.share.listens ? "Mute Host Audio" : "Listen to Host Audio") {
                        state.share.setListens(!state.share.listens)
                    }
                }
                Button("Leave Shared Meeting") { state.share.leave() }
            }
            if state.share.role == .hosting {
                Button("Stop Sharing Meeting (\(state.share.viewers.count) watching)") {
                    state.share.stopHosting()
                }
            }

            if state.isRunning {
                Button(state.micMuted ? "Unmute Mic" : "Mute Mic") {
                    state.micMuted.toggle()
                }
            }
            Button(state.translateMeeting ? "Stop Translating Meeting" : "Translate Meeting") {
                state.translateMeeting.toggle()
            }
            .disabled(state.transcribeOnly)
            Button(state.translateMine ? "Stop Translating My Voice" : "Translate My Voice") {
                state.translateMine.toggle()
            }
            .disabled(state.transcribeOnly)
            Button(state.transcribeOnly ? "Turn Dubbing Back On" : "Transcription Only (No Dubbing)") {
                state.transcribeOnly.toggle()
            }

            Button(state.overlayEnabled ? "Hide Subtitle Overlay" : "Show Subtitle Overlay") {
                state.overlayEnabled.toggle()
            }

            Divider()

            Button("Open Cherri") {
                openWindow(id: "main")
                NSApp.activate(ignoringOtherApps: true)
            }

            Button("Quit Cherri") {
                state.stop()
                NSApp.terminate(nil)
            }
        }
    }

    private var statusLine: String {
        if state.isStarting { return "Starting…" }
        if let viewed = state.viewed { return "Viewing \(viewed.hostName)'s meeting" }
        if state.isRunning {
            let pair = "\(AppState.languageName(for: state.meetingLanguageCode)) ↔ \(AppState.languageName(for: state.userLanguageCode))"
            if state.transcribeOnly {
                return state.micMuted ? "Transcribing only · mic muted" : "Transcribing only — no dubbing"
            }
            var line = "Interpreting · \(pair)"
            if state.micMuted { line += " · mic muted" }
            if !state.translateMeeting { line += " · meeting untranslated" }
            return line
        }
        return "Cherri — ready"
    }
}
