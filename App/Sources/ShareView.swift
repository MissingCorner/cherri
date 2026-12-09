import SwiftUI

/// Sharing UI: the top-bar button and its panel (share this meeting, or
/// join someone else's), and what a viewer sees in place of the local
/// controls while following a host.

// MARK: - Top-bar button

struct ShareButton: View {
    @EnvironmentObject var state: AppState
    @ObservedObject var share: MeetingShare
    @State private var showPanel = false

    var body: some View {
        Button {
            showPanel.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(.system(size: 14, weight: .semibold))
                    .frame(height: 24)
                if share.role == .hosting {
                    Text("\(share.viewers.count)")
                        .font(.system(.callout, design: .rounded).weight(.semibold))
                        .monospacedDigit()
                }
            }
            .frame(minWidth: 24)
        }
        .buttonStyle(.glass)
        .tint(tint)
        .help(help)
        .popover(isPresented: $showPanel, arrowEdge: .bottom) {
            SharePanel(share: share)
                .environmentObject(state)
        }
    }

    private var symbol: String {
        switch share.role {
        case .hosting: return "person.2.wave.2.fill"
        case .viewing: return "eye.fill"
        case .off: return "person.2"
        }
    }

    private var tint: Color? {
        switch share.role {
        case .hosting: return .green
        case .viewing: return .blue
        case .off: return nil
        }
    }

    private var help: String {
        switch share.role {
        case .hosting: return "Sharing this meeting — \(share.viewers.count) watching"
        case .viewing: return "Viewing a shared meeting"
        case .off: return "Share this meeting, or join someone else's"
        }
    }
}

// MARK: - Panel

struct SharePanel: View {
    @EnvironmentObject var state: AppState
    @ObservedObject var share: MeetingShare
    @State private var invite = ""
    @State private var relayDraft = ""
    @State private var pickedHost: String?
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            switch share.role {
            case .hosting: hosting
            case .viewing: viewing
            case .off: idle
            }
        }
        .padding(18)
        .frame(width: 360)
        .onAppear {
            relayDraft = share.relayAddress
            if share.role == .off { share.startBrowsing() }
        }
        .onDisappear { share.stopBrowsing() }
        .onChange(of: share.role) { _, role in
            if role == .off { share.startBrowsing() } else { share.stopBrowsing() }
        }
        .onChange(of: share.relayAddress) { _, address in relayDraft = address }
    }

    private func heading(_ text: String) -> some View {
        Text(text)
            .font(.system(.headline, design: .rounded))
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Not sharing, not viewing

    private var idle: some View {
        Group {
            VStack(alignment: .leading, spacing: 8) {
                heading("Share this meeting")
                note("Others running Cherri follow your transcript and Call Insight live, and can listen in. They only watch and listen: your files and keys stay on this Mac.")
                Button {
                    state.startSharing()
                } label: {
                    Label("Start sharing", systemImage: "person.2.wave.2.fill")
                }
                .buttonStyle(.glassProminent)
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                heading("Join a meeting")
                TextField("Join code (ABCD-EFGH) or invite link", text: $invite)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(join)
                joinRoute
                nearbyHosts
                HStack(spacing: 10) {
                    Button(action: join) {
                        Text(selectedHost.map { "Join \($0.name)" } ?? "Join")
                            .lineLimit(1)
                    }
                    .buttonStyle(.glassProminent)
                    .disabled(invite.trimmingCharacters(in: .whitespaces).isEmpty || isConnecting
                              || state.isRunning || state.isStarting)
                    if isConnecting {
                        ProgressView().controlSize(.small)
                        Button("Cancel") { share.leave() }
                            .buttonStyle(.link)
                    }
                }
                joinStatus
            }

            Divider()
            relaySettings
        }
    }

    private var selectedHost: MeetingShare.DiscoveredHost? {
        share.discovered.first { $0.name == pickedHost }
    }

    /// Where a join will go for what's typed: a bare code is filled in
    /// with the relay, so it's shown before joining.
    @ViewBuilder
    private var joinRoute: some View {
        let typed = invite.trimmingCharacters(in: .whitespacesAndNewlines)
        if !typed.isEmpty, selectedHost == nil {
            let parsed = MeetingShare.parseInvite(typed)
            if parsed.code.isEmpty {
                Label("Add the host's join code to this address.", systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else if let relay = share.joinRelay(for: typed) {
                Label {
                    Text("\(MeetingShare.display(parsed.code)) via \(relay.absoluteString)")
                        .lineLimit(1)
                        .truncationMode(.middle)
                } icon: {
                    Image(systemName: "globe")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .help(parsed.relay == nil ? "The relay is filled in from the setting below." : "The relay comes from the invite.")
            }
        }
    }

    private var isConnecting: Bool {
        if case .connecting = share.link { return true }
        return false
    }

    private func join() {
        state.joinShared(nearby: selectedHost, invite: invite)
    }

    /// Hosts on this network. Picking one connects straight to it; with
    /// none picked the invite's relay is used.
    @ViewBuilder
    private var nearbyHosts: some View {
        if share.discovered.isEmpty {
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("Looking for Cherris sharing nearby…")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        } else {
            VStack(alignment: .leading, spacing: 4) {
                Text("Nearby")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)
                ForEach(share.discovered) { host in
                    Button {
                        pickedHost = pickedHost == host.name ? nil : host.name
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: pickedHost == host.name ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(pickedHost == host.name ? Color.accentColor : Color.secondary)
                            Text(host.name)
                                .lineLimit(1)
                            Spacer()
                            Image(systemName: "wifi")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    @ViewBuilder
    private var joinStatus: some View {
        switch share.link {
        case .connecting(let name):
            note("Connecting to \(name)…")
        case .ended(let reason):
            Text(reason)
                .font(.caption)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        default:
            if state.isRunning || state.isStarting {
                note("Stop your own session to join someone else's meeting.")
            } else {
                note("Type the host's join code (or paste its invite) to join from anywhere — the relay below is filled in for you. On the same network you can also pick the host under Nearby.")
            }
        }
    }

    // MARK: Hosting

    private var hosting: some View {
        Group {
            HStack(alignment: .firstTextBaseline) {
                heading("Sharing this meeting")
                Spacer()
                Button("Stop sharing") { share.stopHosting() }
                    .buttonStyle(.glass)
                    .tint(.red)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Join code")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)
                Text(MeetingShare.display(share.code))
                    .font(.system(size: 30, weight: .semibold, design: .monospaced))
                    .textSelection(.enabled)
                HStack(spacing: 8) {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(share.invite, forType: .string)
                        copied = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { copied = false }
                    } label: {
                        Label(copied ? "Copied" : "Copy invite",
                              systemImage: copied ? "checkmark" : "doc.on.doc")
                    }
                    .buttonStyle(.glass)
                    Button("New code") { share.regenerateCode() }
                        .buttonStyle(.glass)
                        .help("Replace the join code. Everyone watching is disconnected and needs the new one.")
                }
                note("Anyone with the invite can follow this meeting until you stop sharing or change the code.")
            }

            Toggle(isOn: Binding(get: { share.sharesAudio }, set: { share.setSharesAudio($0) })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Share audio")
                    note("Viewers hear what you hear — the meeting and its translation — and your voice. Muting your mic mutes it for them too.")
                }
            }
            .toggleStyle(.switch)

            VStack(alignment: .leading, spacing: 6) {
                reach(symbol: "wifi", color: .green,
                      text: "Nearby — Cherris on this network see “\(share.localName)” and join with the code.")
                relayReach
                if let error = share.hostError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Text(share.viewers.isEmpty ? "Nobody watching yet" : "Watching · \(share.viewers.count)")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)
                ForEach(share.viewers) { viewer in
                    HStack(spacing: 8) {
                        Image(systemName: "eye")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(viewer.name)
                            .lineLimit(1)
                        Spacer()
                        Image(systemName: viewer.viaRelay ? "globe" : "wifi")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .help(viewer.viaRelay ? "Through the relay" : "Direct, on this network")
                    }
                }
            }

            Divider()
            relaySettings
        }
    }

    private func reach(symbol: String, color: Color, text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol)
                .font(.caption)
                .foregroundStyle(color)
                .frame(width: 16)
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var relayReach: some View {
        switch share.relayStatus {
        case .online:
            reach(symbol: "globe", color: .green,
                  text: "Anywhere — the invite works from any network, through your relay.")
        case .connecting:
            reach(symbol: "globe", color: .secondary, text: "Anywhere — connecting to the relay…")
        case .offline(let reason):
            reach(symbol: "exclamationmark.triangle.fill", color: .orange,
                  text: "Anywhere — can't reach the relay, retrying. \(reason)")
        case .notSetUp:
            reach(symbol: "globe", color: .secondary,
                  text: "Anywhere — not set up. Add a relay below to share across the internet.")
        }
    }

    // MARK: Viewing

    private var viewing: some View {
        Group {
            heading("Viewing \(share.remoteMeta?.hostName ?? "a shared meeting")")
            if let meta = share.remoteMeta {
                note([meta.projectName, meta.meetingTitle].filter { !$0.isEmpty }.joined(separator: " › "))
            }
            if case .reconnecting = share.link {
                Label("Connection lost — reconnecting…", systemImage: "arrow.triangle.2.circlepath")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            note("The Live captions, subtitle overlay and Call Insight tab mirror the host. Nothing from this Mac is sent to the meeting.")
            HStack(spacing: 10) {
                ListenButton(share: share)
                Button("Leave meeting") { share.leave() }
                    .buttonStyle(.glass)
                    .tint(.red)
            }
        }
    }

    // MARK: Relay address

    private var relaySettings: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Relay — for sharing across the internet")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            HStack(spacing: 8) {
                TextField("wss://your-relay.example.workers.dev", text: $relayDraft)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { share.setRelay(relayDraft) }
                if relayDraft.trimmingCharacters(in: .whitespaces) != share.relayAddress {
                    Button("Save") { share.setRelay(relayDraft) }
                }
            }
            if !relayDraft.trimmingCharacters(in: .whitespaces).isEmpty,
               MeetingShare.relayBase(from: relayDraft) == nil {
                Text("That doesn't look like a relay address.")
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else {
                note("Your own small server that passes the meeting between Cherris on different networks (see relay/ in the project). It only ever sees encrypted data. Viewers get its address from the invite.")
            }
        }
    }
}

// MARK: - Live tab while viewing

/// Stands in for the start orb and translate switches: a viewer has
/// nothing to start, only a meeting to follow or leave.
struct ViewingStage: View {
    @EnvironmentObject var state: AppState
    @ObservedObject var share: MeetingShare

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "eye.circle.fill")
                .font(.system(size: 76))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(.blue)
            Text("Viewing \(share.remoteMeta?.hostName ?? "a shared meeting")")
                .font(.system(.title2, design: .rounded).weight(.medium))
            if let meta = share.remoteMeta {
                Text([meta.projectName, meta.meetingTitle].filter { !$0.isEmpty }.joined(separator: " › "))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            ViewingStatus(share: share)
            HStack(spacing: 10) {
                ListenButton(share: share)
                Button("Leave meeting") { share.leave() }
                    .buttonStyle(.glass)
            }
            .padding(.top, 6)
            Text("The transcript below, the subtitle overlay and the Call Insight tab follow the host live.")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 24)
    }
}

/// One line on how the viewed meeting is doing.
struct ViewingStatus: View {
    @ObservedObject var share: MeetingShare

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
            Text(text)
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private var reconnecting: Bool {
        if case .reconnecting = share.link { return true }
        return false
    }

    private var color: Color {
        if reconnecting { return .orange }
        return share.remoteMeta?.isRunning == true ? .green : Color.secondary.opacity(0.5)
    }

    private var text: String {
        if reconnecting { return "Connection lost — reconnecting…" }
        guard let meta = share.remoteMeta, meta.isRunning else {
            return "Connected — waiting for the host to start"
        }
        return meta.transcribeOnly ? "Live — transcribing" : "Live — interpreting"
    }
}

/// A viewer's switch for the host's audio — or, when the host sends none,
/// a note saying so.
struct ListenButton: View {
    @ObservedObject var share: MeetingShare
    /// Icon only, for tight rows.
    var compact = false

    var body: some View {
        if share.remoteMeta?.audio == true {
            Button {
                share.setListens(!share.listens)
            } label: {
                if compact {
                    Image(systemName: symbol)
                } else {
                    Label(share.listens ? "Listening" : "Listen", systemImage: symbol)
                }
            }
            .buttonStyle(.glass)
            .tint(share.listens ? .blue : nil)
            .help(share.listens
                  ? "Playing the host's audio — what the host hears, and the host's voice. Click to mute."
                  : "Play the host's audio: what the host hears, and the host's voice.")
        } else if !compact {
            Label("Host isn't sharing audio", systemImage: "speaker.slash")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
    }

    private var symbol: String {
        share.listens ? "speaker.wave.2.fill" : "speaker.slash.fill"
    }
}
