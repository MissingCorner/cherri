import SwiftUI
import UniformTypeIdentifiers

/// Call Insight tab: pre-load documents and context, then follow the
/// meeting live — suggested answers when a question is put to you, plus a
/// running summary and a board of key insights, recommendations and
/// questions to ask.
struct CallInsightView: View {
    @EnvironmentObject var state: AppState
    @ObservedObject var store: InsightStore
    /// The same transcript the Live tab captions draw from. Held, not
    /// observed, so streaming tokens only re-render the transcript panel.
    let transcript: CaptionStore
    @State private var showImporter = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            controls
            preparation
            Divider()
            HStack(alignment: .top, spacing: 14) {
                InsightTranscriptPanel(
                    store: transcript,
                    listening: state.isRunning
                        && (state.insightEnabled || state.captionsEnabled || state.transcribeOnly))
                    .frame(width: 250)
                Divider()
                insightFeed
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

            TextEditor(text: $state.insightContext)
                .font(.callout)
                .frame(height: 64)
                .scrollContentBackground(.hidden)
                .padding(8)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 12))
                .overlay(alignment: .topLeading) {
                    if state.insightContext.isEmpty {
                        Text("Pre-context: what this meeting is about, your goals, who's there, what you want out of it…")
                            .font(.callout)
                            .foregroundStyle(.tertiary)
                            .padding(.top, 9)
                            .padding(.leading, 13)
                            .allowsHitTesting(false)
                    }
                }
            Text("Files are read locally (PDF, PowerPoint, Word, image OCR), then memorized by the light model into a compact brief the moment you add them — the brain icon means ready. The light model reads every new line: it keeps the summary current, spots questions put to you, and calls in the deeper model only for suggested answers or when the discussion needs real analysis. Changes apply on the next Start.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
    }

    // MARK: Insight feed
    //
    // Top to bottom by urgency: answers to a question just put to you
    // (orange), the running summary, then the living board — key insights
    // (purple), recommendations (teal), questions to ask (indigo).

    private var insightFeed: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                ForEach(store.answers) { answer in
                    answerCard(answer, isLatest: answer.id == store.answers.first?.id)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
                if !store.summary.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        sectionHeader("Meeting so far", symbol: "text.alignleft", color: .secondary)
                        ForEach(Array(store.summary.split(separator: "\n").enumerated()), id: \.offset) { _, line in
                            Text(line.trimmingCharacters(in: CharacterSet(charactersIn: " -•\t")))
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 12))
                }
                boardSection("Key insights", symbol: "lightbulb.fill",
                             color: .purple, items: store.insights)
                boardSection("Recommendations", symbol: "arrow.right.circle.fill",
                             color: .teal, items: store.recommendations)
                boardSection("Questions to ask", symbol: "questionmark.circle.fill",
                             color: .indigo, items: store.questions)
                if !store.hasOutput {
                    VStack(spacing: 10) {
                        Image(systemName: "lightbulb.max")
                            .font(.system(size: 34))
                            .foregroundStyle(.tertiary)
                        Text(state.insightEnabled
                             ? "Summary, insights and suggested answers appear here as the conversation develops"
                             : "Turn on Live insights, add your files, then Start the session")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 60)
                }
            }
            .animation(.easeOut(duration: 0.3), value: store.answers.first?.id)
            .padding(.bottom, 16)
        }
    }

    private func sectionHeader(_ title: String, symbol: String, color: Color) -> some View {
        HStack(spacing: 5) {
            Image(systemName: symbol)
                .foregroundStyle(color)
            Text(title)
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
        }
        .font(.caption2.weight(.semibold))
    }

    /// A question was put to you: what you could say back. Orange so it
    /// can't be mistaken for the slower-moving board below.
    private func answerCard(_ answer: InsightStore.Answer, isLatest: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 5) {
                sectionHeader("Suggested answers", symbol: "bubble.left.and.text.bubble.right.fill", color: .orange)
                Spacer()
                Text(answer.date, style: .time)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            Text(answer.question)
                .font(.callout.italic())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            ForEach(Array(answer.suggestions.enumerated()), id: \.offset) { _, line in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Circle()
                        .fill(Color.orange)
                        .frame(width: 7, height: 7)
                        .offset(y: -3)
                    Text(line)
                        .font(.system(isLatest ? .title3 : .body, design: .rounded))
                        .lineSpacing(3)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(isLatest ? 0.16 : 0.07), in: RoundedRectangle(cornerRadius: 16))
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .strokeBorder(Color.orange.opacity(isLatest ? 0.55 : 0.2), lineWidth: 1))
        .opacity(isLatest ? 1 : 0.75)
    }

    @ViewBuilder
    private func boardSection(_ title: String, symbol: String, color: Color, items: [String]) -> some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                sectionHeader(title, symbol: symbol, color: color)
                ForEach(Array(items.enumerated()), id: \.offset) { _, line in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Circle()
                            .fill(color.opacity(0.8))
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
            .background(color.opacity(0.08), in: RoundedRectangle(cornerRadius: 16))
        }
    }
}


/// The shared live transcript, compact: both speakers in one chronological
/// stream (blue = them, green = you), in-flight lines dimmed until final.
/// Translated directions show the interpreter's text; untranslated ones the
/// original speech.
private struct InsightTranscriptPanel: View {
    @ObservedObject var store: CaptionStore
    let listening: Bool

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
                Text("You")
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
