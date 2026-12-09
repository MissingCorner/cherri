import SwiftUI
import UniformTypeIdentifiers

/// Call Insight tab: pre-load documents and context, then follow the
/// meeting live. Three sub-tabs: Insights and Questions are message boxes —
/// each new insight, recommendation, question put to you (with suggested
/// answers) or question worth asking arrives as its own typed bubble and is
/// crossed out once it no longer holds; Meeting so far is the running
/// summary.
struct CallInsightView: View {
    @EnvironmentObject var state: AppState
    @ObservedObject var store: InsightStore
    /// The same transcript the Live tab captions draw from. Held, not
    /// observed, so streaming tokens only re-render the transcript panel.
    let transcript: CaptionStore
    @State private var showImporter = false
    @AppStorage("insightShowTranscript") private var showTranscript = true
    @AppStorage("insightSubTab") private var subTab = "insights"
    /// How many asked questions the user has already seen on the Questions
    /// tab — the rest are announced on the tab label.
    @State private var seenAsked = 0

    private var unseenAsked: Int {
        subTab == "questions" ? 0 : max(0, store.asked.count - seenAsked)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if state.isViewing {
                // The host's board: nothing to prepare or switch on here.
                viewingHeader
            } else {
                controls
                preparation
            }
            Divider()
            HStack(alignment: .top, spacing: 14) {
                if showTranscript {
                    InsightTranscriptPanel(
                        store: transcript,
                        listening: state.viewed?.isRunning ?? (state.isRunning
                            && (state.insightEnabled || state.captionsEnabled || state.transcribeOnly)),
                        selfLabel: state.shownSelfLabel)
                        .frame(width: 250)
                        .transition(.move(edge: .leading).combined(with: .opacity))
                    Divider()
                }
                VStack(alignment: .leading, spacing: 12) {
                    Picker("", selection: $subTab) {
                        Text("Insights").tag("insights")
                        Text(unseenAsked > 0 ? "Questions · \(unseenAsked) new" : "Questions")
                            .tag("questions")
                        Text("Meeting so far").tag("summary")
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: 440)
                    switch subTab {
                    case "questions": questionsTab
                    case "summary": summaryTab
                    default: insightsTab
                    }
                }
            }
            .animation(.easeOut(duration: 0.2), value: showTranscript)
            .onAppear { if subTab == "questions" { seenAsked = store.asked.count } }
            .onChange(of: subTab) { _, tab in
                if tab == "questions" { seenAsked = store.asked.count }
            }
            .onChange(of: store.asked.count) { _, count in
                // A new session starts the count over.
                if subTab == "questions" || count < seenAsked { seenAsked = subTab == "questions" ? count : 0 }
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 8)
        .fileImporter(
            isPresented: $showImporter,
            allowedContentTypes: [.pdf, .image, .plainText]
                + ["pptx", "docx"].compactMap { UTType(filenameExtension: $0) },
            allowsMultipleSelection: true
        ) { result in
            if case .success(let urls) = result {
                for url in urls {
                    state.attachInsightDocument(url: url)
                }
            }
        }
    }

    // MARK: Controls

    /// Whether insights are being produced — by the host while viewing.
    private var insightsOn: Bool { state.viewed?.insightEnabled ?? state.insightEnabled }
    private var sessionLive: Bool { state.viewed?.isRunning ?? state.isRunning }

    private var insightsOffText: String {
        state.isViewing
            ? "The host hasn't turned on Live insights for this meeting"
            : "Turn on Live insights, add your files, then Start the session"
    }

    /// Replaces the controls and preparation while viewing a shared meeting.
    private var viewingHeader: some View {
        HStack(spacing: 12) {
            Image(systemName: "eye.fill")
                .foregroundStyle(.blue)
            VStack(alignment: .leading, spacing: 1) {
                Text("Viewing \(state.viewed?.hostName ?? "a shared meeting")")
                    .font(.system(.body, design: .rounded).weight(.medium))
                if let meta = state.viewed {
                    Text([meta.projectName, meta.meetingTitle].filter { !$0.isEmpty }.joined(separator: " › "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Button {
                showTranscript.toggle()
            } label: {
                Label("Transcript", systemImage: showTranscript ? "text.bubble.fill" : "text.bubble")
            }
            .buttonStyle(.glass)
            .tint(showTranscript ? .blue : nil)
            ListenButton(share: state.share, compact: true)
            Spacer()
            ViewingStatus(share: state.share)
        }
    }

    private var controls: some View {
        HStack(spacing: 12) {
            Toggle(isOn: $state.insightEnabled) {
                Text("Live insights")
                    .font(.system(.body, design: .rounded).weight(.medium))
            }
            .toggleStyle(.switch)

            Button {
                showImporter = true
            } label: {
                Label("Add files", systemImage: "paperclip")
            }
            .buttonStyle(.glass)

            Button {
                showTranscript.toggle()
            } label: {
                Label("Transcript", systemImage: showTranscript ? "text.bubble.fill" : "text.bubble")
            }
            .buttonStyle(.glass)
            .tint(showTranscript ? .blue : nil)
            .help(showTranscript ? "Hide the transcript panel" : "Show the transcript panel")

            Spacer()

            InsightAudioActivity(levels: state.levels)

            if !store.status.isEmpty {
                Text(store.status)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .lineLimit(1)
                    .help(store.status)
            } else if store.thinking {
                HStack(spacing: 5) {
                    ProgressView().controlSize(.mini)
                    Text("Thinking…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else if state.insightEnabled && state.isRunning {
                HStack(spacing: 5) {
                    Circle().fill(Color.purple).frame(width: 7, height: 7)
                    Text("Watching the conversation")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else if state.insightEnabled {
                Text("Waiting for Start — works with or without translation")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Preparation (docs + context)

    private var preparation: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !store.docs.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(store.docs) { doc in
                            HStack(spacing: 5) {
                                if doc.isMemorizing {
                                    ProgressView()
                                        .controlSize(.mini)
                                } else {
                                    Image(systemName: doc.digest != nil ? "brain.fill" : "doc.text")
                                        .font(.caption)
                                        .foregroundStyle(doc.digest != nil ? Color.purple : Color.secondary)
                                }
                                Text(doc.name)
                                    .font(.caption)
                                    .lineLimit(1)
                                Button {
                                    state.removeInsightDocument(id: doc.id)
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.caption)
                                        .foregroundStyle(.tertiary)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .glassEffect(.regular, in: Capsule())
                        }
                    }
                }
            }

            // The active meeting's own context, editable right here; the
            // project context and the agenda live in the Projects tab.
            if let project = state.projects.selectedProject,
               let meeting = state.projects.selectedMeeting {
                Text("\(project.name) › \(meeting.title)")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                ContextEditor(text: Binding(
                    get: { state.projects.selectedMeeting?.context ?? "" },
                    set: { value in
                        state.projects.updateMeeting(meeting.id, in: project.id) { $0.context = value }
                    }))
                    .frame(height: 64)
                    .overlay(alignment: .topLeading) {
                        if meeting.context.isEmpty {
                            Text("Meeting context: what this meeting is about, your goals, who's there, what you want out of it…")
                                .font(.callout)
                                .foregroundStyle(.tertiary)
                                .padding(.top, 9)
                                .padding(.leading, 13)
                                .allowsHitTesting(false)
                        }
                    }
            } else {
                Label("Select or create a meeting at the top left — insights use its agenda and context, plus the project's.",
                      systemImage: "folder.badge.plus")
                    .font(.callout)
                    .foregroundStyle(.orange)
            }
            Text("Files are read locally (PDF, PowerPoint, Word, image OCR), then memorized by the light model into a compact brief the moment you add them — the brain icon means ready. The light model reads every new line: it keeps the summary current, spots questions put to you, and calls in the deeper model only for suggested answers or when the discussion needs real analysis. The project's context and this meeting's agenda and context are sent with every deeper-model request. Changes apply on the next Start.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
    }

    // MARK: Streams — Insights and Questions are message boxes

    /// One message in a stream.
    private enum Bubble: Identifiable {
        case item(InsightStore.Item, InsightEngine.Kind)
        case asked(InsightStore.Asked)

        /// Session-unique and increasing, so it doubles as the sort order.
        var id: Int {
            switch self {
            case .item(let item, _): return item.id
            case .asked(let asked): return asked.id
            }
        }
    }

    /// Key insights and recommendations, oldest first.
    private var insightBubbles: [Bubble] {
        (store.insights.map { Bubble.item($0, .insight) }
            + store.recommendations.map { Bubble.item($0, .recommendation) })
            .sorted { $0.id < $1.id }
    }

    /// Questions put to you (with answers) and questions worth asking.
    private var questionBubbles: [Bubble] {
        (store.asked.map { Bubble.asked($0) }
            + store.questions.map { Bubble.item($0, .question) })
            .sorted { $0.id < $1.id }
    }

    private var insightsTab: some View {
        stream(insightBubbles,
               emptySymbol: "lightbulb.max",
               emptyText: "Key insights and recommendations drop in here, one message at a time, as the conversation develops")
    }

    private var questionsTab: some View {
        stream(questionBubbles,
               emptySymbol: "questionmark.bubble",
               emptyText: "Questions put to you show up here with suggested answers, along with questions worth asking")
    }

    /// A chat-style stream: new messages are added at the bottom and the
    /// view follows them. Nothing is removed — a message that no longer
    /// holds stays, crossed out.
    @ViewBuilder
    private func stream(_ bubbles: [Bubble], emptySymbol: String, emptyText: String) -> some View {
        let thinking = store.thinking && sessionLive
        if bubbles.isEmpty && !thinking {
            VStack {
                emptyState(
                    symbol: emptySymbol,
                    text: insightsOn ? emptyText : insightsOffText)
                Spacer()
            }
        } else {
            // Changes whenever something lands in the stream, including
            // answers arriving inside an existing question bubble.
            let version = bubbles.reduce(bubbles.count) { total, bubble in
                if case .asked(let asked) = bubble { return total + asked.suggestions.count }
                return total
            }
            let latestAsked = store.asked.first(where: { !$0.stale })?.id
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(bubbles) { bubble in
                            bubbleRow(bubble, latestAsked: latestAsked)
                                .transition(.opacity.combined(with: .move(edge: .bottom)))
                        }
                        if thinking {
                            thinkingBubble
                                .transition(.opacity)
                        }
                        Color.clear
                            .frame(height: 6)
                            .id("stream-end")
                    }
                    .animation(.easeOut(duration: 0.25), value: version)
                    .animation(.easeOut(duration: 0.2), value: thinking)
                }
                .onAppear { proxy.scrollTo("stream-end", anchor: .bottom) }
                .onChange(of: version) { _, _ in
                    withAnimation(.easeOut(duration: 0.25)) {
                        proxy.scrollTo("stream-end", anchor: .bottom)
                    }
                }
                .onChange(of: thinking) { _, _ in
                    proxy.scrollTo("stream-end", anchor: .bottom)
                }
            }
        }
    }

    private func bubbleRow(_ bubble: Bubble, latestAsked: Int?) -> some View {
        HStack(spacing: 0) {
            switch bubble {
            case .item(let item, let kind):
                itemBubble(item, kind: kind)
            case .asked(let asked):
                askedBubble(asked, isLatest: asked.id == latestAsked)
            }
            Spacer(minLength: 48)
        }
    }

    private func style(for kind: InsightEngine.Kind) -> (title: String, symbol: String, color: Color) {
        switch kind {
        case .insight: return ("Insight", "lightbulb.fill", .purple)
        case .recommendation: return ("Recommendation", "arrow.right.circle.fill", .teal)
        case .question: return ("Ask this", "questionmark.circle.fill", .indigo)
        }
    }

    /// Message-bubble outline: tail corner at the bottom left.
    private var bubbleShape: UnevenRoundedRectangle {
        UnevenRoundedRectangle(
            topLeadingRadius: 16, bottomLeadingRadius: 5,
            bottomTrailingRadius: 16, topTrailingRadius: 16)
    }

    private func bubbleHeader(_ title: String, symbol: String, color: Color, date: Date) -> some View {
        HStack(spacing: 5) {
            Image(systemName: symbol)
                .foregroundStyle(color)
            Text(title)
                .foregroundStyle(color)
                .textCase(.uppercase)
            Text(date, style: .time)
                .foregroundStyle(.tertiary)
                .fontWeight(.regular)
                .padding(.leading, 4)
        }
        .font(.caption2.weight(.semibold))
    }

    /// An insight, a recommendation or a question worth asking.
    private func itemBubble(_ item: InsightStore.Item, kind: InsightEngine.Kind) -> some View {
        let look = style(for: kind)
        let color = item.stale ? Color.secondary : look.color
        return VStack(alignment: .leading, spacing: 5) {
            bubbleHeader(item.stale ? "\(look.title) · no longer holds" : look.title,
                         symbol: look.symbol, color: color, date: item.date)
            Text(item.text)
                .font(.system(.body, design: .rounded))
                .lineSpacing(2)
                .strikethrough(item.stale)
                .foregroundStyle(item.stale ? .secondary : .primary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 10)
        .frame(maxWidth: 560, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(color.opacity(0.11), in: bubbleShape)
        .overlay(bubbleShape.strokeBorder(color.opacity(0.22), lineWidth: 1))
        .opacity(item.stale ? 0.6 : 1)
    }

    /// A question put to you and what you could say back. Orange so it
    /// stands apart; crossed out once dealt with.
    private func askedBubble(_ asked: InsightStore.Asked, isLatest: Bool) -> some View {
        let color = asked.stale ? Color.secondary : Color.orange
        return VStack(alignment: .leading, spacing: 8) {
            bubbleHeader(state.isViewing
                             ? (asked.stale ? "Asked of the host · dealt with" : "Asked of the host")
                             : (asked.stale ? "Asked of you · dealt with" : "Asked of you"),
                         symbol: "bubble.left.and.text.bubble.right.fill",
                         color: color, date: asked.date)
            Text(asked.question)
                .font(.system(.body, design: .rounded).weight(.medium))
                .strikethrough(asked.stale)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if asked.pending {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("Writing suggested answers…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            ForEach(Array(asked.suggestions.enumerated()), id: \.offset) { _, line in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Circle()
                        .fill(color)
                        .frame(width: 7, height: 7)
                        .offset(y: -3)
                    Text(line)
                        .font(.system(isLatest ? .title3 : .body, design: .rounded))
                        .lineSpacing(3)
                        .strikethrough(asked.stale)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: 620, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(color.opacity(isLatest ? 0.18 : 0.09), in: bubbleShape)
        .overlay(bubbleShape.strokeBorder(color.opacity(isLatest ? 0.55 : 0.22), lineWidth: 1))
        .opacity(asked.stale ? 0.6 : 1)
    }

    /// Shown at the end of the stream while the deeper model is working.
    private var thinkingBubble: some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.mini)
            Text("Thinking…")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.secondary.opacity(0.1), in: bubbleShape)
    }

    // MARK: Meeting so far tab — the running summary

    private var summaryLines: [String] {
        store.summary.split(separator: "\n")
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " -•\t")) }
            .filter { !$0.isEmpty }
    }

    private var summaryTab: some View {
        ScrollView {
            if summaryLines.isEmpty {
                emptyState(
                    symbol: "text.alignleft",
                    text: insightsOn
                        ? "A running summary of the meeting is kept here, rewritten as the conversation moves on"
                        : insightsOffText)
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(summaryLines.enumerated()), id: \.offset) { _, line in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Circle()
                                .fill(Color.secondary.opacity(0.5))
                                .frame(width: 6, height: 6)
                                .offset(y: -2)
                            Text(line)
                                .font(.system(.body, design: .rounded))
                                .lineSpacing(2)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 16))
                .padding(.bottom, 16)
            }
        }
    }

    private func emptyState(symbol: String, text: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 34))
                .foregroundStyle(.tertiary)
            Text(text)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 60)
    }
}


/// The shared live transcript, compact: both speakers in one chronological
/// stream (blue = them, green = you), in-flight lines dimmed until final.
/// Translated directions show the interpreter's text; untranslated ones the
/// original speech.
private struct InsightTranscriptPanel: View {
    @ObservedObject var store: CaptionStore
    let listening: Bool
    /// "You" — or "Host" when the transcript is someone else's.
    let selfLabel: String

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                Text("Transcript")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)
                Spacer()
                Circle().fill(Color.blue).frame(width: 5, height: 5)
                Text("Them")
                Circle().fill(Color.green).frame(width: 5, height: 5)
                    .padding(.leading, 4)
                Text(selfLabel)
            }
            .font(.caption2)
            .foregroundStyle(.tertiary)
            .padding(.bottom, 6)
            if store.captions.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "waveform.and.mic")
                        .foregroundStyle(.quaternary)
                    Text(listening
                         ? "Listening — nothing transcribed yet"
                         : "The live transcript appears here while running")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 40)
                Spacer()
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 7) {
                            ForEach(store.captions) { line in
                                HStack(alignment: .firstTextBaseline, spacing: 6) {
                                    Circle()
                                        .fill(line.speaker == .them ? Color.blue : Color.green)
                                        .frame(width: 5, height: 5)
                                    Text(line.text)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .opacity(line.isFinal ? 1.0 : 0.65)
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .id(line.id)
                            }
                        }
                        .padding(.bottom, 8)
                    }
                    .onAppear {
                        if let last = store.captions.last {
                            proxy.scrollTo(last.id, anchor: .bottom)
                        }
                    }
                    .onChange(of: store.captions.last?.text) { _, _ in
                        if let last = store.captions.last {
                            proxy.scrollTo(last.id, anchor: .bottom)
                        }
                    }
                }
            }
        }
    }
}

/// Compact live audio meters for the insight tab: green dot while that
/// source is actually streaming to the APIs, bar shows level.
private struct InsightAudioActivity: View {
    @ObservedObject var levels: LevelStore

    var body: some View {
        HStack(spacing: 14) {
            meter("Mic", db: levels.micDb, active: levels.micStreaming)
            meter("Meeting", db: levels.meetingDb, active: levels.meetingStreaming)
        }
    }

    private func meter(_ label: String, db: Float, active: Bool) -> some View {
        let fraction = CGFloat(min(max((db + 60) / 60, 0), 1))
        return HStack(spacing: 5) {
            Circle()
                .fill(active ? Color.green : Color.secondary.opacity(0.3))
                .frame(width: 6, height: 6)
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.2))
                Capsule()
                    .fill(active ? Color.green : Color.secondary.opacity(0.5))
                    .frame(width: max(40 * fraction, 2))
            }
            .frame(width: 40, height: 4)
        }
    }
}
