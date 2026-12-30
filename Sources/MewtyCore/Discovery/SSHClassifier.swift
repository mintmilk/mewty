import Foundation

/// Pure, syscall-free OpenSSH process & `argv` classifier extracting the displayable hostname
/// (preserving `~/.ssh/config` aliases), optional user, and optional port without spawning `ssh -G`.
public enum SSHClassifier {
    private static let sshBinaries: Set<String> = [
        "ssh", "slogin",
    ]

    /// OpenSSH short options that consume an argument (`man 1 ssh`).
    private static let optionsTakingValue: Set<Character> = Set("BbcDEeFIiJLlmOoPpQRSWw")

    /// Options denoting utility/control commands or `ProxyJump`/`ProxyCommand` stdio forwarding
    /// rather than an interactive or foreground remote session.
    private static let nonSessionOptions: Set<Character> = Set("VGQOW")

    /// Returns `true` when the executable path or kernel process name refers to an OpenSSH client
    /// (excluding helpers such as `ssh-agent`, `ssh-add`, `ssh-keygen`, `scp`, `sftp`, `sshd`).
    public static func isSSHProcess(
        executablePath: String?,
        processName: String?
    ) -> Bool {
        if let base = normalizedBasename(executablePath) {
            return sshBinaries.contains(base)
        }
        if let comm = normalizedBasename(processName) {
            return sshBinaries.contains(comm)
        }
        return false
    }

    /// Classifies a single `ProcessDescriptor` as an active SSH connection, or returns `nil`.
    public static func classify(process: ProcessDescriptor) -> SSHConnectionInfo? {
        guard isSSHProcess(executablePath: process.executablePath, processName: process.processName)
            || normalizedBasename(process.arguments.first).map(sshBinaries.contains) == true
        else {
            return nil
        }
        return parseConnection(arguments: process.arguments)
    }

    /// Parses an OpenSSH client `argv` (`argv[0]` is the `ssh` binary) into `SSHConnectionInfo`.
    /// Returns `nil` for non-session modes (`-V`, `-G`, `-Q`, `-O`), `ProxyJump`/`ProxyCommand`
    /// stdio forwarders (`-W`), or invocations without a valid destination host.
    public static func parseConnection(arguments: [String]) -> SSHConnectionInfo? {
        guard arguments.count >= 2 else { return nil }

        var explicitUser: String?
        var explicitPort: Int?
        var optionUser: String?
        var optionPort: Int?
        var destination: String?

        var idx = 1
        while idx < arguments.count {
            let arg = arguments[idx]
            if arg == "--" {
                idx += 1
                if idx < arguments.count {
                    destination = arguments[idx]
                }
                break
            }

            if arg.hasPrefix("-"), arg.count > 1 {
                var charIdx = arg.index(after: arg.startIndex)
                while charIdx < arg.endIndex {
                    let flag = arg[charIdx]
                    if nonSessionOptions.contains(flag) {
                        return nil
                    }
                    if optionsTakingValue.contains(flag) {
                        let nextCharIdx = arg.index(after: charIdx)
                        let value: String
                        if nextCharIdx < arg.endIndex {
                            // Attached option value (e.g. `-p2222`, `-lroot`, `-oUser=alice`).
                            value = String(arg[nextCharIdx...])
                        } else {
                            idx += 1
                            guard idx < arguments.count else { return nil }
                            value = arguments[idx]
                        }
                        applyOption(
                            flag,
                            value: value,
                            explicitUser: &explicitUser,
                            explicitPort: &explicitPort,
                            optionUser: &optionUser,
                            optionPort: &optionPort
                        )
                        break
                    }
                    charIdx = arg.index(after: charIdx)
                }
                idx += 1
                continue
            }

            // First positional argument is `destination`; subsequent tokens are the remote command.
            destination = arg
            break
        }

        guard let destination else { return nil }
        return parseDestination(
            destination,
            fallbackUser: explicitUser ?? optionUser,
            fallbackPort: explicitPort ?? optionPort
        )
    }

    // MARK: - Option & Destination Parsing

    private static func applyOption(
        _ flag: Character,
        value: String,
        explicitUser: inout String?,
        explicitPort: inout Int?,
        optionUser: inout String?,
        optionPort: inout Int?
    ) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        switch flag {
        case "l":
            explicitUser = trimmed
        case "p":
            if let parsed = parseValidPort(trimmed) {
                explicitPort = parsed
            }
        case "o":
            parseDashOOption(trimmed, optionUser: &optionUser, optionPort: &optionPort)
        default:
            break
        }
    }

    private static func parseDashOOption(
        _ raw: String,
        optionUser: inout String?,
        optionPort: inout Int?
    ) {
        let separatorIndex = raw.firstIndex(where: { $0 == "=" || $0.isWhitespace })
        guard let separatorIndex else { return }
        let key = raw[..<separatorIndex].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let rawValue = raw[raw.index(after: separatorIndex)...]
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        guard !rawValue.isEmpty else { return }

        switch key {
        case "user":
            if optionUser == nil {
                optionUser = rawValue
            }
        case "port":
            if optionPort == nil, let parsed = parseValidPort(rawValue) {
                optionPort = parsed
            }
        default:
            break
        }
    }

    private static func parseDestination(
        _ raw: String,
        fallbackUser: String?,
        fallbackPort: Int?
    ) -> SSHConnectionInfo? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "-" else { return nil }

        var destUser: String?
        var destPort: Int?
        var rawHost: String

        if trimmed.lowercased().hasPrefix("ssh://") {
            var remainder = String(trimmed.dropFirst("ssh://".count))
            if let slashIdx = remainder.firstIndex(of: "/") {
                remainder = String(remainder[..<slashIdx])
            }
            let hostPort: String
            if let atIdx = remainder.lastIndex(of: "@") {
                var userPart = String(remainder[..<atIdx])
                if let semiIdx = userPart.firstIndex(of: ";") {
                    userPart = String(userPart[..<semiIdx])
                }
                let cleanUser = userPart.trimmingCharacters(in: .whitespacesAndNewlines)
                destUser = cleanUser.isEmpty ? nil : cleanUser
                hostPort = String(remainder[remainder.index(after: atIdx)...])
            } else {
                hostPort = remainder
            }

            if hostPort.hasPrefix("["), let closeBracket = hostPort.firstIndex(of: "]") {
                rawHost = String(hostPort[hostPort.index(after: hostPort.startIndex) ..< closeBracket])
                let afterBracket = hostPort[hostPort.index(after: closeBracket)...]
                if afterBracket.hasPrefix(":") {
                    destPort = parseValidPort(String(afterBracket.dropFirst()))
                }
            } else if let colonIdx = hostPort.lastIndex(of: ":"),
                      hostPort.firstIndex(of: ":") == colonIdx
            {
                let portStr = String(hostPort[hostPort.index(after: colonIdx)...])
                if let parsedPort = parseValidPort(portStr) {
                    rawHost = String(hostPort[..<colonIdx])
                    destPort = parsedPort
                } else {
                    rawHost = hostPort
                }
            } else {
                rawHost = hostPort
            }
        } else {
            if let atIdx = trimmed.lastIndex(of: "@") {
                let userPart = String(trimmed[..<atIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
                destUser = userPart.isEmpty ? nil : userPart
                rawHost = String(trimmed[trimmed.index(after: atIdx)...])
            } else {
                rawHost = trimmed
            }

            if rawHost.hasPrefix("["), rawHost.hasSuffix("]"), rawHost.count > 2 {
                rawHost = String(rawHost.dropFirst().dropLast())
            }
        }

        let host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty,
              !host.contains("/"),
              !host.contains(where: { $0.isWhitespace || $0.isNewline })
        else {
            return nil
        }

        return SSHConnectionInfo(
            host: host,
            user: destUser ?? fallbackUser,
            port: destPort ?? fallbackPort
        )
    }

    private static func parseValidPort(_ raw: String) -> Int? {
        guard let port = Int(raw), (1 ... 65535).contains(port) else { return nil }
        return port
    }

    private static func normalizedBasename(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        let last = (raw as NSString).lastPathComponent
        let stripped = last.hasPrefix("-") ? String(last.dropFirst()) : last
        let lower = stripped.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower.isEmpty ? nil : lower
    }
}
