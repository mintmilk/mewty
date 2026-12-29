import Darwin
import Foundation

/// Where a tab is: its working directory, and the project and branch found there.
@MainActor
final class TabLocation {
    private(set) var directory: String
    private(set) var projectName: String
    private(set) var gitBranch: String?

    /// Called when `refresh()` found something new.
    var onChange: (() -> Void)?

    private var reportedDirectory: String?
    private var refreshTask: Task<Void, Never>?

    /// Reads nothing from disk, so the project is a guess until `refresh()` is done.
    init(directory: String) {
        self.directory = directory
        projectName = AgentClassifier.projectName(for: directory, gitRoot: "")
    }

    deinit {
        refreshTask?.cancel()
    }

    /// The directory a new tab opens in: where the foreground process is, or else what the shell said last.
    func current(foregroundPID: pid_t?) -> String {
        [foregroundPID.flatMap(ProcessInspector.workingDirectory(pid:)), reportedDirectory, directory]
            .lazy
            .compactMap { $0 }
            .first(where: TerminalLaunchConfiguration.isUsableDirectory)
            ?? NSHomeDirectory()
    }

    /// Takes over a directory the shell reported. Returns whether it is another one than before.
    func report(_ path: String) -> Bool {
        reportedDirectory = path
        let changed = directory != path
        directory = path
        refresh()
        return changed
    }

    func refresh() {
        refreshTask?.cancel()
        refreshTask = Task { [weak self, directory] in
            let info = await Task.detached(priority: .utility) { ProjectInfo.read(at: directory) }.value
            guard !Task.isCancelled, let self, self.directory == directory else { return }
            if self.apply(info, at: directory) {
                self.onChange?()
            }
        }
    }

    /// Returns whether anything changed.
    func apply(_ info: ProjectInfo, at path: String) -> Bool {
        // Whatever is still being read is older than this.
        cancelRefresh()

        let changed = directory != path || projectName != info.name || gitBranch != info.gitBranch
        directory = path
        projectName = info.name
        gitBranch = info.gitBranch
        return changed
    }

    func cancelRefresh() {
        refreshTask?.cancel()
        refreshTask = nil
    }
}
