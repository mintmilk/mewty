import Foundation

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

/// Saved Otty-style Workspace Recipe representing a repeatable set of shell & agent tabs.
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
}

/// Manages Workspace Recipes persisted at `~/.config/mewty/recipes/*.json`.
@MainActor
public final class RecipeStore {
    public static let shared = RecipeStore()

    public let directoryURL: URL
    public private(set) var recipes: [MewtyRecipe] = []

    public init(directoryURL: URL? = nil) {
        self.directoryURL = directoryURL ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/mewty/recipes", isDirectory: true)
        reload()
    }

    public func reload() {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            recipes = []
            return
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var loaded: [MewtyRecipe] = []
        for url in urls where url.pathExtension.lowercased() == "json" {
            if let data = try? Data(contentsOf: url),
               let recipe = try? decoder.decode(MewtyRecipe.self, from: data)
            {
                loaded.append(recipe)
            }
        }
        recipes = loaded.sorted { $0.createdAt > $1.createdAt }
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
        reload()
        return recipe
    }

    public func persist(_ recipe: MewtyRecipe) {
        try? FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let fileURL = directoryURL.appendingPathComponent("\(recipe.id).json")
        if let data = try? encoder.encode(recipe) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    public func deleteRecipe(id: String) {
        let fileURL = directoryURL.appendingPathComponent("\(id).json")
        try? FileManager.default.removeItem(at: fileURL)
        recipes.removeAll { $0.id == id }
    }
}
