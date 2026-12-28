import Foundation
import OSLog

public extension Notification.Name {
    static let mewtyRecipesDidChange = Notification.Name("dev.mewty.recipesDidChange")
}

/// A single tab entry captured inside a reusable Workspace Recipe.
public struct RecipeTabItem: Codable, Equatable, Sendable {
    public var workingDirectory: String
    public var agentKind: String
    public var title: String?

    public init(workingDirectory: String, agentKind: AgentKind = .shell, title: String? = nil) {
        self.workingDirectory = workingDirectory
        self.agentKind = agentKind.rawValue
        self.title = title
    }

    public var resolvedAgentKind: AgentKind {
        AgentKind(rawValue: agentKind) ?? .shell
    }

    public func makeLaunchProfile() -> TabLaunchProfile {
        let kind = resolvedAgentKind
        return TabLaunchProfile(
            agentKind: kind,
            command: kind.cliName,
            workingDirectory: workingDirectory,
            titleOverride: title
        )
    }
}

/// Saved Workspace Recipe representing a repeatable set of shell & agent tabs.
public struct MewtyRecipe: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public var name: String
    public var tabs: [RecipeTabItem]
    public var createdAt: Date

    public init(
        id: String = UUID().uuidString,
        name: String,
        tabs: [RecipeTabItem],
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.tabs = tabs
        self.createdAt = createdAt
    }

    public var summary: String {
        let count = tabs.count
        let agents = tabs.compactMap { $0.resolvedAgentKind == .shell ? nil : $0.resolvedAgentKind.displayName }
        let suffix = agents.isEmpty ? "shell" : Array(Set(agents)).sorted().joined(separator: ", ")
        return "\(count) \(count == 1 ? "tab" : "tabs") · \(suffix)"
    }

    /// Canonical 2-tab starter recipe launching a coding agent alongside a companion shell tab.
    public static func agentShellStarter(agent: AgentKind, workingDirectory: String) -> MewtyRecipe {
        MewtyRecipe(
            name: "Agent + Shell",
            tabs: [
                RecipeTabItem(workingDirectory: workingDirectory, agentKind: agent),
                RecipeTabItem(workingDirectory: workingDirectory, agentKind: .shell),
            ]
        )
    }
}

/// Manages Workspace Recipes persisted at `~/.config/mewty/recipes/*.json`.
@MainActor
public final class RecipeStore {
    public static let shared = RecipeStore()

    private static let logger = Logger(subsystem: "dev.mewty.terminal", category: "RecipeStore")

    public let directoryURL: URL
    public private(set) var recipes: [MewtyRecipe] = []

    public init(directoryURL: URL? = nil) {
        self.directoryURL = directoryURL ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/mewty/recipes", isDirectory: true)
        reloadInternal(notify: false)
    }

    public func reload() {
        reloadInternal(notify: true)
    }

    private func reloadInternal(notify: Bool) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: directoryURL.path) else {
            let changed = !recipes.isEmpty
            recipes = []
            if notify && changed {
                NotificationCenter.default.post(name: .mewtyRecipesDidChange, object: self)
            }
            return
        }

        let urls: [URL]
        do {
            urls = try fm.contentsOfDirectory(
                at: directoryURL,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            )
        } catch {
            Self.logger.error(
                "Failed to list recipes directory \(self.directoryURL.path, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
            return
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var loaded: [MewtyRecipe] = []
        for url in urls where url.pathExtension.lowercased() == "json" {
            do {
                let data = try Data(contentsOf: url)
                let recipe = try decoder.decode(MewtyRecipe.self, from: data)
                loaded.append(recipe)
            } catch {
                Self.logger.error(
                    "Failed to load recipe \(url.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)"
                )
            }
        }

        let sorted = loaded.sorted { $0.createdAt > $1.createdAt }
        let changed = sorted != recipes
        recipes = sorted
        if notify && changed {
            NotificationCenter.default.post(name: .mewtyRecipesDidChange, object: self)
        }
    }

    @discardableResult
    public func saveRecipe(name: String, snapshots: [TabSnapshot]) -> MewtyRecipe? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !snapshots.isEmpty else { return nil }
        let items = snapshots.map {
            RecipeTabItem(workingDirectory: $0.workingDirectory, agentKind: $0.agentKind)
        }
        let recipe = MewtyRecipe(name: trimmed, tabs: items)
        persist(recipe)
        recipes.removeAll { $0.id == recipe.id }
        recipes.append(recipe)
        recipes.sort { $0.createdAt > $1.createdAt }
        NotificationCenter.default.post(name: .mewtyRecipesDidChange, object: self)
        return recipe
    }

    public func persist(_ recipe: MewtyRecipe) {
        let fileURL = directoryURL.appendingPathComponent("\(recipe.id).json")
        do {
            try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(recipe)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            Self.logger.error(
                "Failed to persist recipe \(recipe.id, privacy: .public) to \(fileURL.path, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    public func deleteRecipe(id: String) {
        let fileURL = directoryURL.appendingPathComponent("\(id).json")
        let fm = FileManager.default
        if fm.fileExists(atPath: fileURL.path) {
            do {
                try fm.removeItem(at: fileURL)
            } catch {
                Self.logger.error(
                    "Failed to delete recipe file \(fileURL.path, privacy: .public): \(error.localizedDescription, privacy: .public)"
                )
            }
        }
        let beforeCount = recipes.count
        recipes.removeAll { $0.id == id }
        if recipes.count != beforeCount {
            NotificationCenter.default.post(name: .mewtyRecipesDidChange, object: self)
        }
    }
}
