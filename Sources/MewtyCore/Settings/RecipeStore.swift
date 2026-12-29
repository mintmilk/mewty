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
    private var fileURLsByRecipeID: [String: [URL]] = [:]

    public init(directoryURL: URL? = nil) {
        self.directoryURL = directoryURL ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/mewty/recipes", isDirectory: true)
        reloadInternal(notify: false)
    }

    public func reload(notify: Bool = true) {
        reloadInternal(notify: notify)
    }

    private func reloadInternal(notify: Bool) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: directoryURL.path) else {
            let changed = !recipes.isEmpty
            recipes = []
            fileURLsByRecipeID = [:]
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
        var byID: [String: MewtyRecipe] = [:]
        var urlsByID: [String: [URL]] = [:]

        let sortedURLs = urls
            .filter { $0.pathExtension.lowercased() == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        for url in sortedURLs {
            do {
                let data = try Data(contentsOf: url)
                let recipe = try decoder.decode(MewtyRecipe.self, from: data)
                urlsByID[recipe.id, default: []].append(url)
                if let existing = byID[recipe.id] {
                    if recipe.createdAt >= existing.createdAt {
                        byID[recipe.id] = recipe
                    }
                } else {
                    byID[recipe.id] = recipe
                }
            } catch {
                Self.logger.error(
                    "Failed to load recipe \(url.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)"
                )
            }
        }

        let sorted = byID.values.sorted {
            if $0.createdAt != $1.createdAt { return $0.createdAt > $1.createdAt }
            return $0.id < $1.id
        }
        fileURLsByRecipeID = urlsByID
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
            RecipeTabItem(workingDirectory: $0.workingDirectory, agentKind: $0.agentKind, title: $0.customTitle)
        }
        let recipe = MewtyRecipe(name: trimmed, tabs: items)
        persist(recipe)
        return recipe
    }

    public func persist(_ recipe: MewtyRecipe) {
        let targetURL = fileURLsByRecipeID[recipe.id]?.first ?? safeFileURL(forRecipeID: recipe.id)
        do {
            try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(recipe)
            try data.write(to: targetURL, options: .atomic)

            // Remove any duplicate sibling files previously loaded under the same recipe ID.
            if let existingURLs = fileURLsByRecipeID[recipe.id] {
                for url in existingURLs where url.standardizedFileURL != targetURL.standardizedFileURL {
                    try? FileManager.default.removeItem(at: url)
                }
            }
            fileURLsByRecipeID[recipe.id] = [targetURL]

            var updated = recipes
            updated.removeAll { $0.id == recipe.id }
            updated.append(recipe)
            updated.sort {
                if $0.createdAt != $1.createdAt { return $0.createdAt > $1.createdAt }
                return $0.id < $1.id
            }
            let changed = updated != recipes
            recipes = updated
            if changed {
                NotificationCenter.default.post(name: .mewtyRecipesDidChange, object: self)
            }
        } catch {
            Self.logger.error(
                "Failed to persist recipe \(recipe.id, privacy: .public) to \(targetURL.path, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    public func deleteRecipe(id: String) {
        let fm = FileManager.default
        var candidateURLs = fileURLsByRecipeID.removeValue(forKey: id) ?? []
        let fallbackURL = safeFileURL(forRecipeID: id)
        if !candidateURLs.contains(where: { $0.standardizedFileURL == fallbackURL.standardizedFileURL }) {
            candidateURLs.append(fallbackURL)
        }

        let baseDir = directoryURL.standardizedFileURL.path
        for fileURL in candidateURLs {
            let normalizedFile = fileURL.standardizedFileURL.path
            // Strictly enforce containment inside `directoryURL` to prevent path traversal.
            guard normalizedFile.hasPrefix(baseDir + "/") else { continue }
            if fm.fileExists(atPath: normalizedFile) {
                do {
                    try fm.removeItem(atPath: normalizedFile)
                } catch {
                    Self.logger.error(
                        "Failed to delete recipe file \(normalizedFile, privacy: .public): \(error.localizedDescription, privacy: .public)"
                    )
                }
            }
        }

        let beforeCount = recipes.count
        recipes.removeAll { $0.id == id }
        if recipes.count != beforeCount {
            NotificationCenter.default.post(name: .mewtyRecipesDidChange, object: self)
        }
    }

    private func safeFileURL(forRecipeID id: String) -> URL {
        let cleanedScalars = id.unicodeScalars.map { scalar -> Character in
            let v = scalar.value
            let isSafe = (v >= 0x30 && v <= 0x39)
                || (v >= 0x41 && v <= 0x5A)
                || (v >= 0x61 && v <= 0x7A)
                || scalar == "-" || scalar == "_"
            return isSafe ? Character(scalar) : "_"
        }
        var stem = String(cleanedScalars).trimmingCharacters(in: CharacterSet(charactersIn: "._"))
        if stem.isEmpty || stem.count > 128 {
            stem = "recipe-\(Self.fnv1aHex(id))"
        } else if stem != id {
            // Preserve uniqueness when two unsafe IDs normalize to the same stem (e.g. `a/b` vs `a_b`).
            stem = "\(stem)-\(Self.fnv1aHex(id))"
        }
        return directoryURL.appendingPathComponent("\(stem).json")
    }

    private static func fnv1aHex(_ value: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in value.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x0000_0100_0000_01b3
        }
        return String(format: "%016llx", hash)
    }
}
