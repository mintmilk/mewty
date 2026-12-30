import Foundation
import Testing
@testable import MewtyCore

@Suite("Terminal Launch Configuration")
struct TerminalLaunchConfigurationTests {
    @Test("The environment has nothing of Mewty or TERM overrides in it")
    func surfaceEnvironment() {
        let env = TerminalLaunchConfiguration.surfaceEnvironment(
            settings: MewtySettingsValues()
        )
        #expect(env["MEWTY_TAB_ID"] == nil)
        #expect(env["MEWTY_SOCKET"] == nil)
        #expect(env["MEWTY_HOOK_BIN"] == nil)
        #expect(env["TERM"] == nil)
        #expect(env["LANG"] == nil)
        #expect(env["COLORTERM"] == "truecolor")
        #expect(env["TERM_PROGRAM"] == "Mewty")
    }

    @Test("Shells get the flags they know")
    func shellFlags() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fakeBin = tempDir.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeBin, withIntermediateDirectories: true)
        let fakeNu = fakeBin.appendingPathComponent("nu")
        let fakeTcsh = fakeBin.appendingPathComponent("tcsh")
        for sh in [fakeNu, fakeTcsh] {
            try "#!/bin/sh\n".write(to: sh, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: sh.path)
        }
        var nuSettings = MewtySettingsValues()
        nuSettings.customShellPath = fakeNu.path
        let nuCmd = TerminalLaunchConfiguration.resolvedLaunchCommand(profile: .agent(.claude), settings: nuSettings)
        #expect(nuCmd?.contains(" -l -c ") == true)

        var tcshSettings = MewtySettingsValues()
        tcshSettings.customShellPath = fakeTcsh.path
        let tcshCmd = TerminalLaunchConfiguration.resolvedLaunchCommand(profile: .agent(.claude), settings: tcshSettings)
        #expect(tcshCmd?.contains(" -lc ") == true)
    }
}
