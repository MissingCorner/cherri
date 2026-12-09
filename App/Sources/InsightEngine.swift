import AppKit
import Foundation
import PDFKit
import Vision

/// Call Insight state observed by the insight view only.
@MainActor
final class InsightStore: ObservableObject {
    /// One entry on the board. Entries are only ever added; one that no
    /// longer holds is marked stale and drawn crossed out.
    struct Item: Identifiable {
        let id: Int
        let date: Date
        let text: String
        var stale = false
    }

    /// A question put to the user, with replies they could give.
    struct Asked: Identifiable {
        let id: Int
        let date: Date
        let question: String
        var suggestions: [String] = []
        /// Suggestions are still being written.
        var pending = true
        var stale = false
    }

    struct Doc: Identifiable {
        let id = UUID()
        let name: String
        let text: String
        /// Compact memory brief distilled by the light model on attach; the
        /// insight prompt uses this instead of raw (truncated) text.
        var digest: String?
        var isMemorizing = false
    }

    // Everything below is newest first.
    @Published var insights: [Item] = []
    @Published var recommendations: [Item] = []
    /// Questions the user should ask.
    @Published var questions: [Item] = []
    /// Questions put to the user, with suggested answers.
    @Published var asked: [Asked] = []
    /// Running summary of the whole conversation, one bullet per line.
    @Published var summary = ""
    /// True while the deep model is working on answers or the board.
    @Published var thinking = false
    @Published var status = ""
    @Published var docs: [Doc] = []

    func clearOutput() {
        insights = []
        recommendations = []
        questions = []
        asked = []
        summary = ""
        thinking = false
    }

    func add(_ items: [InsightEngine.Item]) {
        let now = Date()
        for item in items {
            let entry = Item(id: item.id, date: now, text: item.text)
            switch item.kind {
            case .insight: insights.insert(entry, at: 0)
            case .recommendation: recommendations.insert(entry, at: 0)
            case .question: questions.insert(entry, at: 0)
            }
        }
    }

    func retire(_ ids: [Int]) {
        let ids = Set(ids)
        for index in insights.indices where ids.contains(insights[index].id) { insights[index].stale = true }
        for index in recommendations.indices where ids.contains(recommendations[index].id) { recommendations[index].stale = true }
        for index in questions.indices where ids.contains(questions[index].id) { questions[index].stale = true }
        for index in asked.indices where ids.contains(asked[index].id) { asked[index].stale = true }
    }

    func setSuggestions(_ suggestions: [String], for id: Int) {
        guard let index = asked.firstIndex(where: { $0.id == id }) else { return }
        asked[index].suggestions = suggestions
        asked[index].pending = false
    }

    // MARK: Meeting sharing

    /// Everything on the board, for viewers of a shared meeting.
    var shared: SharedInsight {
        func wire(_ items: [Item]) -> [SharedItem] {
            items.map { SharedItem(id: $0.id, date: $0.date, text: $0.text, stale: $0.stale) }
        }
        return SharedInsight(
            insights: wire(insights),
            recommendations: wire(recommendations),
            questions: wire(questions),
            asked: asked.map {
                SharedAsked(id: $0.id, date: $0.date, question: $0.question,
                            suggestions: $0.suggestions, pending: $0.pending, stale: $0.stale)
            },
            summary: summary,
            thinking: thinking)
    }

    /// Replaces the board with a host's.
    func apply(_ shared: SharedInsight) {
        func local(_ items: [SharedItem]) -> [Item] {
            items.map { Item(id: $0.id, date: $0.date, text: $0.text, stale: $0.stale) }
        }
        insights = local(shared.insights)
        recommendations = local(shared.recommendations)
        questions = local(shared.questions)
        asked = shared.asked.map {
            Asked(id: $0.id, date: $0.date, question: $0.question,
                  suggestions: $0.suggestions, pending: $0.pending, stale: $0.stale)
        }
        if summary != shared.summary { summary = shared.summary }
        if thinking != shared.thinking { thinking = shared.thinking }
    }
}

/// Call Insight engine, two tiers.
///
/// Tier 1 — every finished transcript line goes to a LIGHT model, which in
/// one small JSON reply keeps the running summary current, spots a question
/// the user has to answer, and decides whether the moment deserves deeper
/// thinking. Requests are serialized: lines that arrive while one is in
/// flight ride along in the next.
///
/// Tier 2 — the DEEP model is engaged only on the light model's say-so:
/// a detected question gets suggested answers (fast, its own lane so it
/// never waits behind analysis); a meaningful development extends the
/// board — new key insights, recommendations and questions to ask are
/// added as the meeting goes, and items that no longer hold are retired
/// (shown crossed out), never silently removed. Its system prompt (context
/// + documents) is byte-stable across requests for prompt caching.
final class InsightEngine: @unchecked Sendable {

    /// What a board item is. Every item (and every question put to the
    /// user) carries a session-unique id the deep model can retire it by.
    enum Kind: String, CaseIterable {
        case insight, recommendation, question
        /// Key in the deep model's JSON reply and heading in its prompt.
        var listKey: String {
            switch self {
            case .insight: return "insights"
            case .recommendation: return "recommendations"
            case .question: return "questions"
            }
        }
    }

    struct Item {
        let id: Int
        let kind: Kind
        let text: String
    }

    var apiKey = ""
    /// Tier 1: reads every line — summary, question detection, escalation.
    var lightModel = "gpt-5-mini"
    /// Tier 2: answers and the insight board, only when tier 1 asks for it.
    var deepModel = "gpt-5"
    var userLanguageName = "English"
    /// Chat Completions endpoint (overridable for a proxy or a test server).
    var endpoint = URL(string: "https://api.openai.com/v1/chat/completions")!

    /// Updated running summary bullets (light model).
    var onSummary: (([String]) -> Void)?
    /// New board items to add (deep model).
    var onItems: (([Item]) -> Void)?
    /// Ids (board items or asked questions) that no longer hold.
    var onRetire: (([Int]) -> Void)?
    /// A question was just put to the user: (id, question). Fires at once;
    /// the suggestions follow through `onAnswer`.
    var onAsked: ((Int, String) -> Void)?
    /// Suggested answers for an asked question: (id, suggestions) — empty
    /// when none could be produced.
    var onAnswer: ((Int, [String]) -> Void)?
    /// True while the deep model is working.
    var onThinking: ((Bool) -> Void)?
    /// Problems worth showing; empty string clears.
    var onStatus: ((String) -> Void)?

    // Everything below is owned by `queue`.
    private let queue = DispatchQueue(label: "cherri.insight")
    private var running = false
    /// Bumped on every start/stop so replies from an old session are dropped.
    private var generation = 0
    private var deepSystemPrompt = ""
    private var summary: [String] = []
    private var nextID = 1
    private var items: [Item] = []              // standing board items
    private var asked: [(id: Int, question: String)] = []   // standing asked questions
    private var seenItemKeys: Set<String> = []  // every item ever added, normalized
    private var recent: [String] = []       // lines already triaged, oldest first
    private var pending: [String] = []      // new lines the light model hasn't seen
    private var ingestedChars = 0
    private var triageInFlight = false
    private var questionQueue: [(id: Int, question: String)] = []
    private var lastQuestionKey = ""
    private var answerInFlight = false
    private var boardWanted = false
    private var boardInFlight = false
    private var boardBuilt = false
    private var boardTimerArmed = false
    private var lastBoardAt = Date.distantPast
    private var thinking = false
    private var lastStatus = ""

    /// A lone "Yeah." isn't worth a request — it rides along with the next
    /// line (counted with its "Them: " label). A question always goes.
    private static let minBatchChars = 30
    private static let recentWindowChars = 3000
    /// The first board appears once there is this much conversation, even
    /// if the light model hasn't asked for one yet.
    private static let firstBoardChars = 240
    /// Board revisions are spaced out; answers are never delayed.
    private static let boardMinGap: TimeInterval = 15

    // MARK: Lifecycle

    /// Docs with a digest use it (full coverage, compact); undigested docs
    /// fall back to a raw prefix.
    /// `history` is what was already said in this meeting (oldest first),
    /// so a resumed meeting carries on with its context.
    func start(context: String, docs: [(name: String, text: String, digest: String?)],
               history: [String] = []) {
        var docsBlock = ""
        for doc in docs {
            let content = doc.digest ?? String(doc.text.prefix(3000))
            docsBlock += "\n--- Document memory: \(doc.name) ---\n\(content)\n"
        }
        // Project context + meeting agenda + meeting context (each already
        // capped by the caller).
        let contextBlock = String(context.prefix(9000))
        let language = userLanguageName

        let prompt = """
        You are Call Insight, a silent copilot for the user during a live \
        meeting. In the transcript the user is the speaker labeled "You"; \
        "Them" is everyone else; "Speaker" is a shared microphone that \
        could be either side — judge from the content. You never speak in \
        the meeting; you write short cues the user can read at a glance. \
        Write in \(language). Be specific to THIS conversation — nothing \
        generic. Ground what you say in the meeting context and documents \
        below whenever they are relevant.

        You get one of two tasks and always reply with a single JSON object.

        TASK "answer" — a question was put to the user. Reply \
        {"answers": [...]}: 2 to 4 replies the user could say right now, \
        best first, each at most 24 words, ready to speak. If the answer \
        is not knowable from the context, say what to check or how to \
        buy time.

        TASK "board" — the board is a running log the user reads during \
        the meeting. You add to it as the meeting develops and retire what \
        no longer holds. Reply {"insights": [...], "recommendations": \
        [...], "questions": [...], "retire": [...]}:
        - insights: NEW key insights — what matters, what is implied, \
        risks, where this is heading.
        - recommendations: NEW concrete things the user should do or say.
        - questions: NEW sharp questions the user should ask.
        Only items that are not on the board yet: never repeat or rephrase \
        one that is. Up to 3 new items per list per reply, each at most 18 \
        words; an empty list is fine when nothing new is worth adding.
        - retire: the ids of items on the board that are no longer \
        relevant — resolved, answered, overtaken by events, or proven \
        wrong. This includes questions put to the user once they have \
        been dealt with. Retired items are shown crossed out, so retire \
        only what is really stale; [] when everything still stands.

        MEETING CONTEXT (from the user):
        \(contextBlock.isEmpty ? "(none)" : contextBlock)

        DOCUMENTS:
        \(docsBlock.isEmpty ? "(none)" : docsBlock)
        """

        queue.async { [self] in
            generation += 1
            running = true
            deepSystemPrompt = prompt
            summary = []
            nextID = 1
            items = []
            asked = []
            seenItemKeys = []
            recent = history
            trimRecent()
            pending = []
            ingestedChars = 0
            triageInFlight = false
            questionQueue = []
            lastQuestionKey = ""
            answerInFlight = false
            boardWanted = false
            boardInFlight = false
            boardBuilt = false
            boardTimerArmed = false
            lastBoardAt = .distantPast
            setThinking()
            status("")
        }
    }

    func stop() {
        queue.async { [self] in
            guard running else { return }
            running = false
            generation += 1
            answerInFlight = false
            boardInFlight = false
            setThinking()
        }
    }

    /// One-time distillation of an attached document into a memory brief,
    /// done by the light model the moment the file is added.
    func memorize(name: String, text: String, completion: @escaping (String?) -> Void) {
        guard !apiKey.isEmpty else {
            completion(nil)
            return
        }
        let system = """
        Distill this document into a compact memory brief for supporting the \
        user in a live meeting. Output at most 20 lines, each starting with \
        "- ", each at most 15 words, in \(userLanguageName). Cover: key \
        facts and claims; numbers, prices, dates; names and roles; \
        commitments or asks; risks or weak points; and 3 likely questions \
        with their answers (as "Q → A" lines). No preamble, no headers.
        """
        chat(model: lightModel,
             system: system,
             user: "Document \"\(name)\":\n\(String(text.prefix(24000)))",
             maxTokens: 1500,
             reasoningEffort: "low",
             json: false,
             timeout: 40) { result in
            switch result {
            case .success(let content):
                completion(content.trimmingCharacters(in: .whitespacesAndNewlines))
            case .failure:
                completion(nil)
            }
        }
    }

    /// Feed one finished transcript line. Every line reaches the light model.
    func ingest(speaker: String, line: String) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        queue.async { [self] in
            guard running else { return }
            pending.append("\(speaker): \(trimmed)")
            ingestedChars += trimmed.count
            pumpTriage()
        }
    }

    // MARK: Tier 1 — light model on every line

    private func pumpTriage() {
        guard running, !triageInFlight, !pending.isEmpty else { return }
        let batchChars = pending.reduce(0) { $0 + $1.count }
        guard batchChars >= Self.minBatchChars
                || pending.contains(where: { $0.contains("?") || $0.contains("？") }) else { return }
        guard !apiKey.isEmpty else {
            status("Insights need the OpenAI API key")
            return
        }

        let newLines = pending
        pending = []
        let earlier = recentText(limit: 1800)
        recent.append(contentsOf: newLines)
        trimRecent()
        triageInFlight = true
        let gen = generation

        let system = """
        You follow a live meeting transcript for the user. The user is the \
        speaker labeled "You"; "Them" is everyone else; "Speaker" is a \
        shared microphone that could be either side — judge from content. \
        After each batch of NEW LINES reply with one JSON object:
        {"summary": [...] or null, "question": "..." or null, "deep": true or false}

        summary — the running summary of the whole meeting updated with the \
        new lines: at most 8 bullets, each at most 14 words, in \
        \(userLanguageName). Keep decisions, commitments, numbers, names, \
        open questions and the current topic; drop small talk. Use null \
        when the new lines add nothing worth recording.

        question — if the NEW LINES put a question or request to the user \
        that the user now has to answer, restate it in one short sentence \
        in \(userLanguageName). Otherwise null: not for questions the user \
        asked, rhetorical questions, or ones already answered.

        deep — true when deeper analysis would help the user right now: an \
        objection or pushback; a decision, price or commitment on the \
        table; a claim worth checking; a new topic or important turn; or \
        the user seems stuck. false for greetings, small talk, logistics, \
        filler, or when nothing has really changed.
        """
        let user = """
        Running summary:
        \(summary.isEmpty ? "(none yet)" : Self.bullets(summary))

        Earlier conversation (oldest first):
        \(earlier.isEmpty ? "(none)" : earlier)

        NEW LINES:
        \(newLines.joined(separator: "\n"))
        """
        chat(model: lightModel, system: system, user: user,
             maxTokens: 900, reasoningEffort: "minimal", json: true, timeout: 20) { [weak self] result in
            guard let self else { return }
            self.queue.async {
                guard gen == self.generation else { return }
                self.triageInFlight = false
                switch result {
                case .failure(let message):
                    self.status("Insight failed: \(message)")
                    // Don't hammer a failing API; lines keep collecting.
                    self.queue.asyncAfter(deadline: .now() + 5) {
                        guard gen == self.generation else { return }
                        self.pumpTriage()
                    }
                case .success(let content):
                    self.status("")
                    self.applyTriage(content)
                    self.pumpTriage()
                }
            }
        }
    }

    private func applyTriage(_ content: String) {
        guard let reply = Self.jsonObject(content) else { return }

        let updated = Self.strings(reply["summary"], limit: 8)
        if !updated.isEmpty, updated != summary {
            summary = updated
            onSummary?(updated)
        }

        if let question = (reply["question"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !question.isEmpty, question.lowercased() != "null" {
            let key = Self.normalized(question)
            if key != lastQuestionKey {
                lastQuestionKey = key
                let id = nextID
                nextID += 1
                asked.append((id, question))
                // Show the question right away; suggestions follow.
                onAsked?(id, question)
                questionQueue.append((id, question))
                // Stay current: if the user is being peppered, answer the
                // latest — the skipped one stays listed without suggestions.
                if questionQueue.count > 3 {
                    onAnswer?(questionQueue.removeFirst().id, [])
                }
            }
        }

        let deep = (reply["deep"] as? Bool) ?? false
        if deep || (!boardBuilt && ingestedChars >= Self.firstBoardChars) {
            boardWanted = true
        }
        pumpAnswer()
        pumpBoard()
    }

    // MARK: Tier 2 — deep model, only when asked for

    private func pumpAnswer() {
        guard running, !answerInFlight, !questionQueue.isEmpty else { return }
        let (id, question) = questionQueue.removeFirst()
        answerInFlight = true
        setThinking()
        let gen = generation
        let user = """
        TASK: answer

        \(conversationBlock())

        QUESTION PUT TO THE USER:
        \(question)
        """
        // Minimal reasoning: an answer that arrives late is no answer.
        chat(model: deepModel, system: deepSystemPrompt, user: user,
             maxTokens: 1500, reasoningEffort: "minimal", json: true, timeout: 40) { [weak self] result in
            guard let self else { return }
            self.queue.async {
                guard gen == self.generation else { return }
                self.answerInFlight = false
                self.setThinking()
                switch result {
                case .failure(let message):
                    self.status("Answer suggestions failed: \(message)")
                    self.onAnswer?(id, [])
                case .success(let content):
                    self.onAnswer?(id, Self.strings(Self.jsonObject(content)?["answers"], limit: 4))
                }
                self.pumpAnswer()
            }
        }
    }

    private func pumpBoard() {
        guard running, boardWanted, !boardInFlight else { return }
        let wait = Self.boardMinGap - Date().timeIntervalSince(lastBoardAt)
        if wait > 0 {
            guard !boardTimerArmed else { return }
            boardTimerArmed = true
            let gen = generation
            queue.asyncAfter(deadline: .now() + wait) { [weak self] in
                guard let self, gen == self.generation else { return }
                self.boardTimerArmed = false
                self.pumpBoard()
            }
            return
        }
        boardWanted = false
        boardInFlight = true
        lastBoardAt = Date()
        setThinking()
        let gen = generation
        let user = """
        TASK: board

        \(conversationBlock())

        ON THE BOARD NOW (each item with its id):
        \(boardListing())
        """
        chat(model: deepModel, system: deepSystemPrompt, user: user,
             maxTokens: 3000, reasoningEffort: "low", json: true, timeout: 60) { [weak self] result in
            guard let self else { return }
            self.queue.async {
                guard gen == self.generation else { return }
                self.boardInFlight = false
                self.setThinking()
                switch result {
                case .failure(let message):
                    self.status("Insight board failed: \(message)")
                case .success(let content):
                    if let reply = Self.jsonObject(content) {
                        self.boardBuilt = true
                        self.applyBoard(reply)
                    }
                }
                self.pumpBoard()
            }
        }
    }

    /// Adds the reply's new items and retires the ids it names.
    private func applyBoard(_ reply: [String: Any]) {
        let retire = Set(Self.ids(reply["retire"]))
        let retired = items.filter { retire.contains($0.id) }.map(\.id)
            + asked.filter { retire.contains($0.id) }.map(\.id)
        if !retired.isEmpty {
            items.removeAll { retire.contains($0.id) }
            asked.removeAll { retire.contains($0.id) }
            onRetire?(retired)
        }

        var added: [Item] = []
        for kind in Kind.allCases {
            for text in Self.strings(reply[kind.listKey], limit: 3) {
                // The model is told not to repeat itself; hold it to that.
                guard seenItemKeys.insert(Self.normalized(text)).inserted else { continue }
                added.append(Item(id: nextID, kind: kind, text: text))
                nextID += 1
            }
        }
        if !added.isEmpty {
            items.append(contentsOf: added)
            onItems?(added)
        }
    }

    /// Standing items only — retired ones are history the model needn't see.
    private func boardListing() -> String {
        var sections: [String] = []
        for kind in Kind.allCases {
            let lines = items.filter { $0.kind == kind }.map { "[\($0.id)] \($0.text)" }
            sections.append("\(kind.listKey):\n\(lines.isEmpty ? "(none)" : lines.joined(separator: "\n"))")
        }
        let askedLines = asked.map { "[\($0.id)] \($0.question)" }
        sections.append("questions put to the user:\n\(askedLines.isEmpty ? "(none)" : askedLines.joined(separator: "\n"))")
        return sections.joined(separator: "\n")
    }

    // MARK: Helpers (queue-owned state)

    private func conversationBlock() -> String {
        """
        RUNNING SUMMARY:
        \(summary.isEmpty ? "(none yet)" : Self.bullets(summary))

        RECENT CONVERSATION (oldest first):
        \(recentText(limit: Self.recentWindowChars))
        """
    }

    /// The newest already-seen lines that fit in `limit` characters.
    private func recentText(limit: Int) -> String {
        var taken: [String] = []
        var count = 0
        for line in recent.reversed() {
            count += line.count + 1
            if count > limit, !taken.isEmpty { break }
            taken.append(line)
        }
        return taken.reversed().joined(separator: "\n")
    }

    private func trimRecent() {
        var count = recent.reduce(0) { $0 + $1.count + 1 }
        while count > Self.recentWindowChars, recent.count > 1 {
            count -= recent.removeFirst().count + 1
        }
    }

    private func setThinking() {
        let now = running && (answerInFlight || boardInFlight)
        guard now != thinking else { return }
        thinking = now
        onThinking?(now)
    }

    private func status(_ message: String) {
        guard message != lastStatus else { return }
        lastStatus = message
        onStatus?(message)
    }

    private static func bullets(_ lines: [String]) -> String {
        lines.map { "- \($0)" }.joined(separator: "\n")
    }

    private static func normalized(_ text: String) -> String {
        text.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    /// A JSON list of ids, leniently: numbers or numeric strings.
    static func ids(_ value: Any?) -> [Int] {
        guard let list = value as? [Any] else { return [] }
        return list.compactMap { entry in
            if let number = entry as? NSNumber { return number.intValue }
            if let text = entry as? String {
                return Int(text.trimmingCharacters(in: CharacterSet(charactersIn: " []#")))
            }
            return nil
        }
    }

    /// Lenient: models sometimes wrap the object in a code fence or prose.
    static func jsonObject(_ content: String) -> [String: Any]? {
        guard let start = content.firstIndex(of: "{"),
              let end = content.lastIndex(of: "}"), start < end else { return nil }
        let data = Data(content[start...end].utf8)
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// A JSON list of strings (or, leniently, one newline-separated string)
    /// as clean bullet texts.
    static func strings(_ value: Any?, limit: Int) -> [String] {
        let raw: [String]
        if let list = value as? [Any] {
            raw = list.compactMap { $0 as? String }
        } else if let text = value as? String {
            raw = text.split(separator: "\n").map(String.init)
        } else {
            raw = []
        }
        return Array(raw
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " -•*\t\n")) }
            .filter { !$0.isEmpty }
            .prefix(limit))
    }

    private enum ChatResult {
        case success(String)
        case failure(String)
    }

    private func chat(model: String, system: String, user: String,
                      maxTokens: Int, reasoningEffort: String,
                      json: Bool, timeout: TimeInterval,
                      completion: @escaping (ChatResult) -> Void) {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = timeout
        var body: [String: Any] = [
            "model": model,
            "messages": [
                ["role": "system", "content": system],
                ["role": "user", "content": user],
            ],
            "max_completion_tokens": maxTokens,
            "reasoning_effort": reasoningEffort,
        ]
        if json {
            body["response_format"] = ["type": "json_object"]
        }
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)

        URLSession.shared.dataTask(with: request) { data, _, error in
            if let error {
                completion(.failure(error.localizedDescription))
                return
            }
            guard let data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                completion(.failure("unreadable response"))
                return
            }
            if let apiError = json["error"] as? [String: Any],
               let message = apiError["message"] as? String {
                completion(.failure(message))
                return
            }
            guard let choices = json["choices"] as? [[String: Any]],
                  let message = choices.first?["message"] as? [String: Any],
                  let content = message["content"] as? String,
                  !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                let finish = (json["choices"] as? [[String: Any]])?.first?["finish_reason"] as? String ?? "?"
                completion(.failure("empty content (finish_reason: \(finish))"))
                return
            }
            completion(.success(content))
        }.resume()
    }

    // MARK: Document text extraction (all local, free)

    static func extractText(from url: URL) -> String? {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }

        switch url.pathExtension.lowercased() {
        case "pdf":
            return PDFDocument(url: url)?.string
        case "png", "jpg", "jpeg", "heic", "tiff", "gif", "webp":
            return ocr(url: url)
        case "pptx":
            return officeXMLText(url: url, entryPattern: "ppt/slides/slide*.xml",
                                 textRegex: "<a:t>(.*?)</a:t>")
        case "docx":
            return officeXMLText(url: url, entryPattern: "word/document.xml",
                                 textRegex: "<w:t[^>]*>(.*?)</w:t>")
        default:
            return try? String(contentsOf: url, encoding: .utf8)
        }
    }

    /// PPTX/DOCX are zip archives of XML; stream the relevant entries
    /// through the system unzip and pull the text runs out.
    private static func officeXMLText(url: URL, entryPattern: String, textRegex: String) -> String? {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        task.arguments = ["-p", url.path, entryPattern]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = Pipe()
        do {
            try task.run()
        } catch {
            return nil
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard let xml = String(data: data, encoding: .utf8), !xml.isEmpty,
              let regex = try? NSRegularExpression(pattern: textRegex,
                                                   options: [.dotMatchesLineSeparators]) else {
            return nil
        }
        let ns = xml as NSString
        var parts: [String] = []
        regex.enumerateMatches(in: xml, range: NSRange(location: 0, length: ns.length)) { match, _, _ in
            if let match, match.numberOfRanges > 1 {
                parts.append(ns.substring(with: match.range(at: 1)))
            }
        }
        guard !parts.isEmpty else { return nil }
        return parts.joined(separator: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&#10;", with: "\n")
    }

    private static func ocr(url: URL) -> String? {
        guard let image = NSImage(contentsOf: url),
              let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return nil
        }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        let handler = VNImageRequestHandler(cgImage: cgImage)
        try? handler.perform([request])
        let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }
}
