//
//  ClickyProjectsWindow.swift
//  leanring-buddy
//
//  The window where the user sets up projects: name, goal, files, and the notes
//  Buddy keeps on how far the two of them got. All of it except choosing files
//  from disk can also be done by asking Buddy.
//

import AppKit
import SwiftUI

@MainActor
final class ClickyProjectsWindowManager {
    private var projectsWindow: NSWindow?

    func show(companionManager: CompanionManager) {
        if projectsWindow == nil {
            let newWindow = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 760, height: 560),
                styleMask: [.titled, .closable, .resizable, .miniaturizable],
                backing: .buffered, defer: false
            )
            newWindow.title = "Buddy projects"
            newWindow.minSize = NSSize(width: 640, height: 420)
            newWindow.isReleasedWhenClosed = false
            newWindow.appearance = NSAppearance(named: .darkAqua)
            newWindow.contentView = NSHostingView(rootView: ClickyProjectsView(
                companionManager: companionManager, projectStore: companionManager.projectStore
            ))
            newWindow.center()
            projectsWindow = newWindow
        }
        // Buddy has no Dock icon, so its window has to be brought forward by hand.
        NSApp.activate(ignoringOtherApps: true)
        projectsWindow?.makeKeyAndOrderFront(nil)
    }
}

private struct ClickyProjectsView: View {
    let companionManager: CompanionManager
    @ObservedObject var projectStore: ClickyProjectStore
    @State private var selectedProjectID: String?

    private var selectedProject: ClickyProject? {
        return projectStore.projects.first { $0.id == selectedProjectID } ?? projectStore.activeProject ?? projectStore.projects.first
    }

    var body: some View {
        HStack(spacing: 0) {
            projectList
                .frame(width: 210)
                .background(DS.Colors.surface1)
            if let selectedProject {
                ClickyProjectDetailView(companionManager: companionManager, projectStore: projectStore, project: selectedProject)
                    .id(selectedProject.id)
            } else {
                VStack(spacing: 10) {
                    Text("No projects yet")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundColor(DS.Colors.textPrimary)
                    Text("A project gives Buddy a goal and your files, like lecture slides, for as long as it's on.")
                        .font(.system(size: 13))
                        .foregroundColor(DS.Colors.textSecondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 320)
                    Button("New project", action: createProject)
                        .controlSize(.large)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(DS.Colors.background)
        .frame(minWidth: 640, minHeight: 420)
        .onReceive(projectStore.$projectIDToShowInWindow) { projectIDToShow in
            guard let projectIDToShow else { return }
            selectedProjectID = projectIDToShow
        }
    }

    private func createProject() {
        selectedProjectID = projectStore.createProject(name: "New project", goal: "").id
    }

    private var projectList: some View {
        VStack(alignment: .leading, spacing: 2) {
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(projectStore.projects) { project in
                        Button {
                            selectedProjectID = project.id
                        } label: {
                            HStack(spacing: 8) {
                                Text(project.name)
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundColor(DS.Colors.textPrimary)
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                                if project.id == projectStore.activeProjectID {
                                    Text("On")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundColor(DS.Colors.success)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(project.id == selectedProject?.id ? Color.white.opacity(0.1) : Color.clear)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            Button("New project", action: createProject)
                .padding(8)
        }
        .padding(8)
    }
}

private struct ClickyProjectDetailView: View {
    let companionManager: CompanionManager
    @ObservedObject var projectStore: ClickyProjectStore
    let project: ClickyProject

    @State private var nameBeingEdited: String
    @State private var goalBeingEdited: String
    @State private var loadedFiles: ClickyLoadedProjectFiles?
    @State private var isAskingToDelete = false
    @State private var isDropTarget = false
    @FocusState private var isNamingProject: Bool

    init(companionManager: CompanionManager, projectStore: ClickyProjectStore, project: ClickyProject) {
        self.companionManager = companionManager
        self.projectStore = projectStore
        self.project = project
        _nameBeingEdited = State(initialValue: project.name)
        _goalBeingEdited = State(initialValue: project.goal)
    }

    private func heading(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 13, weight: .semibold))
            .foregroundColor(DS.Colors.textPrimary)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack(spacing: 12) {
                    TextField("Name", text: $nameBeingEdited)
                        .textFieldStyle(.plain)
                        .focused($isNamingProject)
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundColor(DS.Colors.textPrimary)
                        .onChange(of: nameBeingEdited) { _, newName in
                            projectStore.updateProject(id: project.id) { $0.name = newName }
                        }
                    Toggle("Use now", isOn: Binding(
                        get: { projectStore.activeProjectID == project.id },
                        set: { projectStore.setActiveProject(id: $0 ? project.id : nil) }
                    ))
                    .toggleStyle(.switch)
                    .tint(DS.Colors.success)
                    .font(.system(size: 13))
                }

                VStack(alignment: .leading, spacing: 8) {
                    heading("Goal")
                    TextField("What do you want to get out of this? For example: understand recursion before Friday's quiz.", text: $goalBeingEdited, axis: .vertical)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13))
                        .lineLimit(2...6)
                        .padding(10)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.Colors.surface2))
                        .onChange(of: goalBeingEdited) { _, newGoal in
                            projectStore.updateProject(id: project.id) { $0.goal = newGoal }
                        }
                }

                filesSection
                focusSection
                notesSection

                Button("Delete project", role: .destructive) { isAskingToDelete = true }
                    .confirmationDialog("Delete \"\(project.name)\"?", isPresented: $isAskingToDelete) {
                        Button("Delete", role: .destructive) { projectStore.deleteProject(id: project.id) }
                    } message: {
                        Text("Its goal and notes go to the Trash. Your files stay where they are.")
                    }
            }
            .padding(24)
        }
        // A project without a name yet: its text is selected, so typing names it.
        .onAppear { DispatchQueue.main.async { isNamingProject = project.name == ClickyProjectStore.nameOfUnnamedProject } }
        // Buddy can change these too, while the window is open.
        .onChange(of: project.name) { _, newName in if newName != nameBeingEdited { nameBeingEdited = newName } }
        .onChange(of: project.goal) { _, newGoal in if newGoal != goalBeingEdited { goalBeingEdited = newGoal } }
        .task(id: project.paths) {
            loadedFiles = await companionManager.projectFiles.load(paths: project.paths)
        }
    }

    private var filesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            heading("Files")
            VStack(alignment: .leading, spacing: 0) {
                if project.paths.isEmpty {
                    Text("Drop PDFs, slides, notes or whole folders here. With one open on your screen, you can also tell Buddy \"add this to my project\".")
                        .font(.system(size: 13))
                        .foregroundColor(DS.Colors.textSecondary)
                        .padding(12)
                }
                ForEach(project.paths, id: \.self) { path in
                    HStack(spacing: 10) {
                        Image(nsImage: NSWorkspace.shared.icon(forFile: path))
                            .resizable()
                            .frame(width: 20, height: 20)
                        VStack(alignment: .leading, spacing: 1) {
                            Text((path as NSString).lastPathComponent)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundColor(DS.Colors.textPrimary)
                                .lineLimit(1)
                            Text(status(ofPath: path))
                                .font(.system(size: 12))
                                .foregroundColor(loadedFiles?.problems[path] == nil ? DS.Colors.textSecondary : DS.Colors.warningText)
                        }
                        Spacer()
                        Button("Remove") {
                            projectStore.updateProject(id: project.id) { $0.paths.removeAll { $0 == path } }
                        }
                        .controlSize(.small)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isDropTarget ? DS.Colors.surface4 : DS.Colors.surface2)
            )
            .dropDestination(for: URL.self) { droppedURLs, _ in
                let droppedPaths = droppedURLs.filter { $0.isFileURL }.map { $0.path }
                projectStore.addPaths(droppedPaths, toProject: project.id)
                return !droppedPaths.isEmpty
            } isTargeted: { isDropTarget = $0 }

            Button("Add files or folders") { chooseFiles() }
        }
    }

    private func status(ofPath path: String) -> String {
        guard let loadedFiles else { return "Reading" }
        if let problem = loadedFiles.problems[path] { return problem.prefix(1).uppercased() + problem.dropFirst() }
        if let file = loadedFiles.files.first(where: { $0.path == path }) {
            if file.isPicture { return "Picture" }
            let hasNoText = file.numberOfCharacters == 0
            return "\(file.pages.count) \(file.pageWord)\(file.pages.count == 1 ? "" : "s")" + (hasNoText ? ", scanned, so Buddy looks at it page by page" : "")
        }
        let numberOfFiles = loadedFiles.files.filter { $0.path.hasPrefix(path + "/") }.count
        return "\(numberOfFiles) file\(numberOfFiles == 1 ? "" : "s")"
    }

    private func chooseFiles() {
        let openPanel = NSOpenPanel()
        openPanel.canChooseDirectories = true
        openPanel.canChooseFiles = true
        openPanel.allowsMultipleSelection = true
        openPanel.prompt = "Add"
        guard openPanel.runModal() == .OK else { return }
        projectStore.addPaths(openPanel.urls.map { $0.path }, toProject: project.id)
    }

    /// Which files are being studied now. Only worth showing when there is a choice.
    @ViewBuilder
    private var focusSection: some View {
        if let files = loadedFiles?.files, files.count > 1 {
            let focusedPaths = Set(project.focusedPaths ?? []).intersection(files.map { $0.path })
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    heading("Focus on")
                    Spacer()
                    if !focusedPaths.isEmpty {
                        Button("Use all files") { projectStore.updateProject(id: project.id) { $0.focusedPaths = nil } }
                            .controlSize(.small)
                    }
                }
                Text(focusedPaths.isEmpty
                    ? "Buddy uses all files equally. Tick the ones you're studying now, or say \"focus on lecture 8\"."
                    : "Buddy takes your questions to be about the ticked files, and can still look in the others.")
                    .font(.system(size: 13))
                    .foregroundColor(DS.Colors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(files, id: \.path) { file in
                        Toggle(isOn: Binding(
                            get: { focusedPaths.contains(file.path) },
                            set: { isInFocus in
                                var newFocusedPaths = focusedPaths
                                if isInFocus { newFocusedPaths.insert(file.path) } else { newFocusedPaths.remove(file.path) }
                                projectStore.updateProject(id: project.id) { changedProject in
                                    changedProject.focusedPaths = newFocusedPaths.isEmpty ? nil : files.map { $0.path }.filter { newFocusedPaths.contains($0) }
                                }
                            }
                        )) {
                            Text(file.name)
                                .font(.system(size: 13))
                                .foregroundColor(DS.Colors.textPrimary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .toggleStyle(.checkbox)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.Colors.surface2))
            }
        }
    }

    private var notesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            heading("Where you left off")
            if project.notes.isEmpty {
                Text("Say \"note where we stopped\" and Buddy adds a line here. Buddy only looks at these when you ask to pick up from last time.")
                    .font(.system(size: 13))
                    .foregroundColor(DS.Colors.textSecondary)
            }
            ForEach(project.notes.reversed()) { note in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(note.date.formatted(.dateTime.month(.abbreviated).day()))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(DS.Colors.textSecondary)
                        .frame(width: 46, alignment: .leading)
                    Text(note.text)
                        .font(.system(size: 13))
                        .foregroundColor(DS.Colors.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Remove") {
                        projectStore.updateProject(id: project.id) { $0.notes.removeAll { $0.id == note.id } }
                    }
                    .controlSize(.small)
                }
            }
        }
    }
}
