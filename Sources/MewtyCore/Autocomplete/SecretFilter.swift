import Foundation

/// Detects credentials, API tokens, passwords, and private keys so on-device autocomplete
/// learning never records sensitive commands when `Skip Secrets` is enabled.
public enum SecretFilter {
    /// Non-redundant core assignment key names that indicate sensitive values when assigned.
    /// Matched on normalized token segments (split on `_` and `-`) to avoid false positives
    /// such as `PWD=/tmp`, `OLDPWD=/Users/dev`, `MAX_TOKENS=4096`, or `TOKENIZER=tiktoken`.
    private static let sensitiveExactSegments: Set<String> = [
        "password",
        "passwd",
        "secret",
        "bearer",
    ]

    /// Compound key names (matched both underscore-separated and concatenated) that hold secrets.
    private static let sensitiveCompoundKeys: [String] = [
        "api_key",
        "apikey",
        "access_key",
        "accesskey",
        "private_key",
        "privatekey",
        "session_key",
        "sessionkey",
        "signing_key",
        "signingkey",
        "encryption_key",
        "encryptionkey",
        "db_pwd",
        "mysql_pwd",
        "pg_pwd",
        "redis_pwd",
        "auth_pwd",
        "user_pwd",
        "root_pwd",
        "admin_pwd",
        "authtoken",
        "accesstoken",
        "apitoken",
        "refreshtoken",
        "bearertoken",
        "sessiontoken",
    ]

    /// Qualifiers that indicate a `token` variable is a non-secret numeric limit, count, or config
    /// rather than an authentication credential (e.g. `MAX_TOKENS`, `TOKEN_LIMIT`, `TOKEN_URL`).
    private static let nonSecretTokenQualifiers: Set<String> = [
        "max", "min", "num", "count", "limit", "budget", "length", "size", "window",
        "cost", "rate", "price", "usage", "delay", "timeout", "ttl", "expiry", "expires",
        "type", "format", "path", "file", "dir", "url", "uri", "endpoint", "header",
        "prefix", "name", "env", "var", "input", "output", "prompt", "completion", "total",
        "context", "chunk", "batch", "per",
    ]

    private static let sensitiveFlags: Set<String> = [
        "--password",
        "--passwd",
        "--pass",
        "--token",
        "--api-key",
        "--apikey",
        "--secret",
        "--auth-token",
        "--access-token",
        "--client-secret",
        "--bearer",
        "--private-key",
        "--session-key",
    ]

    /// HTTP headers whose literal values carry credentials.
    private static let sensitiveHeaders: [String] = [
        "authorization",
        "x-api-key",
        "x-auth-token",
        "cookie",
    ]

    /// Wrapper executables skipped when determining the active command in a pipeline segment.
    private static let commandWrappers: Set<String> = [
        "sudo", "env", "time", "command", "nohup", "nice", "xargs", "doas",
    ]

    /// Strict alphanumeric-only provider token prefixes (case-sensitive).
    /// Requiring alphanumeric suffixes prevents matching snake_case env vars like `npm_config_registry`.
    private static let alnumOnlyPrefixes: [(prefix: String, minSuffix: Int, requireEntropyChar: Bool)] = [
        ("npm_", 10, true),
        ("hf_", 11, true),
        ("ghp_", 10, false),
        ("gho_", 10, false),
        ("ghu_", 10, false),
        ("ghs_", 10, false),
        ("ghr_", 10, false),
        ("gsk_", 10, false),
        ("r8_", 11, false),
        ("lin_api_", 8, false),
        ("dop_v1_", 8, false),
        ("sk_live_", 8, false),
        ("sk_test_", 8, false),
        ("rk_live_", 8, false),
        ("pk_live_", 8, false),
    ]

    /// Provider token prefixes whose suffixes may contain `-`, `_`, or base64 characters (case-sensitive).
    private static let extendedTokenPrefixes: [(prefix: String, minSuffix: Int, allowBase64: Bool, requireEntropyChar: Bool)] = [
        ("sk-", 11, false, true),
        ("github_pat_", 8, false, false),
        ("glpat-", 8, false, false),
        ("xoxb-", 9, false, false),
        ("xoxp-", 9, false, false),
        ("xoxa-", 9, false, false),
        ("xoxr-", 9, false, false),
        ("sq0atp-", 8, false, false),
        ("sq0csp-", 8, false, false),
        ("xai-", 10, false, false),
        ("pplx-", 9, false, false),
        ("pypi-", 9, false, false),
        ("whsec_", 8, true, false),
        ("sntrys_", 8, true, false),
    ]

    public static func containsSecret(_ command: String) -> Bool {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let lower = trimmed.lowercased()

        // 1. Generalized PEM private keys (`-----BEGIN ... PRIVATE KEY`)
        if containsPEMPrivateKey(lower) {
            return true
        }

        // 2. HTTP authentication headers (`Authorization:`, `X-API-Key:`, `X-Auth-Token:`, `Cookie:`)
        if containsSensitiveHeader(inLowercased: lower) {
            return true
        }

        // 3. Embedded credentials across ALL URLs (`scheme://user:pass@host`)
        if hasURLCredentials(trimmed) {
            return true
        }

        // 4. Case-sensitive known provider tokens anywhere (standalone, KEY=VALUE RHS, JSON, query strings)
        if containsEmbeddedProviderToken(trimmed) {
            return true
        }

        // 5. Shell-aware token inspection for assignments, sensitive flags, and tool-specific auth flags
        let tokens = tokenizeForInspection(trimmed)
        return inspectTokens(tokens)
    }

    // MARK: - 1. PEM Private Key Detection

    private static func containsPEMPrivateKey(_ lower: String) -> Bool {
        var searchStart = lower.startIndex
        while let beginRange = lower.range(of: "-----begin ", range: searchStart ..< lower.endIndex) {
            let afterBegin = beginRange.upperBound
            let windowEnd = lower.index(afterBegin, offsetBy: 64, limitedBy: lower.endIndex) ?? lower.endIndex
            let lineEnd = lower[afterBegin ..< windowEnd].firstIndex(of: "\n") ?? windowEnd
            if lower[afterBegin ..< lineEnd].contains("private key") {
                return true
            }
            searchStart = beginRange.upperBound
        }
        return false
    }

    // MARK: - 2. Sensitive HTTP Header Detection

    private static func containsSensitiveHeader(inLowercased lower: String) -> Bool {
        for header in sensitiveHeaders {
            let needle = header + ":"
            var searchStart = lower.startIndex
            while let range = lower.range(of: needle, range: searchStart ..< lower.endIndex) {
                searchStart = range.upperBound

                // Require a clean left boundary so substrings inside unrelated words don't match.
                var openingQuote: Character?
                if range.lowerBound > lower.startIndex {
                    let prev = lower[lower.index(before: range.lowerBound)]
                    if prev == "'" || prev == "\"" {
                        openingQuote = prev
                    } else if !prev.isWhitespace && !"({[,;".contains(prev) {
                        continue
                    }
                }

                // Extract value up to closing quote (if opened by one), newline, or end of string.
                let valueStart = range.upperBound
                let valueEnd: String.Index
                if let quote = openingQuote {
                    valueEnd = lower[valueStart...].firstIndex(where: { $0 == quote || $0 == "\n" }) ?? lower.endIndex
                } else {
                    valueEnd = lower[valueStart...].firstIndex(of: "\n") ?? lower.endIndex
                }

                let rawValue = lower[valueStart ..< valueEnd]
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
                guard !rawValue.isEmpty else { continue }

                // Allow env var expansions such as `Authorization: Bearer $TOKEN` or `X-API-Key: $KEY`.
                if isEnvVarReference(rawValue) {
                    continue
                }
                if header == "authorization" {
                    let parts = rawValue.split(whereSeparator: \.isWhitespace)
                    if parts.count == 1 {
                        let only = String(parts[0])
                        if only == "bearer" || only == "basic" || only == "token" || only == "apikey" {
                            continue
                        }
                    } else if parts.count >= 2 {
                        let scheme = String(parts[0])
                        let credential = String(parts[1])
                        if (scheme == "bearer" || scheme == "basic" || scheme == "token" || scheme == "apikey")
                            && isEnvVarReference(credential)
                        {
                            continue
                        }
                    }
                }

                return true
            }
        }
        return false
    }

    // MARK: - 3. Multi-URL Credential Detection

    private static func hasURLCredentials(_ text: String) -> Bool {
        var searchStart = text.startIndex
        while let schemeRange = text.range(of: "://", range: searchStart ..< text.endIndex) {
            searchStart = schemeRange.upperBound
            let afterScheme = text[schemeRange.upperBound...]
            let endIdx = afterScheme.firstIndex(where: { ch in
                ch.isWhitespace || ch == "/" || ch == "?" || ch == "#" || ch == "'" || ch == "\"" || ch == ")" || ch == ">" || ch == ";" || ch == ","
            }) ?? afterScheme.endIndex
            let authority = afterScheme[..<endIdx]
            guard let atIdx = authority.lastIndex(of: "@") else { continue }
            let userInfo = authority[..<atIdx]
            guard let colonIdx = userInfo.firstIndex(of: ":") else { continue }
            let passwordPart = userInfo[userInfo.index(after: colonIdx)...]
            if !passwordPart.isEmpty && !passwordPart.hasPrefix("$") {
                return true
            }
        }
        return false
    }

    // MARK: - 4. Embedded / RHS / JSON / Query Provider Token Detection

    private static func containsEmbeddedProviderToken(_ text: String) -> Bool {
        // Split on whitespace and structural delimiters while preserving `=` (base64 padding)
        // and `.` (JWT segments), then inspect each chunk plus RHS after `=`, `:`, and `/`.
        let chunks = text.split { ch in
            ch.isWhitespace
                || ch == "\"" || ch == "'" || ch == "`"
                || ch == "(" || ch == ")" || ch == "[" || ch == "]" || ch == "{" || ch == "}"
                || ch == "," || ch == ";" || ch == "?" || ch == "&" || ch == "<" || ch == ">"
        }

        for chunk in chunks {
            guard chunk.count >= 14 else { continue }
            if matchesKnownTokenFormat(chunk) {
                return true
            }

            // Inspect `KEY=VALUE` right-hand side (e.g. `MY_KEY=sk-proj-...`, `?key=sk-...`)
            if let eqIdx = chunk.firstIndex(of: "=") {
                let rhs = chunk[chunk.index(after: eqIdx)...]
                if rhs.count >= 14 && matchesKnownTokenFormat(rhs) {
                    return true
                }
            }

            // Inspect `prefix:VALUE` (e.g. `user:sk_live_...`, YAML `key:gsk_...`)
            if let colonIdx = chunk.firstIndex(of: ":") {
                let afterColon = chunk[chunk.index(after: colonIdx)...]
                if afterColon.count >= 14 && matchesKnownTokenFormat(afterColon) {
                    return true
                }
            }

            // Inspect URL/path segments (e.g. `https://example.com/sk-proj-...`)
            if chunk.contains("/") {
                for segment in chunk.split(separator: "/") where segment.count >= 14 {
                    if matchesKnownTokenFormat(segment) {
                        return true
                    }
                }
            }
        }
        return false
    }

    private static func matchesKnownTokenFormat(_ candidate: Substring) -> Bool {
        guard !candidate.hasPrefix("$"), candidate.count >= 14 else { return false }

        // AWS Access Key ID: exact case `AKIA` or `ASIA` + 16 `[A-Z0-9]`
        if (candidate.hasPrefix("AKIA") || candidate.hasPrefix("ASIA")), candidate.count == 20 {
            let suffix = candidate.dropFirst(4)
            if suffix.allSatisfy(isASCIIUppercaseOrDigit) {
                return true
            }
        }

        // Google API Key: exact case `AIza` + >= 12 `[A-Za-z0-9_-]`
        if candidate.hasPrefix("AIza"), candidate.count >= 16 {
            let suffix = candidate.dropFirst(4)
            if suffix.allSatisfy(isTokenDashUnderscoreChar) {
                return true
            }
        }

        // JWT: exact case `eyJ` with dot-separated base64url segments
        if candidate.hasPrefix("eyJ"), matchesJWTStructure(candidate) {
            return true
        }

        // age secret key (`AGE-SECRET-KEY-1...` or lowercase `age-secret-key-...`)
        if candidate.count >= 23,
           candidate.prefix(15).lowercased() == "age-secret-key-"
        {
            let suffix = candidate.dropFirst(15)
            if suffix.count >= 8, suffix.allSatisfy(isASCIIAlphanumeric) {
                return true
            }
        }

        // Strict alphanumeric-suffix provider tokens (case-sensitive)
        for rule in alnumOnlyPrefixes {
            if candidate.hasPrefix(rule.prefix) {
                let suffix = candidate.dropFirst(rule.prefix.count)
                if suffix.count >= rule.minSuffix, suffix.allSatisfy(isASCIIAlphanumeric) {
                    if !rule.requireEntropyChar || hasEntropyChar(suffix) || suffix.count >= 24 {
                        return true
                    }
                }
            }
        }

        // Extended-charset provider tokens (case-sensitive)
        for rule in extendedTokenPrefixes {
            if candidate.hasPrefix(rule.prefix) {
                let suffix = candidate.dropFirst(rule.prefix.count)
                guard suffix.count >= rule.minSuffix else { continue }
                let validChars = rule.allowBase64
                    ? suffix.allSatisfy(isBase64TokenChar)
                    : suffix.allSatisfy(isTokenDashUnderscoreChar)
                if validChars {
                    if !rule.requireEntropyChar || hasEntropyChar(suffix) || suffix.count >= 20 {
                        return true
                    }
                }
            }
        }

        return false
    }

    private static func matchesJWTStructure(_ candidate: Substring) -> Bool {
        let parts = candidate.split(separator: ".", omittingEmptySubsequences: false)
        if parts.count == 3 {
            guard parts[0].count >= 6, parts[1].count >= 6, parts[2].count >= 4 else { return false }
            return parts.allSatisfy { $0.allSatisfy(isBase64URLChar) }
        }
        if parts.count == 2 {
            guard parts[0].count >= 8, parts[1].count >= 8, parts[1].hasPrefix("eyJ") else { return false }
            return parts.allSatisfy { $0.allSatisfy(isBase64URLChar) }
        }
        return false
    }

    // MARK: - 5. Shell Token & Auth Flag Inspection

    private static let wrapperValueFlags: [String: Set<String>] = [
        "sudo": ["-u", "-g", "-h", "-p", "-r", "-t", "-C", "-D", "-T"],
        "env": ["-u", "-C", "-S"],
        "nice": ["-n"],
    ]

    private static func inspectTokens(_ tokens: [String]) -> Bool {
        var activeCommand: String?
        var expectingCommand = true
        var activeWrapper: String?

        var idx = 0
        while idx < tokens.count {
            defer { idx += 1 }
            let rawToken = tokens[idx]

            // Reset command context on shell control operators
            if rawToken == "|" || rawToken == "||" || rawToken == "&&" || rawToken == ";" {
                activeCommand = nil
                expectingCommand = true
                activeWrapper = nil
                continue
            }

            let token = stripQuotes(rawToken)
            let tokenLower = token.lowercased()

            // `KEY=VALUE` or `--flag=VALUE`
            if let eqIdx = token.firstIndex(of: "=") {
                let lhs = String(token[..<eqIdx]).lowercased()
                let rhs = stripQuotes(String(token[token.index(after: eqIdx)...]))
                if !rhs.isEmpty, !isEnvVarReference(rhs) {
                    if sensitiveFlags.contains(lhs) || isSensitiveAssignmentKey(lhs, value: rhs) {
                        return true
                    }
                    // `curl --user=user:pass` or general `--user=user:pass`
                    if lhs == "--user", hasUserColonPassword(rhs) {
                        return true
                    }
                }
                // Leading `VAR=val` before a command does not set `activeCommand`
                if expectingCommand && !lhs.hasPrefix("-") {
                    continue
                }
            }

            if expectingCommand {
                let baseName = URL(fileURLWithPath: token).lastPathComponent.lowercased()
                if commandWrappers.contains(baseName) {
                    activeWrapper = baseName
                    continue
                }
                if token.hasPrefix("-") {
                    if let wrapper = activeWrapper,
                       let valueFlags = wrapperValueFlags[wrapper],
                       valueFlags.contains(token),
                       idx + 1 < tokens.count
                    {
                        idx += 1
                    }
                    continue
                }
                activeCommand = baseName
                activeWrapper = nil
                expectingCommand = false
                continue
            }

            // Generic two-token sensitive flags (`--password <value>`, `--token <value>`, etc.)
            if sensitiveFlags.contains(tokenLower), idx + 1 < tokens.count {
                let nextVal = stripQuotes(tokens[idx + 1])
                if !nextVal.isEmpty, !isEnvVarReference(nextVal), !nextVal.hasPrefix("-") {
                    return true
                }
            }

            // Tool-specific short/long auth flags
            let nextToken: String? = (idx + 1 < tokens.count) ? stripQuotes(tokens[idx + 1]) : nil

            // `curl -u user:pass`, `curl -uuser:pass`, `curl --user user:pass`
            if tokenLower == "--user" {
                if let next = nextToken, hasUserColonPassword(next) {
                    return true
                }
            }
            if activeCommand == "curl" {
                if token == "-u" {
                    if let next = nextToken, hasUserColonPassword(next) {
                        return true
                    }
                } else if token.hasPrefix("-u"), token.count > 2 {
                    let arg = String(token.dropFirst(2))
                    if hasUserColonPassword(arg) {
                        return true
                    }
                }
            }

            // `mysql` / `mariadb` / `mysqldump` / `mysqladmin`: `-p<pass>` or `-p <pass>`
            if let cmd = activeCommand,
               cmd == "mysql" || cmd == "mariadb" || cmd == "mysqldump" || cmd == "mysqladmin"
            {
                if token == "-p" {
                    if let next = nextToken, !next.isEmpty, !next.hasPrefix("-"), !isEnvVarReference(next) {
                        return true
                    }
                } else if token.hasPrefix("-p"), !token.hasPrefix("--"), token.count > 2 {
                    let pass = String(token.dropFirst(2))
                    if !isEnvVarReference(pass) {
                        return true
                    }
                }
            }

            // `redis-cli` / `valkey-cli`: `-a <pass>` or `-a<pass>`
            if activeCommand == "redis-cli" || activeCommand == "valkey-cli" {
                if token == "-a" {
                    if let next = nextToken, !next.isEmpty, !next.hasPrefix("-"), !isEnvVarReference(next) {
                        return true
                    }
                } else if token.hasPrefix("-a"), !token.hasPrefix("--"), token.count > 2 {
                    let pass = String(token.dropFirst(2))
                    if !isEnvVarReference(pass) {
                        return true
                    }
                }
            }

            // `sshpass`: `-p <pass>` or `-p<pass>`
            if activeCommand == "sshpass" {
                if token == "-p" {
                    if let next = nextToken, !next.isEmpty, !next.hasPrefix("-"), !isEnvVarReference(next) {
                        return true
                    }
                } else if token.hasPrefix("-p"), !token.hasPrefix("--"), token.count > 2 {
                    let pass = String(token.dropFirst(2))
                    if !isEnvVarReference(pass) {
                        return true
                    }
                }
            }
        }

        return false
    }

    private static func isSensitiveAssignmentKey(_ rawKey: String, value: String) -> Bool {
        let cleanKey = rawKey.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        guard !cleanKey.isEmpty else { return false }

        let normalized = cleanKey.replacingOccurrences(of: "-", with: "_")
        let segments = normalized.split(separator: "_").map(String.init)
        guard !segments.isEmpty else { return false }

        // Exact `pwd` only if value does not look like a filesystem path (`PWD=/tmp`, `PWD=~/dev`)
        if normalized == "pwd" {
            return !looksLikeFilesystemPath(value)
        }

        // Core secret segments (`password`, `passwd`, `secret`, `bearer`)
        for seg in segments {
            if sensitiveExactSegments.contains(seg) {
                return true
            }
        }

        // Compound secret keys (`api_key`, `access_key`, `private_key`, `db_pwd`, etc.)
        for compound in sensitiveCompoundKeys {
            if normalized == compound || normalized.hasSuffix("_" + compound) || normalized.hasPrefix(compound + "_") || normalized.contains("_" + compound + "_") {
                return true
            }
        }

        // Singular `token` segment only when NOT qualified as a non-secret limit/count/config
        if segments.contains("token") {
            let hasNonSecretQualifier = segments.contains { nonSecretTokenQualifiers.contains($0) }
            if !hasNonSecretQualifier {
                return true
            }
        }

        return false
    }

    private static func looksLikeFilesystemPath(_ value: String) -> Bool {
        value == "." || value == ".."
            || value.hasPrefix("/")
            || value.hasPrefix("./")
            || value.hasPrefix("../")
            || value.hasPrefix("~/")
            || value == "~"
    }

    private static func hasUserColonPassword(_ value: String) -> Bool {
        guard let colonIdx = value.firstIndex(of: ":") else { return false }
        let pass = value[value.index(after: colonIdx)...]
        return !pass.isEmpty && !pass.hasPrefix("$")
    }

    private static func isEnvVarReference(_ value: String) -> Bool {
        value.hasPrefix("$")
    }

    /// Splits a shell line into tokens while respecting single/double quotes, backslash escapes,
    /// and unquoted command operators (`|`, `||`, `&&`, `;`).
    private static func tokenizeForInspection(_ text: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var inSingle = false
        var inDouble = false
        var escaped = false

        let chars = Array(text)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if escaped {
                current.append(ch)
                escaped = false
                i += 1
                continue
            }
            if ch == "\\" && !inSingle {
                escaped = true
                current.append(ch)
                i += 1
                continue
            }
            if ch == "'" && !inDouble {
                inSingle.toggle()
                current.append(ch)
                i += 1
                continue
            }
            if ch == "\"" && !inSingle {
                inDouble.toggle()
                current.append(ch)
                i += 1
                continue
            }
            if !inSingle && !inDouble {
                if ch.isWhitespace {
                    if !current.isEmpty {
                        tokens.append(current)
                        current.removeAll(keepingCapacity: true)
                    }
                    i += 1
                    continue
                }
                if ch == ";" {
                    if !current.isEmpty {
                        tokens.append(current)
                        current.removeAll(keepingCapacity: true)
                    }
                    tokens.append(";")
                    i += 1
                    continue
                }
                if ch == "|" || ch == "&" {
                    let isDouble = (i + 1 < chars.count && chars[i + 1] == ch)
                    if ch == "|" || isDouble {
                        if !current.isEmpty {
                            tokens.append(current)
                            current.removeAll(keepingCapacity: true)
                        }
                        tokens.append(isDouble ? String([ch, ch]) : String(ch))
                        i += isDouble ? 2 : 1
                        continue
                    }
                }
            }
            current.append(ch)
            i += 1
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }

    private static func stripQuotes(_ s: String) -> String {
        if (s.hasPrefix("\"") && s.hasSuffix("\""))
            || (s.hasPrefix("'") && s.hasSuffix("'")),
            s.count >= 2
        {
            return String(s.dropFirst().dropLast())
        }
        return s
    }

    // MARK: - Character Class Helpers

    private static func isASCIIUppercaseOrDigit(_ ch: Character) -> Bool {
        guard let v = ch.asciiValue else { return false }
        return (v >= 65 && v <= 90) || (v >= 48 && v <= 57)
    }

    private static func isASCIIAlphanumeric(_ ch: Character) -> Bool {
        guard let v = ch.asciiValue else { return false }
        return (v >= 65 && v <= 90) || (v >= 97 && v <= 122) || (v >= 48 && v <= 57)
    }

    private static func isTokenDashUnderscoreChar(_ ch: Character) -> Bool {
        isASCIIAlphanumeric(ch) || ch == "-" || ch == "_"
    }

    private static func isBase64URLChar(_ ch: Character) -> Bool {
        isASCIIAlphanumeric(ch) || ch == "-" || ch == "_" || ch == "="
    }

    private static func isBase64TokenChar(_ ch: Character) -> Bool {
        isASCIIAlphanumeric(ch) || ch == "-" || ch == "_" || ch == "+" || ch == "/" || ch == "="
    }

    private static func hasEntropyChar(_ s: Substring) -> Bool {
        s.contains { ch in
            guard let v = ch.asciiValue else { return false }
            return (v >= 48 && v <= 57) || (v >= 65 && v <= 90)
        }
    }
}
