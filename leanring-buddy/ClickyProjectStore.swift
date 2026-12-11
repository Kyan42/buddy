//
//  ClickyProjectStore.swift
//  leanring-buddy
//
//  Projects: something the user is working on over many conversations, with a
//  goal, the files that belong to it, and short notes on how far they got. While
//  a project is on, Buddy knows all of that (see ClickyProjectFiles for the
//  files themselves).
//
//  One JSON file per project in ~/.claude/buddy-projects. Files are remembered
//  by path and never copied. Tested by tools/project_test.swift.
//

import Combine
import Foundation

nonisolated struct ClickyProjectNote: Codable, Equatable, Sendable, Identifiable {
    var id = UUID()
    var date: Date
    var text: String
}

nonisolated struct ClickyProject: Codable, Equatable, Sendable, Identifiable {
    /// Short, because Claude writes it in tags.
    let id: String
    var name: String
    /// What the user wants to get out of it.
    var goal: String
    /// Files and folders, as absolute paths.
    var paths: [String] = []
    /// The files being studied now, as absolute paths. Nil or empty: all of them.
    var focusedPaths: [String]?
    /// Where the two of them got to, oldest first. Only what the user asked to
    /// have written down, and only shown to Claude when they want to go back to it.
    var notes: [ClickyProjectNote] = []
    var createdAt: Date
}

@MainActor
final class ClickyProjectStore: ObservableObject {
    @Published private(set) var projects: [ClickyProject] = []
    /// The project that is on, if any.
    @Published private(set) var activeProjectID: String?
    /// The one the projects window should show next.
    @Published var projectIDToShowInWindow: String?

    private let directoryURL: URL
    private let userDefaults: UserDefaults
    private static let activeProjectKey = "activeProjectID"
    private static let lastUsedProjectKey = "lastUsedProjectID"
    static let nameOfUnnamedProject = "New project"
    static let maximumNotesPerProject = 60
    private static let maximumNoteLength = 300

    init(
        directoryURL: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/buddy-projects"),
        userDefaults: UserDefaults = .standard
    ) {
        self.directoryURL = directoryURL
        self.userDefaults = userDefaults
        let projectFileURLs = (try? FileManager.default.contentsOfDirectory(at: directoryURL, includingPropertiesForKeys: nil)) ?? []
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        projects = projectFileURLs.filter { $0.pathExtension == "json" }
            .compactMap { try? decoder.decode(ClickyProject.self, from: Data(contentsOf: $0)) }
            .sorted { $0.createdAt < $1.createdAt }
        let savedActiveProjectID = userDefaults.string(forKey: Self.activeProjectKey)
        activeProjectID = projects.contains { $0.id == savedActiveProjectID } ? savedActiveProjectID : nil
    }

    var activeProject: ClickyProject? {
        return projects.first { $0.id == activeProjectID }
    }

    /// Finds what Claude or the user meant: an id, or a name in any case.
    func project(matching idOrName: String) -> ClickyProject? {
        let wanted = idOrName.trimmingCharacters(in: .whitespaces).lowercased()
        return projects.first { $0.id.lowercased() == wanted } ?? projects.first { $0.name.lowercased() == wanted }
    }

    @discardableResult
    func createProject(name: String, goal: String) -> ClickyProject {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var newID: String
        repeat {
            newID = "p" + String(UUID().uuidString.prefix(4)).lowercased()
        } while projects.contains { $0.id == newID }
        let newProject = ClickyProject(
            id: newID, name: trimmedName.isEmpty ? Self.nameOfUnnamedProject : String(trimmedName.prefix(80)),
            goal: goal.trimmingCharacters(in: .whitespacesAndNewlines), createdAt: Date()
        )
        projects.append(newProject)
        save(newProject)
        return newProject
    }

    func setActiveProject(id: String?) {
        let newActiveProjectID = projects.contains { $0.id == id } ? id : nil
        guard newActiveProjectID != activeProjectID else { return }
        activeProjectID = newActiveProjectID
        userDefaults.set(newActiveProjectID, forKey: Self.activeProjectKey)
        if let newActiveProjectID { userDefaults.set(newActiveProjectID, forKey: Self.lastUsedProjectKey) }
    }

    /// What the panel shows, also while projects are off.
    var activeOrLastUsedProject: ClickyProject? {
        let lastUsedProjectID = userDefaults.string(forKey: Self.lastUsedProjectKey)
        return activeProject ?? projects.first { $0.id == lastUsedProjectID } ?? projects.last
    }

    /// The panel's switch: off is no project, on is the one used last.
    func setProjectsOn(_ shouldBeOn: Bool) {
        let projectToUse = activeOrLastUsedProject
        // Remembered here too, for a project that was turned on before this key existed.
        if let projectToUse { userDefaults.set(projectToUse.id, forKey: Self.lastUsedProjectKey) }
        setActiveProject(id: shouldBeOn ? projectToUse?.id : nil)
    }

    func updateProject(id: String, change: (inout ClickyProject) -> Void) {
        guard let projectIndex = projects.firstIndex(where: { $0.id == id }) else { return }
        var changedProject = projects[projectIndex]
        change(&changedProject)
        guard changedProject != projects[projectIndex] else { return }
        projects[projectIndex] = changedProject
        save(changedProject)
    }

    func addPaths(_ newPaths: [String], toProject id: String) {
        updateProject(id: id) { project in
            for newPath in newPaths where !project.paths.contains(newPath) { project.paths.append(newPath) }
        }
    }

    func addNote(_ noteText: String, toProject id: String) {
        let singleLine = noteText.split(whereSeparator: { $0.isNewline }).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        guard !singleLine.isEmpty else { return }
        updateProject(id: id) { project in
            project.notes.append(ClickyProjectNote(date: Date(), text: String(singleLine.prefix(Self.maximumNoteLength))))
            if project.notes.count > Self.maximumNotesPerProject {
                project.notes.removeFirst(project.notes.count - Self.maximumNotesPerProject)
            }
        }
    }

    /// Moves the project's own file to the Trash. The user's files stay where they are.
    func deleteProject(id: String) {
        guard let projectIndex = projects.firstIndex(where: { $0.id == id }) else { return }
        try? FileManager.default.trashItem(at: fileURL(forProjectID: id), resultingItemURL: nil)
        projects.remove(at: projectIndex)
        if activeProjectID == id { setActiveProject(id: nil) }
    }

    private func fileURL(forProjectID id: String) -> URL {
        return directoryURL.appendingPathComponent("\(id).json")
    }

    private func save(_ project: ClickyProject) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        do {
            try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try encoder.encode(project).write(to: fileURL(forProjectID: project.id), options: .atomic)
        } catch {
            print("⚠️ Could not save project \(project.id): \(error)")
        }
    }
}
