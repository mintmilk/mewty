import AppKit
import Darwin
import Foundation
import Testing
@testable import MewtyCore

@Suite("Directory Display Name & SSH Connection Detection")
struct SSHClassifierTests {
    @Test("PathUtils.directoryDisplayName formats home, root, leaf directories, and trailing spaces")
    func directoryDisplayNameFormatting() {
        let home = "/Users/tester"
        #expect(PathUtils.directoryDisplayName("/Users/tester", homeDirectory: home) == "~")
        #expect(PathUtils.directoryDisplayName("/Users/tester/", homeDirectory: home) == "~")
        #expect(PathUtils.directoryDisplayName("/", homeDirectory: home) == "/")
        #expect(PathUtils.directoryDisplayName("", homeDirectory: home) == "~")
        #expect(PathUtils.directoryDisplayName("/Users/tester/dev/mewty/Sources/MewtyCore", homeDirectory: home) == "MewtyCore")
        #expect(PathUtils.directoryDisplayName("/Users/tester2/project", homeDirectory: home) == "project")
        #expect(PathUtils.directoryDisplayName("/tmp/my folder ", homeDirectory: home) == "my folder ")
    }

    @Test("SSHClassifier recognizes ssh/slogin binaries and ignores SSH helper tools")
    func recognizesOnlySSHClientBinaries() {
        #expect(SSHClassifier.isSSHProcess(executablePath: "/usr/bin/ssh", processName: "ssh") == true)
        #expect(SSHClassifier.isSSHProcess(executablePath: "/opt/homebrew/bin/ssh", processName: "ssh") == true)
        #expect(SSHClassifier.isSSHProcess(executablePath: "/usr/bin/slogin", processName: "slogin") == true)
        #expect(SSHClassifier.isSSHProcess(executablePath: nil, processName: "ssh") == true)

        #expect(SSHClassifier.isSSHProcess(executablePath: "/usr/bin/ssh-agent", processName: "ssh-agent") == false)
        #expect(SSHClassifier.isSSHProcess(executablePath: "/usr/bin/ssh-add", processName: "ssh-add") == false)
        #expect(SSHClassifier.isSSHProcess(executablePath: "/usr/bin/ssh-keygen", processName: "ssh-keygen") == false)
        #expect(SSHClassifier.isSSHProcess(executablePath: "/usr/bin/scp", processName: "scp") == false)
        #expect(SSHClassifier.isSSHProcess(executablePath: "/usr/bin/sftp", processName: "sftp") == false)
        #expect(SSHClassifier.isSSHProcess(executablePath: "/usr/sbin/sshd", processName: "sshd") == false)
        #expect(SSHClassifier.isSSHProcess(executablePath: "/bin/zsh", processName: "-zsh") == false)
    }

    @Test("SSHClassifier parses OpenSSH flags, attached values, jump hosts, URIs, IPv6, and stops before remote commands")
    func parsesOpenSSHArguments() {
        // Basic alias / hostname
        #expect(
            SSHClassifier.parseConnection(arguments: ["ssh", "prod-api"])
                == SSHConnectionInfo(host: "prod-api")
        )

        // user@host and multi-@ enterprise login (splits on last @)
        #expect(
            SSHClassifier.parseConnection(arguments: ["ssh", "deploy@prod-web-01"])
                == SSHConnectionInfo(host: "prod-web-01", user: "deploy")
        )
        #expect(
            SSHClassifier.parseConnection(arguments: ["ssh", "alice@corp.com@bastion.internal"])
                == SSHConnectionInfo(host: "bastion.internal", user: "alice@corp.com")
        )

        // Value-taking options (separate and attached) + clustered boolean flags + remote command
        #expect(
            SSHClassifier.parseConnection(arguments: [
                "/usr/bin/ssh", "-ttA", "-J", "jump1,jump2", "-i", "~/.ssh/id_ed25519",
                "-p", "2222", "-l", "ops", "db-primary", "tail", "-f", "/var/log/app.log",
            ]) == SSHConnectionInfo(host: "db-primary", user: "ops", port: 2222)
        )
        #expect(
            SSHClassifier.parseConnection(arguments: [
                "ssh", "-4Cp2200", "-ladmin", "-oStrictHostKeyChecking=no", "edge-01",
            ]) == SSHConnectionInfo(host: "edge-01", user: "admin", port: 2200)
        )

        // -o User=... / -o Port=... fallback and `--` terminator
        #expect(
            SSHClassifier.parseConnection(arguments: [
                "ssh", "-o", "User=ci-bot", "-o", "Port 2202", "--", "runner.local",
            ]) == SSHConnectionInfo(host: "runner.local", user: "ci-bot", port: 2202)
        )

        // Tunnel (-N -L ...) still identifies the target server
        #expect(
            SSHClassifier.parseConnection(arguments: [
                "ssh", "-N", "-L", "5432:127.0.0.1:5432", "staging-db",
            ]) == SSHConnectionInfo(host: "staging-db")
        )

        // ssh:// URI with user, fingerprint param, port, path, and IPv6
        #expect(
            SSHClassifier.parseConnection(arguments: ["ssh", "ssh://deploy;fp=abc@app.example.com:2222/ignored"])
                == SSHConnectionInfo(host: "app.example.com", user: "deploy", port: 2222)
        )
        #expect(
            SSHClassifier.parseConnection(arguments: ["ssh", "ssh://root@[2001:db8::1]:2200"])
                == SSHConnectionInfo(host: "2001:db8::1", user: "root", port: 2200)
        )
        #expect(
            SSHClassifier.parseConnection(arguments: ["ssh", "[::1]"])
                == SSHConnectionInfo(host: "::1")
        )
    }

    @Test("SSHClassifier rejects utility modes (-V/-G/-Q/-O), ProxyJump forwarders (-W), and missing hosts")
    func rejectsNonSessionInvocations() {
        #expect(SSHClassifier.parseConnection(arguments: ["ssh"]) == nil)
        #expect(SSHClassifier.parseConnection(arguments: ["ssh", "-V"]) == nil)
        #expect(SSHClassifier.parseConnection(arguments: ["ssh", "-G", "prod-api"]) == nil)
        #expect(SSHClassifier.parseConnection(arguments: ["ssh", "-Q", "cipher"]) == nil)
        #expect(SSHClassifier.parseConnection(arguments: ["ssh", "-O", "exit", "prod-api"]) == nil)
        #expect(SSHClassifier.parseConnection(arguments: ["ssh", "-l", "deploy", "-W", "[prod-api]:22", "bastion"]) == nil)
        #expect(SSHClassifier.parseConnection(arguments: ["ssh", "-p"]) == nil)
        #expect(SSHClassifier.parseConnection(arguments: ["ssh", "deploy@"]) == nil)
        #expect(SSHClassifier.parseConnection(arguments: ["ssh", "ssh://"]) == nil)
    }
}

@Suite("Directory Title & SSH UI Integration")
@MainActor
struct SSHAndDirectoryUITests {
    private func makeIsolatedSettings() throws -> (settings: MewtySettings, tempDir: URL) {
        let tempDir = try makeTemporaryDirectory()
        let settings = MewtySettings(configFileURL: tempDir.appendingPathComponent("settings.json"))
        return (settings, tempDir)
    }

    @Test("TerminalSession shows current subdirectory for plain shell, switches to SSH host, and restores on exit")
    func terminalSessionDirectoryAndSSHLifecycle() throws {
        let repoRoot = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: repoRoot) }
        try FileManager.default.createDirectory(at: repoRoot.appendingPathComponent(".git"), withIntermediateDirectories: true)
        let subDir = repoRoot.appendingPathComponent("Sources/FeatureA", isDirectory: true)
        let otherDir = repoRoot.appendingPathComponent("Sources/FeatureB", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: otherDir, withIntermediateDirectories: true)

        let (settings, settingsDir) = try makeIsolatedSettings()
        defer { try? FileManager.default.removeItem(at: settingsDir) }

        let session = TerminalSession(
            profile: TabLaunchProfile(agentKind: .shell, command: "/bin/cat", workingDirectory: subDir.path),
            settings: settings
        )
        defer { session.terminate() }

        // Plain shell displays the actual working directory name, not the Git repo root name.
        #expect(session.displayTitle == "FeatureA")
        session.terminalDidChangeWorkingDirectory(otherDir.path)
        #expect(session.displayTitle == "FeatureB")

        // Entering SSH updates sshConnection & displayTitle to the SSH hostname.
        let sshInfo = SSHConnectionInfo(host: "prod-api", user: "deploy", port: 2222)
        let sshInspection = ForegroundInspection(
            foregroundPID: 4242,
            workingDirectory: otherDir.path,
            detectedAgent: nil,
            agentPID: nil,
            sshConnection: sshInfo,
            sshPID: 4242,
            foregroundProcess: ProcessDescriptor(
                pid: 4242,
                executablePath: "/usr/bin/ssh",
                processName: "ssh",
                arguments: ["ssh", "-p", "2222", "deploy@prod-api"]
            )
        )
        session.applyForegroundInspection(
            ForegroundProbe.Result(
                inspection: sshInspection,
                isWatchedAgentAlive: false,
                workingDirectory: otherDir.path,
                project: ProjectInfo(name: repoRoot.lastPathComponent, gitBranch: "main"),
                discoveredTranscriptPath: nil,
                didAttemptTranscriptDiscovery: false,
                probeEpoch: session.probeEpoch,
                isWatchedSSHAlive: true,
                probedForegroundPID: 4242
            ),
            triggeredByCommandFinished: false
        )
        #expect(session.sshConnection == sshInfo)
        #expect(session.displayTitle == "prod-api")

        // Custom title still takes precedence over SSH host.
        session.setCustomTitle("Primary Cluster")
        #expect(session.displayTitle == "Primary Cluster")
        session.setCustomTitle(nil)
        #expect(session.displayTitle == "prod-api")

        // SSH host also takes precedence over allowProgramsToSetTitle OSC titles while connected.
        settings.update { $0.allowProgramsToSetTitle = true }
        session.terminalDidChangeTitle("ubuntu@ip-10-0-1-2: /var/log")
        #expect(session.displayTitle == "prod-api")
        settings.update { $0.allowProgramsToSetTitle = false }

        // Exiting SSH restores the local working directory display name.
        let shellInspection = ForegroundInspection(
            foregroundPID: 1001,
            workingDirectory: otherDir.path,
            detectedAgent: nil,
            agentPID: nil,
            sshConnection: nil,
            sshPID: nil,
            foregroundProcess: ProcessDescriptor(pid: 1001, executablePath: "/bin/zsh", processName: "-zsh")
        )
        session.applyForegroundInspection(
            ForegroundProbe.Result(
                inspection: shellInspection,
                isWatchedAgentAlive: false,
                workingDirectory: otherDir.path,
                project: ProjectInfo(name: repoRoot.lastPathComponent, gitBranch: "main"),
                discoveredTranscriptPath: nil,
                didAttemptTranscriptDiscovery: false,
                probeEpoch: session.probeEpoch,
                isWatchedSSHAlive: false,
                probedForegroundPID: 1001
            ),
            triggeredByCommandFinished: true
        )
        #expect(session.sshConnection == nil)
        #expect(session.displayTitle == "FeatureB")
    }

    @Test("TabRowView, StageHeaderView, QuickSwitcher, CloseConfirmation, and TabGroup integrate SSH icon and hostname")
    func uiIntegrationForSSHAndDirectoryTabs() throws {
        let (settings, tempDir) = try makeIsolatedSettings()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = TabStore(settings: settings) { StubSession(profile: $0) }
        let localTab = store.createTab(profile: .shell(workingDirectory: "/work/mewty/Sources/MewtyCore")) as! StubSession
        localTab.projectName = "mewty"
        localTab.baseTitle = PathUtils.directoryDisplayName(localTab.workingDirectory)

        let sshTab = store.createTab(profile: .shell(workingDirectory: "/work/mewty")) as! StubSession
        sshTab.projectName = "mewty"
        sshTab.sshConnection = SSHConnectionInfo(host: "prod-api", user: "deploy", port: 2222)

        let group = try #require(store.createGroup(forTabID: localTab.id))
        #expect(group.name == "mewty")
        store.moveTabToGroup(tabID: sshTab.id, groupID: group.id)
        store.selectTab(id: sshTab.id)

        let controller = MainWindowController(tabStore: store, settings: settings)
        defer { controller.close() }
        let window = try #require(controller.window)
        window.layoutIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()

        // 1. Local shell tab inside matching group shows its directory name (`MewtyCore`), status dot visible, SSH icon hidden.
        let localRow = try #require(controller.railView.rowViewsByID[localTab.id])
        #expect(localRow.titleTextField.stringValue == "MewtyCore")
        #expect(localRow.statusDotView.isHidden == false)
        #expect(localRow.sshIconImageView.isHidden == true)

        // 2. SSH tab shows server icon instead of neutral dot, displays hostname, and has SSH tooltip + accessibility.
        let sshRow = try #require(controller.railView.rowViewsByID[sshTab.id])
        #expect(sshRow.titleTextField.stringValue == "prod-api")
        #expect(sshRow.statusDotView.isHidden == true)
        #expect(sshRow.sshIconImageView.isHidden == false)
        #expect(sshRow.toolTip == "SSH: deploy@prod-api:2222 — /work/mewty")
        #expect(sshRow.accessibilityLabel()?.contains("SSH") == true)

        // 3. StageHeaderView mirrors server icon and hostname for the active SSH tab, then reverts when selecting local tab.
        #expect(controller.stageView.headerView.currentTitleText == "prod-api")
        #expect(controller.stageView.headerView.statusDotView.isHidden == true)
        #expect(controller.stageView.headerView.sshIconImageView.isHidden == false)
        #expect(controller.stageView.headerView.toolTip == "SSH: deploy@prod-api:2222 — /work/mewty")
        #expect(window.title == "prod-api")

        store.selectTab(id: localTab.id)
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(controller.stageView.headerView.currentTitleText == "MewtyCore")
        #expect(controller.stageView.headerView.statusDotView.isHidden == false)
        #expect(controller.stageView.headerView.sshIconImageView.isHidden == true)

        // 4. QuickSwitcher exposes `server.rack` symbol, SSH subtitle, and matches `"ssh"` + hostname queries.
        let catalog = QuickSwitcherSearchEngine.buildCatalog(snapshots: store.snapshots)
        let sshItem = try #require(catalog.first { $0.id == "tab:\(sshTab.id.uuidString)" })
        #expect(sshItem.title == "prod-api")
        #expect(sshItem.symbolName == "server.rack")
        #expect(sshItem.subtitle?.contains("SSH") == true)
        #expect(sshItem.subtitle?.contains("deploy@prod-api:2222") == true)

        let sshQueryResults = QuickSwitcherSearchEngine.filter(items: catalog, query: "ssh prod")
        #expect(sshQueryResults.first?.id == sshItem.id)

        // 5. CloseConfirmation identifies active SSH connection cleanly.
        let closeMsg = CloseConfirmation.message(for: [sshTab])
        #expect(closeMsg == "\"prod-api\" still has an active SSH connection.")

        // 6. Creating a new group directly on an SSH tab defaults to the SSH hostname.
        let sshGroup = try #require(store.createGroup(forTabID: sshTab.id))
        #expect(sshGroup.name == "prod-api")

        // 7. Disconnecting SSH swaps the row back to status dot + local directory.
        sshTab.sshConnection = nil
        sshTab.onChange?(sshTab)
        window.contentView?.layoutSubtreeIfNeeded()
        let updatedRow = try #require(controller.railView.rowViewsByID[sshTab.id])
        #expect(updatedRow.titleTextField.stringValue == "mewty")
        #expect(updatedRow.statusDotView.isHidden == false)
        #expect(updatedRow.sshIconImageView.isHidden == true)
    }
}
