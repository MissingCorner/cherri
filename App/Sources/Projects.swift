import AppKit
import Combine
import Foundation

/// Projects group meetings. A project carries context shared by all its
/// meetings; a meeting carries its own agenda and context, and permanently
/// keeps the conversation recorded while it was the active meeting.

struct Meeting: Codable, Identifiable, Equatable {
    var id = UUID()
    var title: String
    var agenda = ""
    var context = ""
    var createdAt = Date()
    /// Last time a session was started in this meeting.
    var lastSessionAt: Date?
    /// Stored conversation lines (the lines themselves live in their own file).
    var lineCount = 0
}

struct Project: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var context = ""
    var createdAt = Date()
    var meetings: [Meeting] = []

    /// Newest first — how every list in the app shows them.
    var meetingsNewestFirst: [Meeting] {
        meetings.sorted { $0.createdAt > $1.createdAt }
    }
}

/// One stored line of a meeting's conversation.
struct TranscriptEntry: Codable, Identifiable, Equatable {
    enum Speaker: String, Codable { case them, you }
    var id = UUID()
    let date: Date
    let speaker: Speaker
    let text: String
    /// The interpreter's translated text rather than the original speech.
    let translated: Bool
}

/// Projects, meetings and stored conversations, persisted under
/// `~/Library/Application Support/Cherri`:
///   projects.json               projects, meetings, and the active selection
///   transcripts/<meeting>.jsonl one JSON line per stored conversation line,
///                               append-only so a crash never loses history
@MainActor
final class ProjectStore: ObservableObject {

    /// What the Projects tab is showing (UI state, not persisted).
    enum Focus: Hashable {
        case project(UUID)
        case meeting(project: UUID, meeting: UUID)
    }

    @Published private(set) var projects: [Project] = []
    /// The active meeting — the one a session records into.
    @Published private(set) var selectedProjectID: UUID?
    @Published private(set) var selectedMeetingID: UUID?
    @Published var focus: Focus?
    /// Stored conversation of the meeting opened in the Projects tab.
    @Published private(set) var openedTranscript: [TranscriptEntry] = []
    private(set) var openedMeetingID: UUID?

    private struct Snapshot: Codable {
        var projects: [Project]
        var selectedProjectID: UUID?
        var selectedMeetingID: UUID?
    }

    private let directory: URL
    private var indexURL: URL { directory.appendingPathComponent("projects.json") }
    private var transcriptsURL: URL { directory.appendingPathComponent("transcripts", isDirectory: true) }
    private var pendingSave: DispatchWorkItem?
    /// Serializes all transcript file access off the main thread.
    private let transcriptQueue = DispatchQueue(label: "cherri.transcripts")
    private var terminationObserver: NSObjectProtocol?

    init(directory: URL? = nil) {
        self.directory = directory
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Cherri", isDirectory: true)
        try? FileManager.default.createDirectory(at: transcriptsURL, withIntermediateDirectories: true)
        load()
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.flush() }
        }
    }

    // MARK: Lookup

    var selectedProject: Project? {
        projects.first { $0.id == selectedProjectID }
    }

    var selectedMeeting: Meeting? {
        selectedProject?.meetings.first { $0.id == selectedMeetingID }
    }

    func project(_ id: UUID) -> Project? {
        projects.first { $0.id == id }
    }

    func meeting(_ id: UUID, in projectID: UUID) -> Meeting? {
        project(projectID)?.meetings.first { $0.id == id }
    }

    // MARK: Selection

    func select(meeting meetingID: UUID, in projectID: UUID) {
        guard meeting(meetingID, in: projectID) != nil else { return }
        selectedProjectID = projectID
        selectedMeetingID = meetingID
        scheduleSave()
    }

    // MARK: Editing

    @discardableResult
    func addProject(name: String) -> Project {
        let project = Project(name: name)
        projects.append(project)
        scheduleSave()
        return project
    }

    @discardableResult
    func addMeeting(to projectID: UUID, title: String? = nil, context: String = "") -> Meeting? {
        guard let index = projects.firstIndex(where: { $0.id == projectID }) else { return nil }
        let meeting = Meeting(title: title ?? Self.defaultMeetingTitle(), context: context)
        projects[index].meetings.append(meeting)
        scheduleSave()
        return meeting
    }

    func updateProject(_ id: UUID, _ change: (inout Project) -> Void) {
        guard let index = projects.firstIndex(where: { $0.id == id }) else { return }
        change(&projects[index])
        scheduleSave()
    }

    func updateMeeting(_ id: UUID, in projectID: UUID, _ change: (inout Meeting) -> Void) {
        guard let projectIndex = projects.firstIndex(where: { $0.id == projectID }),
              let index = projects[projectIndex].meetings.firstIndex(where: { $0.id == id }) else { return }
        change(&projects[projectIndex].meetings[index])
        scheduleSave()
    }

    /// Deletes the meeting and its stored conversation, permanently.
    func deleteMeeting(_ id: UUID, in projectID: UUID) {
        guard let projectIndex = projects.firstIndex(where: { $0.id == projectID }) else { return }
        projects[projectIndex].meetings.removeAll { $0.id == id }
        forget(meetingIDs: [id])
        scheduleSave()
    }

    /// Deletes the project with all its meetings and their conversations.
    func deleteProject(_ id: UUID) {
        guard let project = project(id) else { return }
        projects.removeAll { $0.id == id }
        if selectedProjectID == id { selectedProjectID = nil }
        forget(meetingIDs: project.meetings.map(\.id))
        scheduleSave()
    }

    private func forget(meetingIDs: [UUID]) {
        for id in meetingIDs {
            if selectedMeetingID == id {
                selectedMeetingID = nil
                selectedProjectID = nil
            }
            if openedMeetingID == id {
                openedMeetingID = nil
                openedTranscript = []
            }
            let url = transcriptURL(for: id)
            transcriptQueue.async { try? FileManager.default.removeItem(at: url) }
        }
    }

    // MARK: Stored conversation

    /// Appends one line to the meeting's permanent conversation.
    func appendTranscript(_ entry: TranscriptEntry, to meetingID: UUID) {
        guard let projectIndex = projects.firstIndex(where: { $0.meetings.contains { $0.id == meetingID } }),
              let index = projects[projectIndex].meetings.firstIndex(where: { $0.id == meetingID }) else { return }
        projects[projectIndex].meetings[index].lineCount += 1
        if openedMeetingID == meetingID {
            openedTranscript.append(entry)
        }
        scheduleSave()

        let url = transcriptURL(for: meetingID)
        transcriptQueue.async {
            guard var data = try? Self.lineEncoder.encode(entry) else { return }
            data.append(0x0A)
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    /// The whole stored conversation, oldest first.
    func transcript(for meetingID: UUID) -> [TranscriptEntry] {
        let url = transcriptURL(for: meetingID)
        return transcriptQueue.sync { Self.readTranscript(at: url) }
    }

    /// Loads a meeting's conversation for the Projects tab; lines recorded
    /// while it stays open are appended live.
    func openTranscript(for meetingID: UUID) {
        openedMeetingID = meetingID
        openedTranscript = transcript(for: meetingID)
    }

    func markSessionStarted(meeting meetingID: UUID, in projectID: UUID) {
        updateMeeting(meetingID, in: projectID) { $0.lastSessionAt = Date() }
    }

    // MARK: Persistence

    private func transcriptURL(for meetingID: UUID) -> URL {
        transcriptsURL.appendingPathComponent("\(meetingID.uuidString).jsonl")
    }

    private static let lineEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    private nonisolated static func readTranscript(at url: URL) -> [TranscriptEntry] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        // A torn last line (crash mid-write) is skipped, not fatal.
        return data.split(separator: 0x0A).compactMap { try? decoder.decode(TranscriptEntry.self, from: $0) }
    }

    private func load() {
        guard let data = try? Data(contentsOf: indexURL),
              let snapshot = try? Self.decoder.decode(Snapshot.self, from: data) else { return }
        projects = snapshot.projects
        if let projectID = snapshot.selectedProjectID, let meetingID = snapshot.selectedMeetingID,
           meeting(meetingID, in: projectID) != nil {
            selectedProjectID = projectID
            selectedMeetingID = meetingID
        }
    }

    private func scheduleSave() {
        pendingSave?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.saveNow() }
        }
        pendingSave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    private func saveNow() {
        pendingSave?.cancel()
        pendingSave = nil
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let snapshot = Snapshot(
            projects: projects,
            selectedProjectID: selectedProjectID,
            selectedMeetingID: selectedMeetingID)
        guard let data = try? encoder.encode(snapshot) else { return }
        try? data.write(to: indexURL, options: .atomic)
    }

    /// Writes everything out now (on quit; also used by tests).
    func flush() {
        saveNow()
        transcriptQueue.sync {}
    }

    private static func defaultMeetingTitle() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "d MMM yyyy, HH:mm"
        return "Meeting · \(formatter.string(from: Date()))"
    }
}
