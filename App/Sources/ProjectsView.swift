import AppKit
import SwiftUI

// MARK: - Top-left Project › Meeting selector

/// Picks the active meeting — the one a session listens in and records
/// into. Projects open as submenus of their meetings; new meetings and
/// projects can be created right here. Locked while a session is running.
struct MeetingSelector: View {
    @EnvironmentObject var state: AppState
    @ObservedObject var projects: ProjectStore
    /// Switches the window to the Projects tab.
    let openProjects: () -> Void

    var body: some View {
        Menu {
            ForEach(projects.projects) { project in
                Menu(project.name.isEmpty ? "Untitled project" : project.name) {
                    ForEach(project.meetingsNewestFirst) { meeting in
                        Button {
                            projects.select(meeting: meeting.id, in: project.id)
                        } label: {
                            if meeting.id == projects.selectedMeetingID {
                                Label(meeting.title, systemImage: "checkmark")
                            } else {
                                Text(meeting.title)
                            }
                        }
                    }
                    if !project.meetings.isEmpty { Divider() }
                    Button("New Meeting") { state.newMeeting(in: project.id) }
                }
            }
            if !projects.projects.isEmpty { Divider() }
            if let project = projects.selectedProject {
                Button("New Meeting in \(project.name)") { state.newMeeting(in: project.id) }
            }
            Button("New Project…") {
                state.newProject()
                openProjects()
            }
            Button("Manage Projects…") { openProjects() }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: projects.selectedMeeting == nil ? "folder.badge.plus" : "folder")
                Text(title)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(maxWidth: 220, alignment: .leading)
        }
        .menuStyle(.button)
        .buttonStyle(.glass)
        .tint(projects.selectedMeeting == nil ? .orange : nil)
        .fixedSize()
        .disabled(!state.canChangeMeeting)
        .help(state.canChangeMeeting
              ? "Choose the meeting to listen in — its conversation is stored there"
              : "The meeting can't be changed while a session is running")
    }

    private var title: String {
        guard let project = projects.selectedProject, let meeting = projects.selectedMeeting else {
            return "Select a meeting"
        }
        return "\(project.name) › \(meeting.title)"
    }
}

// MARK: - Projects tab

/// Project management: projects with their context on the left, the
/// selected project's or meeting's details — agenda, context, and the
/// stored conversation — on the right.
struct ProjectsView: View {
    @EnvironmentObject var state: AppState
    @ObservedObject var projects: ProjectStore
    @State private var pendingDelete: ProjectStore.Focus?

    var body: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: 250)
            Divider()
            detail
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .padding(.top, 8)
        .onAppear {
            // Land on the active meeting unless something is already open.
            if projects.focus == nil,
               let project = projects.selectedProjectID, let meeting = projects.selectedMeetingID {
                projects.focus = .meeting(project: project, meeting: meeting)
            } else if projects.focus == nil, let first = projects.projects.first {
                projects.focus = .project(first.id)
            }
        }
        .confirmationDialog(
            deleteTitle,
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) { performDelete() }
            Button("Cancel", role: .cancel) { pendingDelete = nil }
        } message: {
            Text(deleteMessage)
        }
    }

    // MARK: Sidebar — projects with their meetings

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Projects")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)
                Spacer()
                Button {
                    state.newProject()
                } label: {
                    Label("New Project", systemImage: "plus")
                        .font(.caption)
                }
                .buttonStyle(.glass)
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 8)

            if projects.projects.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "folder.badge.plus")
                        .font(.system(size: 28))
                        .foregroundStyle(.tertiary)
                    Text("Create a project, then a meeting inside it. A session can only start in a meeting.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, 20)
                .padding(.top, 40)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(projects.projects) { project in
                            row(title: project.name.isEmpty ? "Untitled project" : project.name,
                                subtitle: nil,
                                symbol: "folder.fill",
                                tint: .secondary,
                                indent: 0,
                                selected: projects.focus == .project(project.id)) {
                                projects.focus = .project(project.id)
                            }
                            ForEach(project.meetingsNewestFirst) { meeting in
                                let active = meeting.id == projects.selectedMeetingID
                                row(title: meeting.title.isEmpty ? "Untitled meeting" : meeting.title,
                                    subtitle: meetingSubtitle(meeting, active: active),
                                    symbol: active ? "record.circle.fill" : "bubble.left.and.bubble.right",
                                    tint: active ? .red : .secondary,
                                    indent: 18,
                                    selected: projects.focus == .meeting(project: project.id, meeting: meeting.id)) {
                                    projects.focus = .meeting(project: project.id, meeting: meeting.id)
                                }
                            }
                            Button {
                                state.newMeeting(in: project.id)
                            } label: {
                                Label("New meeting", systemImage: "plus")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .padding(.leading, 18 + 8)
                                    .padding(.vertical, 5)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .padding(.bottom, 8)
                        }
                    }
                    .padding(.horizontal, 8)
                }
            }
        }
    }

    private func meetingSubtitle(_ meeting: Meeting, active: Bool) -> String {
        var parts: [String] = []
        if active { parts.append("Active") }
        parts.append(meeting.createdAt.formatted(date: .abbreviated, time: .omitted))
        if meeting.lineCount > 0 { parts.append("\(meeting.lineCount) lines") }
        return parts.joined(separator: " · ")
    }

    private func row(title: String, subtitle: String?, symbol: String, tint: Color,
                     indent: CGFloat, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.caption)
                    .foregroundStyle(tint)
                    .frame(width: 16)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.callout)
                        .lineLimit(1)
                    if let subtitle {
                        Text(subtitle)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.leading, indent + 8)
            .padding(.trailing, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                selected ? Color.accentColor.opacity(0.18) : Color.clear,
                in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: Detail

    @ViewBuilder
    private var detail: some View {
        switch projects.focus {
        case .project(let id):
            if let project = projects.project(id) {
                projectDetail(project)
            } else {
                placeholder
            }
        case .meeting(let projectID, let meetingID):
            if let project = projects.project(projectID),
               let meeting = projects.meeting(meetingID, in: projectID) {
                MeetingDetail(
                    projects: projects, project: project, meeting: meeting,
                    onDelete: { pendingDelete = .meeting(project: projectID, meeting: meetingID) })
            } else {
                placeholder
            }
        case nil:
            placeholder
        }
    }

    private var placeholder: some View {
        VStack(spacing: 10) {
            Image(systemName: "rectangle.stack")
                .font(.system(size: 34))
                .foregroundStyle(.tertiary)
            Text("Select a project or a meeting")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func projectDetail(_ project: Project) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("Project name", text: Binding(
                get: { projects.project(project.id)?.name ?? "" },
                set: { name in projects.updateProject(project.id) { $0.name = name } }))
                .textFieldStyle(.plain)
                .font(.system(.title2, design: .rounded).weight(.semibold))

            FieldLabel("Project context",
                       hint: "Sent to the insight models in every meeting of this project — who the client is, goals, background, terminology.")
            ContextEditor(text: Binding(
                get: { projects.project(project.id)?.context ?? "" },
                set: { context in projects.updateProject(project.id) { $0.context = context } }))
                .frame(minHeight: 140, maxHeight: 260)

            HStack {
                Text("\(project.meetings.count) meeting\(project.meetings.count == 1 ? "" : "s")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    state.newMeeting(in: project.id)
                } label: {
                    Label("New Meeting", systemImage: "plus")
                }
                .buttonStyle(.glass)
                Button(role: .destructive) {
                    pendingDelete = .project(project.id)
                } label: {
                    Label("Delete Project", systemImage: "trash")
                }
                .buttonStyle(.glass)
                .disabled(!state.canChangeMeeting && projects.selectedProjectID == project.id)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 16)
    }

    // MARK: Delete confirmation

    private var deleteTitle: String {
        switch pendingDelete {
        case .project(let id):
            return "Delete project “\(projects.project(id)?.name ?? "")”?"
        case .meeting(let projectID, let meetingID):
            return "Delete meeting “\(projects.meeting(meetingID, in: projectID)?.title ?? "")”?"
        case nil:
            return ""
        }
    }

    private var deleteMessage: String {
        switch pendingDelete {
        case .project(let id):
            let count = projects.project(id)?.meetings.count ?? 0
            return "Its \(count) meeting\(count == 1 ? "" : "s") and their stored conversations are deleted permanently."
        case .meeting:
            return "Its agenda, context and stored conversation are deleted permanently."
        case nil:
            return ""
        }
    }

    private func performDelete() {
        switch pendingDelete {
        case .project(let id):
            projects.deleteProject(id)
            projects.focus = projects.projects.first.map { .project($0.id) }
        case .meeting(let projectID, let meetingID):
            projects.deleteMeeting(meetingID, in: projectID)
            projects.focus = .project(projectID)
        case nil:
            break
        }
        pendingDelete = nil
    }
}

// MARK: - Meeting detail

private struct MeetingDetail: View {
    @EnvironmentObject var state: AppState
    @ObservedObject var projects: ProjectStore
    let project: Project
    let meeting: Meeting
    let onDelete: () -> Void

    private var isActive: Bool { projects.selectedMeetingID == meeting.id }

    private func bind(_ keyPath: WritableKeyPath<Meeting, String>) -> Binding<String> {
        Binding(
            get: { projects.meeting(meeting.id, in: project.id)?[keyPath: keyPath] ?? "" },
            set: { value in projects.updateMeeting(meeting.id, in: project.id) { $0[keyPath: keyPath] = value } })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                TextField("Meeting title", text: bind(\.title))
                    .textFieldStyle(.plain)
                    .font(.system(.title2, design: .rounded).weight(.semibold))
                if isActive {
                    Label("Active meeting", systemImage: "record.circle.fill")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.red)
                } else {
                    Button("Use This Meeting") {
                        projects.select(meeting: meeting.id, in: project.id)
                    }
                    .buttonStyle(.glass)
                    .disabled(!state.canChangeMeeting)
                    .help(state.canChangeMeeting
                          ? "Make this the meeting the next session listens in and records into"
                          : "The meeting can't be changed while a session is running")
                }
            }
            Text("\(project.name) · created \(meeting.createdAt.formatted(date: .abbreviated, time: .shortened))")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack(alignment: .top, spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    FieldLabel("Agenda", hint: "What this meeting should cover. Sent to the insight models.")
                    ContextEditor(text: bind(\.agenda))
                        .frame(height: 110)
                }
                VStack(alignment: .leading, spacing: 6) {
                    FieldLabel("Meeting context", hint: "Who's there, your goals, anything specific to this meeting. Sent to the insight models.")
                    ContextEditor(text: bind(\.context))
                        .frame(height: 110)
                }
            }

            HStack {
                FieldLabel("Conversation",
                           hint: projects.openedTranscript.isEmpty
                               ? "Stored here permanently as the meeting runs."
                               : "\(projects.openedTranscript.count) lines, stored permanently.")
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(plainTranscript, forType: .string)
                } label: {
                    Label("Copy", systemImage: "doc.on.doc")
                }
                .buttonStyle(.glass)
                .disabled(projects.openedTranscript.isEmpty)
                Button(role: .destructive, action: onDelete) {
                    Label("Delete Meeting", systemImage: "trash")
                }
                .buttonStyle(.glass)
                .disabled(isActive && !state.canChangeMeeting)
            }
            conversation
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 16)
        .task(id: meeting.id) {
            projects.openTranscript(for: meeting.id)
        }
    }

    private var entries: [TranscriptEntry] {
        projects.openedMeetingID == meeting.id ? projects.openedTranscript : []
    }

    private var plainTranscript: String {
        entries.map { entry in
            "[\(entry.date.formatted(date: .omitted, time: .shortened))] \(entry.speaker == .you ? "You" : "Them"): \(entry.text)"
        }.joined(separator: "\n")
    }

    @ViewBuilder
    private var conversation: some View {
        if entries.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "waveform.and.mic")
                    .font(.system(size: 26))
                    .foregroundStyle(.quaternary)
                Text(isActive
                     ? "Nothing recorded yet — press Start and the conversation is kept here"
                     : "Nothing recorded in this meeting yet")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 7) {
                        ForEach(entries) { entry in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(entry.date, style: .time)
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.tertiary)
                                    .frame(width: 58, alignment: .leading)
                                Circle()
                                    .fill(entry.speaker == .them ? Color.blue : Color.green)
                                    .frame(width: 6, height: 6)
                                Text(entry.text)
                                    .font(.callout)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .id(entry.id)
                        }
                    }
                    .padding(12)
                }
                .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
                .onAppear {
                    if let last = entries.last { proxy.scrollTo(last.id, anchor: .bottom) }
                }
                .onChange(of: entries.last?.id) { _, id in
                    if let id { proxy.scrollTo(id, anchor: .bottom) }
                }
            }
        }
    }
}

// MARK: - Shared bits

private struct FieldLabel: View {
    let title: String
    let hint: String

    init(_ title: String, hint: String) {
        self.title = title
        self.hint = hint
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            Text(hint)
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct ContextEditor: View {
    @Binding var text: String

    var body: some View {
        TextEditor(text: $text)
            .font(.callout)
            .scrollContentBackground(.hidden)
            .padding(8)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 12))
    }
}
