import Combine
import CoreAudio
import Foundation
import SwiftUI
@preconcurrency import UserNotifications

@MainActor
final class AppState: ObservableObject {

    // MARK: Published state

    @Published var devices: [AudioDeviceInfo] = []
    @Published var selectedMicUID: String {
        didSet { UserDefaults.standard.set(selectedMicUID, forKey: "micUID") }
    }
    @Published var selectedOutputUID: String {
        didSet { UserDefaults.standard.set(selectedOutputUID, forKey: "outputUID") }
    }
    @Published var meetingLanguageCode: String {
        didSet { UserDefaults.standard.set(meetingLanguageCode, forKey: "meetingLangCode") }
    }
    @Published var userLanguageCode: String {
        didSet { UserDefaults.standard.set(userLanguageCode, forKey: "userLangCode") }
    }
    @Published var meetingContext: String {
        didSet { UserDefaults.standard.set(meetingContext, forKey: "meetingContext") }
    }
    @Published var useContextEngine: Bool {
        didSet { UserDefaults.standard.set(useContextEngine, forKey: "useContextEngine") }
    }
    @Published var contextModelChoice: String {
        didSet { UserDefaults.standard.set(contextModelChoice, forKey: "contextModelChoice") }
    }
    @Published var customContextModel: String {
        didSet { UserDefaults.standard.set(customContextModel, forKey: "customContextModel") }
    }
    @Published var voicePassthrough: Bool {
        didSet { UserDefaults.standard.set(voicePassthrough, forKey: "voicePassthrough") }
    }
    @Published var interpreterPrompt: String {
        didSet { UserDefaults.standard.set(interpreterPrompt, forKey: "interpreterPrompt") }
    }
    @Published var voice: String {
        didSet { UserDefaults.standard.set(voice, forKey: "voice") }
    }
    @Published var spokenHandshake: Bool {
        didSet { UserDefaults.standard.set(spokenHandshake, forKey: "spokenHandshake") }
    }
    @Published var captionsEnabled: Bool {
        didSet { UserDefaults.standard.set(captionsEnabled, forKey: "captionsEnabled") }
    }
    /// Screen overlay mode: subtitles in a floating panel above every window.
    @Published var overlayEnabled: Bool {
        didSet {
            UserDefaults.standard.set(overlayEnabled, forKey: "overlayEnabled")
            subtitleOverlay.setVisible(overlayEnabled, state: self)
        }
    }
    private let subtitleOverlay = SubtitleOverlayController()
    /// Anything that reads the transcript: what's on screen, the insight
    /// engine — and the meeting a running session stores it in.
    private var wantsTranscript: Bool {
        captionsEnabled || insightEnabled || overlayEnabled || transcribeOnly
            || sessionMeetingID != nil
    }

    /// Transcription only: no dubbing and no translation at all. The
    /// interpreter sessions stay closed (nothing billed there); cheap
    /// speech-to-text alone feeds captions, the overlay and Call Insight in
    /// the original language. The two translate switches keep their values
    /// for when this is turned back off.
    @Published var transcribeOnly: Bool {
        didSet {
            UserDefaults.standard.set(transcribeOnly, forKey: "transcribeOnly")
            pipeline.setInboundPaused(!dubsMeeting)
            pipeline.setOutboundEnabled(dubsMine)
            syncFallbackTranscription()
        }
    }
    /// Whether each direction is actually being translated and dubbed.
    var dubsMeeting: Bool { translateMeeting && !transcribeOnly }
    var dubsMine: Bool { translateMine && !transcribeOnly }

    /// The speech-to-text fallback runs for the explicit opt-ins only —
    /// Call Insight and transcription-only — never just because captions
    /// are on, so an untranslated direction isn't billed by surprise.
    private var wantsFallbackTranscription: Bool { insightEnabled || transcribeOnly }

    private func syncFallbackTranscription() {
        pipeline.setFallbackTranscription(
            wantsFallbackTranscription,
            openAIKey: apiKey.trimmingCharacters(in: .whitespacesAndNewlines))
    }
    @Published var voiceGateEnabled: Bool {
        didSet { UserDefaults.standard.set(voiceGateEnabled, forKey: "voiceGateEnabled") }
    }
    @Published var showDebugActivity: Bool {
        didSet { UserDefaults.standard.set(showDebugActivity, forKey: "showDebugActivity") }
    }
    @Published var autoStopEnabled: Bool {
        didSet { UserDefaults.standard.set(autoStopEnabled, forKey: "autoStopEnabled") }
    }
    @Published var liveMode: Bool {
        didSet { UserDefaults.standard.set(liveMode, forKey: "liveMode") }
    }
    @Published var meetingOriginalMix: Double {
        didSet {
            UserDefaults.standard.set(meetingOriginalMix, forKey: "meetingOriginalMix")
            pushMixLevels()
        }
    }
    @Published var myVoiceMix: Double {
        didSet {
            UserDefaults.standard.set(myVoiceMix, forKey: "myVoiceMix")
            pushMixLevels()
        }
    }
    /// nil = idle, "recording" / "playing" while the voice test runs.
    @Published var voiceTestPhase: String?
    /// Non-error notice shown as an orange toast (e.g. idle auto-stop).
    @Published var notice: String?
    // High-frequency streams live in dedicated stores so their updates only
    // re-render the views that draw them (see Stores.swift).
    let levels = LevelStore()
    let captionStore = CaptionStore()
    let insightStore = InsightStore()
    private let insightEngine = InsightEngine()

    // MARK: Projects & meetings

    /// Projects, their meetings, and each meeting's stored conversation.
    let projects = ProjectStore()
    private var projectsObserver: AnyCancellable?
    /// The meeting the running session records into (fixed at Start).
    private var sessionMeetingID: UUID?

    /// A session can only run inside a meeting; the active one can't be
    /// swapped while it is running.
    var hasActiveMeeting: Bool { projects.selectedMeeting != nil }
    var canChangeMeeting: Bool { !isRunning && !isStarting }

    func newProject() {
        let project = projects.addProject(name: "New Project")
        projects.focus = .project(project.id)
    }

    /// Creates a meeting and makes it the active one (unless a session is
    /// running in another).
    func newMeeting(in projectID: UUID) {
        // The pre-project global pre-context carries over into the very
        // first meeting, so nothing the user wrote is lost.
        let isFirstEver = projects.projects.allSatisfy { $0.meetings.isEmpty }
        let carried = isFirstEver ? insightContext : ""
        guard let meeting = projects.addMeeting(to: projectID, context: carried) else { return }
        if isFirstEver { insightContext = "" }
        if canChangeMeeting {
            projects.select(meeting: meeting.id, in: projectID)
        }
        projects.focus = .meeting(project: projectID, meeting: meeting.id)
    }

    /// Project context + this meeting's agenda and context, for the
    /// insight models.
    private func insightContextBlock() -> String {
        guard let project = projects.selectedProject,
              let meeting = projects.selectedMeeting else { return "" }
        func clean(_ text: String, _ limit: Int) -> String {
            String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(limit))
        }
        var parts = ["PROJECT: \(project.name)"]
        let projectContext = clean(project.context, 3000)
        if !projectContext.isEmpty { parts.append("Project context:\n\(projectContext)") }
        parts.append("MEETING: \(meeting.title)")
        let agenda = clean(meeting.agenda, 2000)
        if !agenda.isEmpty { parts.append("Agenda:\n\(agenda)") }
        let meetingContext = clean(meeting.context, 3000)
        if !meetingContext.isEmpty { parts.append("Meeting context:\n\(meetingContext)") }
        return parts.joined(separator: "\n\n")
    }

    /// Stores a finished transcript line in the session's meeting.
    private func storeLine(_ caption: Caption) {
        guard let meetingID = sessionMeetingID else { return }
        projects.appendTranscript(
            TranscriptEntry(
                date: Date(),
                speaker: caption.speaker == .you ? .you : .them,
                text: caption.text,
                translated: caption.isTranslation),
            to: meetingID)
    }

    // MARK: Sharing — host this meeting for others, or view someone else's

    /// Lets other Cherris follow this meeting live, or this one follow
    /// another's (see MeetingShare.swift).
    let share = MeetingShare()
    private var shareObservers: Set<AnyCancellable> = []

    /// Mirroring another Cherri's meeting: nothing runs locally, the
    /// transcript and Call Insight show the host's.
    var isViewing: Bool { share.role == .viewing }
    /// The host's meeting, while viewing one.
    var viewed: SharedMeta? { isViewing ? share.remoteMeta : nil }

    // How what's on screen is labelled — by the host's settings while
    // viewing, ours otherwise.
    var shownLiveMode: Bool { viewed?.liveMode ?? liveMode }
    var shownDubsMeeting: Bool { viewed?.dubsMeeting ?? dubsMeeting }
    var shownDubsMine: Bool { viewed?.dubsMine ?? dubsMine }
    var shownUserLanguage: String { Self.languageName(for: viewed?.userLanguageCode ?? userLanguageCode) }
    var shownMeetingLanguage: String { Self.languageName(for: viewed?.meetingLanguageCode ?? meetingLanguageCode) }
    /// The host's "You" is "Host" to a viewer.
    var shownSelfLabel: String { isViewing ? "Host" : "You" }

    func startSharing() {
        guard !isViewing else { return }
        share.startHosting()
    }

    /// Joins a shared meeting: directly when a nearby host is picked,
    /// otherwise through the relay named by the invite.
    func joinShared(nearby host: MeetingShare.DiscoveredHost?, invite: String) {
        guard !isRunning, !isStarting else {
            lastError = "Stop your own session before joining a shared meeting."
            return
        }
        if let host {
            share.join(host, code: invite)
        } else {
            share.join(invite: invite)
        }
    }

    private func wireSharing() {
        share.stateProvider = { [weak self] in self?.sharedState() ?? SharedState() }
        share.onJoined = { [weak self] in self?.remoteJoined() }
        share.onRemoteFrame = { [weak self] frame in self?.applyRemote(frame) }

        // The meeting's sound: what the speaker plays plus the microphone,
        // straight from the audio threads (a no-op with nobody listening).
        let sender = share.audioSender
        pipeline.onProgramAudio = { samples, count, rate in
            sender.pushProgram(samples, count: count, rate: rate)
        }
        pipeline.onVoiceAudio = { samples, count, rate in
            sender.pushVoice(samples, count: count, rate: rate)
        }
        // A viewer hears the host on the output picked here.
        $selectedOutputUID
            .sink { [weak self] uid in self?.share.audioPlayer.setOutputDevice(uid: uid) }
            .store(in: &shareObservers)

        // Anything a viewer sees changing here marks a sync as due; the
        // share coalesces them and works out what actually changed.
        captionStore.$captions
            .sink { [weak self] _ in self?.share.setNeedsSync() }
            .store(in: &shareObservers)
        insightStore.objectWillChange
            .sink { [weak self] _ in self?.share.setNeedsSync() }
            .store(in: &shareObservers)
        objectWillChange
            .sink { [weak self] _ in self?.share.setNeedsSync() }
            .store(in: &shareObservers)
        // The window follows the share's role, viewers and link.
        share.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &shareObservers)
    }

    /// What viewers of this meeting get.
    private func sharedState() -> SharedState {
        SharedState(
            meta: SharedMeta(
                hostName: share.localName,
                projectName: projects.selectedProject?.name ?? "",
                meetingTitle: projects.selectedMeeting?.title ?? "",
                isRunning: isRunning,
                liveMode: liveMode,
                dubsMeeting: dubsMeeting,
                dubsMine: dubsMine,
                transcribeOnly: transcribeOnly,
                insightEnabled: insightEnabled,
                meetingLanguageCode: meetingLanguageCode,
                userLanguageCode: userLanguageCode,
                audio: share.sharesAudio),
            captions: captionStore.captions.map {
                SharedCaption(id: $0.id, you: $0.speaker == .you, text: $0.text,
                              isFinal: $0.isFinal, isTranslation: $0.isTranslation)
            },
            insight: insightStore.shared)
    }

    /// Connected to a host: its content replaces what's on screen.
    private func remoteJoined() {
        captionStore.captions.removeAll()
        liveCaptionIndex.removeAll()
        insightStore.clearOutput()
        insightStore.status = ""
    }

    private func applyRemote(_ frame: ShareFrame) {
        guard isViewing else { return }
        if let lines = frame.captions {
            func local(_ line: SharedCaption) -> Caption {
                Caption(id: line.id, speaker: line.you ? .you : .them, text: line.text,
                        isFinal: line.isFinal, isTranslation: line.isTranslation)
            }
            if frame.replaceCaptions == true {
                captionStore.captions = lines.map(local)
            } else {
                var captions = captionStore.captions
                for line in lines {
                    // Edits are almost always to the newest lines.
                    if let index = captions.lastIndex(where: { $0.id == line.id }) {
                        captions[index] = local(line)
                    } else {
                        captions.append(local(line))
                    }
                }
                if captions.count > 100 { captions.removeFirst(captions.count - 100) }
                captionStore.captions = captions
            }
        }
        if let insight = frame.insight { insightStore.apply(insight) }
    }

    @Published var insightEnabled = false {
        didSet {
            UserDefaults.standard.set(insightEnabled, forKey: "insightEnabled")
            if !insightEnabled { insightEngine.stop() }
            else if isRunning { startInsightEngine() }
            // Bring the fallback transcription up/down mid-session too, so
            // the transcript covers untranslated directions right away.
            syncFallbackTranscription()
        }
    }
    @Published var insightContext = "" {
        didSet { UserDefaults.standard.set(insightContext, forKey: "insightContext") }
    }

    func attachInsightDocument(url: URL) {
        let name = url.lastPathComponent
        insightStore.status = "Reading \(name)…"
        Task.detached(priority: .userInitiated) { [weak self] in
            let text = InsightEngine.extractText(from: url)
            await MainActor.run { [weak self] in
                guard let self else { return }
                guard let text, !text.isEmpty else {
                    self.insightStore.status = "Couldn't read \(name)"
                    return
                }
                let doc = InsightStore.Doc(name: name, text: text, digest: nil, isMemorizing: true)
                self.insightStore.docs.append(doc)
                self.memorizeDocument(id: doc.id)
            }
        }
    }

    /// Distills an attached document into a memory brief (mini model, one
    /// small call) so insights start from understanding, not raw text.
    private func memorizeDocument(id: UUID) {
        guard let index = insightStore.docs.firstIndex(where: { $0.id == id }) else { return }
        let doc = insightStore.docs[index]
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            insightStore.docs[index].isMemorizing = false
            insightStore.status = "Add the OpenAI key to memorize files (raw text will be used)"
            return
        }
        insightEngine.apiKey = key
        insightEngine.userLanguageName = Self.languageName(for: userLanguageCode)
        insightStore.status = "Memorizing \(doc.name)…"
        insightEngine.memorize(name: doc.name, text: doc.text) { [weak self] digest in
            Task { @MainActor in
                guard let self,
                      let index = self.insightStore.docs.firstIndex(where: { $0.id == id }) else { return }
                self.insightStore.docs[index].isMemorizing = false
                if let digest, !digest.isEmpty {
                    self.insightStore.docs[index].digest = digest
                    self.insightStore.status = ""
                } else {
                    self.insightStore.status = "Couldn't memorize \(self.insightStore.docs[index].name) — raw text will be used"
                }
            }
        }
    }

    func removeInsightDocument(id: UUID) {
        insightStore.docs.removeAll { $0.id == id }
    }

    private func startInsightEngine() {
        insightEngine.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        insightEngine.userLanguageName = Self.languageName(for: userLanguageCode)
        insightEngine.onSummary = { [weak self] bullets in
            Task { @MainActor in self?.insightStore.summary = bullets.joined(separator: "\n") }
        }
        insightEngine.onItems = { [weak self] items in
            Task { @MainActor in self?.insightStore.add(items) }
        }
        insightEngine.onRetire = { [weak self] ids in
            Task { @MainActor in self?.insightStore.retire(ids) }
        }
        insightEngine.onAsked = { [weak self] id, question in
            Task { @MainActor in
                self?.insightStore.asked.insert(.init(id: id, date: Date(), question: question), at: 0)
            }
        }
        insightEngine.onAnswer = { [weak self] id, suggestions in
            Task { @MainActor in self?.insightStore.setSuggestions(suggestions, for: id) }
        }
        insightEngine.onThinking = { [weak self] thinking in
            Task { @MainActor in self?.insightStore.thinking = thinking }
        }
        insightEngine.onStatus = { [weak self] message in
            Task { @MainActor in
                guard let self else { return }
                self.insightStore.status = message
                if !message.isEmpty {
                    self.appendStatus("[insight] \(message)")
                }
            }
        }
        // Resuming a meeting: the engine picks up from what was already
        // said in it.
        var history: [String] = []
        if let meetingID = projects.selectedMeetingID {
            history = projects.transcript(for: meetingID).suffix(60).map {
                "\($0.speaker == .you ? "You" : "Them"): \($0.text)"
            }
        }
        insightEngine.start(
            context: insightContextBlock(),
            docs: insightStore.docs.map { ($0.name, $0.text, $0.digest) },
            history: history)
    }
    /// True when the session has been running a while but the meeting side
    /// is dead silent — almost always the meeting app's speaker not routed
    /// to "Interpreter Line Output".
    @Published var noMeetingAudio = false
    private var runningSince: Date?
    private var meetingAudioSeen = false
    private var lastMeetingAudioAt: Date?
    private var sessionTimer: Timer?
    private var lastCheckInMinute = 0
    private var connectionNoticeActive = false

    /// Voices available on the general realtime models (contextual engine).
    static let voices = [
        "marin", "cedar", "alloy", "ash", "ballad",
        "coral", "echo", "sage", "shimmer", "verse",
    ]

    var isDefaultPrompt: Bool {
        interpreterPrompt == RealtimeSession.defaultPromptTemplate
    }

    func resetInterpreterPrompt() {
        interpreterPrompt = RealtimeSession.defaultPromptTemplate
    }

    static let translateModel = "gpt-realtime-translate"
    static let contextualModels = [
        "gpt-realtime-2.1",
        "gpt-realtime-2.1-mini",
        "gpt-realtime-2",
        "gpt-realtime",
    ]
    static let customModelTag = "custom"

    /// The model id the pipeline will actually use.
    var effectiveModel: String {
        guard useContextEngine else { return Self.translateModel }
        if contextModelChoice == Self.customModelTag {
            let trimmed = customContextModel.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? Self.contextualModels[0] : trimmed
        }
        return contextModelChoice
    }
    @Published var apiKey: String = ""
    @Published var geminiApiKey: String = ""
    @Published var provider: String {
        didSet { UserDefaults.standard.set(provider, forKey: "provider") }
    }
    @Published var isRunning = false
    @Published var isStarting = false
    @Published var micMuted = false {
        didSet { pipeline.setMicMuted(micMuted) }
    }
    @Published var translateMeeting: Bool {
        didSet {
            UserDefaults.standard.set(translateMeeting, forKey: "translateMeeting")
            pipeline.setInboundPaused(!dubsMeeting)
        }
    }
    @Published var translateMine: Bool {
        didSet {
            UserDefaults.standard.set(translateMine, forKey: "translateMine")
            pipeline.setOutboundEnabled(dubsMine)
        }
    }
    @Published var statusLines: [String] = []
    @Published var driverInstalled = false
    @Published var lastError: String?

    struct Language: Identifiable, Hashable {
        let code: String
        let name: String
        var id: String { code }
    }

    /// The 13 output languages supported by gpt-realtime-translate.
    /// (Input language is auto-detected from 70+ languages.)
    static let languages = [
        Language(code: "en", name: "English"),
        Language(code: "vi", name: "Vietnamese"),
        Language(code: "ja", name: "Japanese"),
        Language(code: "ko", name: "Korean"),
        Language(code: "zh", name: "Chinese"),
        Language(code: "fr", name: "French"),
        Language(code: "de", name: "German"),
        Language(code: "es", name: "Spanish"),
        Language(code: "pt", name: "Portuguese"),
        Language(code: "it", name: "Italian"),
        Language(code: "id", name: "Indonesian"),
        Language(code: "hi", name: "Hindi"),
        Language(code: "ru", name: "Russian"),
    ]

    static func languageName(for code: String) -> String {
        languages.first { $0.code == code }?.name ?? code
    }

    private let pipeline = InterpreterPipeline()

    // Caption accumulation: the current in-flight utterance per speaker.
    private var liveCaptionIndex: [Caption.Speaker: Int] = [:]

    init() {
        let defaults = UserDefaults.standard
        selectedMicUID = defaults.string(forKey: "micUID") ?? ""
        selectedOutputUID = defaults.string(forKey: "outputUID") ?? ""
        meetingLanguageCode = defaults.string(forKey: "meetingLangCode") ?? "en"
        userLanguageCode = defaults.string(forKey: "userLangCode") ?? "vi"
        meetingContext = defaults.string(forKey: "meetingContext") ?? ""
        useContextEngine = defaults.bool(forKey: "useContextEngine")
        contextModelChoice = defaults.string(forKey: "contextModelChoice") ?? AppState.contextualModels[0]
        customContextModel = defaults.string(forKey: "customContextModel") ?? ""
        // Defaults to true (conference mode) on first launch.
        voicePassthrough = defaults.object(forKey: "voicePassthrough") == nil
            ? true : defaults.bool(forKey: "voicePassthrough")
        let storedPrompt = defaults.string(forKey: "interpreterPrompt") ?? ""
        interpreterPrompt = storedPrompt.isEmpty ? RealtimeSession.defaultPromptTemplate : storedPrompt
        voice = defaults.string(forKey: "voice") ?? "marin"
        // Defaults to true on first launch.
        spokenHandshake = defaults.object(forKey: "spokenHandshake") == nil
            ? true : defaults.bool(forKey: "spokenHandshake")
        captionsEnabled = defaults.bool(forKey: "captionsEnabled")
        overlayEnabled = defaults.bool(forKey: "overlayEnabled")
        // Defaults to true on first launch.
        voiceGateEnabled = defaults.object(forKey: "voiceGateEnabled") == nil
            ? true : defaults.bool(forKey: "voiceGateEnabled")
        showDebugActivity = defaults.bool(forKey: "showDebugActivity")
        // Defaults to true on first launch.
        autoStopEnabled = defaults.object(forKey: "autoStopEnabled") == nil
            ? true : defaults.bool(forKey: "autoStopEnabled")
        liveMode = defaults.bool(forKey: "liveMode")
        // Meeting translation defaults ON; translating your own voice is
        // opt-in.
        translateMeeting = defaults.object(forKey: "translateMeeting") == nil
            ? true : defaults.bool(forKey: "translateMeeting")
        translateMine = defaults.bool(forKey: "translateMine")
        transcribeOnly = defaults.bool(forKey: "transcribeOnly")
        insightEnabled = defaults.bool(forKey: "insightEnabled")
        insightContext = defaults.string(forKey: "insightContext") ?? ""
        meetingOriginalMix = defaults.object(forKey: "meetingOriginalMix") == nil
            ? 0.15 : defaults.double(forKey: "meetingOriginalMix")
        myVoiceMix = defaults.object(forKey: "myVoiceMix") == nil
            ? 0.15 : defaults.double(forKey: "myVoiceMix")
        provider = defaults.string(forKey: "provider") ?? "openai"
        apiKey = KeychainStore.load(account: KeychainStore.openAIAccount) ?? ""
        // Context-aware engine is shelved for now — force off so the model,
        // status line, and pipeline all stay on the fast translate engine.
        useContextEngine = false
        geminiApiKey = KeychainStore.load(account: KeychainStore.geminiAccount) ?? ""

        pipeline.onStatus = { [weak self] line in
            Task { @MainActor in
                guard let self else { return }
                self.appendStatus(line)
                // Only transcription trouble belongs in the insight status;
                // the routine "connected / ready" lines clear it.
                if line.contains("transcription") {
                    let routine = line.contains("connected") || line.contains("session ready")
                    if !routine {
                        self.insightStore.status = line
                    } else if self.insightStore.status.contains("transcription") {
                        self.insightStore.status = ""
                    }
                }
            }
        }
        pipeline.onCaption = { [weak self] delta, isFinal, speaker in
            Task { @MainActor in self?.appendCaption(delta: delta, isFinal: isFinal, speaker: speaker) }
        }
        pipeline.onError = { [weak self] message in
            Task { @MainActor in self?.lastError = message }
        }
        pipeline.onSTTTranscript = { [weak self] text, speaker in
            Task { @MainActor in self?.appendTranscribedLine(text, speaker: speaker) }
        }
        pipeline.onNotice = { [weak self] message in
            Task { @MainActor in
                guard let self else { return }
                if let message {
                    self.notice = message
                    self.connectionNoticeActive = true
                } else if self.connectionNoticeActive {
                    self.notice = nil
                    self.connectionNoticeActive = false
                }
            }
        }
        pipeline.onTestPhase = { [weak self] phase in
            Task { @MainActor in
                self?.voiceTestPhase = phase == "done" ? nil : phase
            }
        }
        pipeline.onLevels = { [weak self] micDb, micOn, meetingDb, meetingOn in
            Task { @MainActor in
                guard let self else { return }
                self.levels.micDb = micDb
                self.levels.micStreaming = micOn
                self.levels.meetingDb = meetingDb
                self.levels.meetingStreaming = meetingOn
                self.evaluateMeetingAudio(meetingDb: self.liveMode ? micDb : meetingDb)
            }
        }

        refreshDevices()
        wireSharing()

        // The meeting selector, the Start gate and the Projects tab all hang
        // off the project store; republish its changes as our own.
        projectsObserver = projects.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }

        if overlayEnabled {
            // After launch finishes, so the panel has a screen to land on.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.overlayEnabled else { return }
                self.subtitleOverlay.setVisible(true, state: self)
            }
        }
    }

    // MARK: Devices

    var realMics: [AudioDeviceInfo] {
        devices.filter { $0.hasInput && !$0.isVirtualInterpreter }
    }

    var realOutputs: [AudioDeviceInfo] {
        devices.filter { $0.hasOutput && !$0.isVirtualInterpreter }
    }

    func refreshDevices() {
        devices = AudioDevices.all()
        driverInstalled = devices.contains { $0.uid == VirtualDeviceUID.lineOut }
            && devices.contains { $0.uid == VirtualDeviceUID.lineIn }

        // Sensible defaults on first launch.
        if selectedMicUID.isEmpty || !devices.contains(where: { $0.uid == selectedMicUID }) {
            if let defaultID = AudioDevices.defaultDevice(input: true),
               let info = devices.first(where: { $0.id == defaultID && !$0.isVirtualInterpreter }) {
                selectedMicUID = info.uid
            } else {
                selectedMicUID = realMics.first?.uid ?? ""
            }
        }
        if selectedOutputUID.isEmpty || !devices.contains(where: { $0.uid == selectedOutputUID }) {
            if let defaultID = AudioDevices.defaultDevice(input: false),
               let info = devices.first(where: { $0.id == defaultID && !$0.isVirtualInterpreter }) {
                selectedOutputUID = info.uid
            } else {
                selectedOutputUID = realOutputs.first?.uid ?? ""
            }
        }
    }

    // MARK: API key

    func saveAPIKey() {
        apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        geminiApiKey = geminiApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if apiKey.isEmpty {
            KeychainStore.delete(account: KeychainStore.openAIAccount)
        } else {
            KeychainStore.save(apiKey, account: KeychainStore.openAIAccount)
        }
        if geminiApiKey.isEmpty {
            KeychainStore.delete(account: KeychainStore.geminiAccount)
        } else {
            KeychainStore.save(geminiApiKey, account: KeychainStore.geminiAccount)
        }
    }

    var activeProvider: InterpreterPipeline.Provider {
        provider == "gemini" ? .gemini : .openAI
    }

    // MARK: Start / stop

    func toggle() {
        if isRunning {
            stop()
        } else {
            start()
        }
    }

    func start() {
        guard !isStarting, !isRunning else { return }
        guard !isViewing else {
            lastError = "You're viewing a shared meeting — leave it before starting your own session."
            return
        }
        // A join still in progress would replace this session's transcript.
        share.leave()
        lastError = nil
        refreshDevices()

        guard let project = projects.selectedProject, let meeting = projects.selectedMeeting else {
            lastError = "Select or create a meeting first — the Project › Meeting menu at the top left."
            return
        }
        guard liveMode || driverInstalled else {
            lastError = "Virtual audio driver not installed. Run `make install-driver` in the project folder, then click Refresh."
            return
        }
        let key = (activeProvider == .gemini ? geminiApiKey : apiKey)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if transcribeOnly {
            // No interpreter runs; transcription always uses OpenAI.
            guard !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                lastError = "Transcription only needs your OpenAI API key."
                return
            }
        } else {
            guard !key.isEmpty else {
                lastError = activeProvider == .gemini
                    ? "Enter your Gemini API key first."
                    : "Enter your OpenAI API key first."
                return
            }
        }
        guard let mic = devices.first(where: { $0.uid == selectedMicUID }),
              let output = devices.first(where: { $0.uid == selectedOutputUID }) else {
            lastError = "Select a microphone and an output device."
            return
        }

        saveAPIKey()
        micMuted = false
        // From here every finished line is stored in this meeting.
        sessionMeetingID = meeting.id
        projects.markSessionStarted(meeting: meeting.id, in: project.id)
        captionStore.captions.removeAll()
        insightStore.clearOutput()
        liveCaptionIndex.removeAll()

        let config = InterpreterPipeline.Config(
            provider: activeProvider,
            apiKey: key,
            meetingLanguageCode: meetingLanguageCode,
            meetingLanguageName: Self.languageName(for: meetingLanguageCode),
            userLanguageCode: userLanguageCode,
            userLanguageName: Self.languageName(for: userLanguageCode),
            meetingContext: meetingContext,
            useContextEngine: useContextEngine,
            model: effectiveModel,
            interpreterPrompt: interpreterPrompt,
            voice: voice,
            spokenHandshake: spokenHandshake,
            micDeviceID: mic.id,
            outputDeviceID: output.id,
            voicePassthrough: voicePassthrough,
            // Live captions, the subtitle overlay and Call Insight all read
            // the same transcript.
            captionsEnabled: wantsTranscript,
            voiceGateEnabled: voiceGateEnabled,
            meetingOriginalGain: Float(meetingOriginalMix),
            myVoiceOriginalGain: Float(myVoiceMix),
            liveMode: liveMode,
            translateMeeting: dubsMeeting,
            translateMine: dubsMine,
            fallbackTranscription: wantsFallbackTranscription,
            openAIKey: apiKey.trimmingCharacters(in: .whitespacesAndNewlines))

        // Pipeline startup does audio-unit setup and (optionally) waits for
        // TTS rendering — it must never run on the main thread or the UI
        // freezes. TTS itself renders on the main run loop, which stays free.
        isStarting = true
        let pipeline = self.pipeline
        Task.detached(priority: .userInitiated) {
            do {
                try pipeline.start(config: config)
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.isStarting = false
                    self.isRunning = true
                    self.runningSince = Date()
                    self.meetingAudioSeen = false
                    self.noMeetingAudio = false
                    self.lastMeetingAudioAt = Date()
                    self.lastCheckInMinute = 0
                    self.startSessionTimer()
                    if self.insightEnabled { self.startInsightEngine() }
                }
            } catch {
                pipeline.stop()
                await MainActor.run { [weak self] in
                    self?.isStarting = false
                    self?.isRunning = false
                    self?.sessionMeetingID = nil
                    self?.lastError = error.localizedDescription
                }
            }
        }
    }

    func stop() {
        pipeline.stop()
        // Lines still mid-sentence are closed so they are stored too.
        for index in liveCaptionIndex.values.sorted() {
            finalizeCaption(at: index)
        }
        liveCaptionIndex.removeAll()
        sessionMeetingID = nil
        isRunning = false
        noMeetingAudio = false
        runningSince = nil
        meetingAudioSeen = false
        sessionTimer?.invalidate()
        sessionTimer = nil
        voiceTestPhase = nil
        insightEngine.stop()
    }

    // MARK: Session watchdog — 10-min check-ins, 15-min idle auto-stop

    private func startSessionTimer() {
        sessionTimer?.invalidate()
        sessionTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.sessionTick() }
        }
    }

    private func sessionTick() {
        guard isRunning, autoStopEnabled else { return }

        if let last = lastMeetingAudioAt, Date().timeIntervalSince(last) > 15 * 60 {
            stop()
            notice = "Auto-stopped: no meeting audio for 15 minutes."
            postNotification(
                title: "Cherri stopped itself",
                body: "No meeting audio for 15 minutes — interpretation was stopped to save cost.")
            return
        }

        if let since = runningSince {
            let minutes = Int(Date().timeIntervalSince(since) / 60)
            if minutes > 0, minutes % 10 == 0, minutes != lastCheckInMinute {
                lastCheckInMinute = minutes
                postNotification(
                    title: "Cherri is still interpreting",
                    body: "\(minutes) minutes in. Stop from the menu bar if the meeting is over.")
                appendStatus("Check-in: interpreting for \(minutes) min")
            }
        }
    }

    private func postNotification(title: String, body: String) {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }

    private func pushMixLevels() {
        pipeline.setMixLevels(
            meetingOriginal: Float(meetingOriginalMix),
            myVoiceOriginal: Float(myVoiceMix))
    }

    func testMyVoice() {
        pipeline.startVoiceTest()
    }

    /// Flags a session that has been running for a while without ever
    /// hearing meeting audio; clears the moment audio shows up.
    private func evaluateMeetingAudio(meetingDb: Float) {
        guard isRunning else { return }
        if meetingDb > -55 {
            meetingAudioSeen = true
            lastMeetingAudioAt = Date()
            if noMeetingAudio { noMeetingAudio = false }
            return
        }
        guard !meetingAudioSeen, translateMeeting || transcribeOnly, !liveMode,
              let since = runningSince,
              Date().timeIntervalSince(since) > 8 else { return }
        if !noMeetingAudio { noMeetingAudio = true }
    }

    // MARK: Captions / status

    private func appendStatus(_ line: String) {
        statusLines.append(line)
        if statusLines.count > 200 {
            statusLines.removeFirst(statusLines.count - 200)
        }
    }

    private func feedInsight(speaker: Caption.Speaker, text: String, sharedMic: Bool = false) {
        guard insightEnabled else { return }
        let label = sharedMic ? "Speaker" : (speaker == .you ? "You" : "Them")
        insightEngine.ingest(speaker: label, line: text)
    }

    private static func endsSentence(_ text: String) -> Bool {
        guard let last = text.trimmingCharacters(in: .whitespaces).last else { return false }
        return ".!?…。！？".contains(last)
    }

    /// The transcript is one model shared by the Live captions strip, the
    /// Call Insight transcript panel, and the insight engine: translated
    /// directions contribute the interpreter's output transcript (streamed
    /// here), untranslated ones the fallback transcription (below).
    private func appendCaption(delta: String, isFinal: Bool, speaker: Caption.Speaker) {
        guard wantsTranscript else { return }
        if isFinal {
            if let index = liveCaptionIndex[speaker] {
                finalizeCaption(at: index)
            }
            liveCaptionIndex[speaker] = nil
            return
        }
        guard !delta.isEmpty else { return }
        if let index = liveCaptionIndex[speaker], captionStore.captions.indices.contains(index) {
            captionStore.captions[index].text += delta
            // One sentence per line: close the row at sentence boundaries so
            // the next delta starts fresh.
            if Self.endsSentence(captionStore.captions[index].text) {
                finalizeCaption(at: index)
            }
        } else {
            let trimmed = delta.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { return }
            captionStore.captions.append(Caption(speaker: speaker, text: trimmed, isFinal: false))
            let index = captionStore.captions.count - 1
            liveCaptionIndex[speaker] = index
            if Self.endsSentence(trimmed) {
                finalizeCaption(at: index)
            }
        }
        trimCaptions()
    }

    /// A finished original-language utterance from the fallback
    /// transcription — a direction the interpreter isn't translating.
    private func appendTranscribedLine(_ text: String, speaker: Caption.Speaker) {
        guard wantsFallbackTranscription else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let line = Caption(speaker: speaker, text: trimmed, isFinal: true, isTranslation: false)
        captionStore.captions.append(line)
        storeLine(line)
        // In-person Live mode has one shared mic: these lines could be
        // either side, so don't tell the engine they are the user's.
        feedInsight(speaker: speaker, text: trimmed, sharedMic: liveMode)
        trimCaptions()
    }

    /// Closes a transcript line and hands it to the insight engine — every
    /// line the user can read is a line the engine has seen.
    private func finalizeCaption(at index: Int) {
        guard captionStore.captions.indices.contains(index) else { return }
        let caption = captionStore.captions[index]
        if liveCaptionIndex[caption.speaker] == index {
            liveCaptionIndex[caption.speaker] = nil
        }
        guard !caption.isFinal else { return }
        captionStore.captions[index].isFinal = true
        storeLine(caption)
        feedInsight(speaker: caption.speaker, text: caption.text)
    }

    private func trimCaptions() {
        let removeCount = captionStore.captions.count - 100
        guard removeCount > 0 else { return }
        captionStore.captions.removeFirst(removeCount)
        liveCaptionIndex = liveCaptionIndex
            .mapValues { $0 - removeCount }
            .filter { $0.value >= 0 }
    }
}
