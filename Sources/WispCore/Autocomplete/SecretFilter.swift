import Foundation

/// Detects credentials, API tokens, passwords, and private keys so on-device autocomplete
/// learning never records sensitive commands when `Skip Secrets` is enabled.
public enum SecretFilter {
    private static let knownTokenPrefixes: [String] = [
        "sk-",
        "sk_live_",
        "sk_test_",
        "rk_live_",
        "pk_live_",
        "ghp_",
        "gho_",
        "ghu_",
        "ghs_",
        "ghr_",
        "github_pat_",
        "glpat-",
        "xoxb-",
        "xoxp-",
        "xoxa-",
        "xoxr-",
        "akia",
        "asia",
        "aiza",
        "npm_",
        "hf_",
        "dop_v1_",
        "sq0atp-",
        "sq0csp-",
        "eyj", // JWT header prefix (`{"...`)
    ]

    private static let sensitiveAssignmentKeys: [String] = [
        "password",
        "passwd",
        "pwd",
        "secret",
        "token",
        "api_key",
        "apikey",
        "access_key",
        "private_key",
        "client_secret",
        "auth_token",
        "bearer",
        "session_key",
        "openai_api_key",
        "anthropic_api_key",
        "gemini_api_key",
        "aws_secret_access_key",
    ]

    private static let sensitiveFlags: Set<String> = [
        "--password",
        "--passwd",
        "--token",
        "--api-key",
        "--apikey",
        "--secret",
        "--auth-token",
        "--access-token",
        "--client-secret",
        "--bearer",
    ]

    public static func containsSecret(_ command: String) -> Bool {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let lower = trimmed.lowercased()

        // 1. PEM private keys or Authorization Bearer headers
        if lower.contains("begin private key")
            || lower.contains("begin rsa private key")
            || lower.contains("begin openssh private key")
            || lower.contains("authorization:")
            || lower.contains("bearer ")
        {
            return true
        }

        // 2. Embedded credentials in URLs (`scheme://user:pass@host`)
        if hasURLCredentials(trimmed) {
            return true
        }

        // 3. Token-by-token inspection
        let tokens = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        for (idx, rawToken) in tokens.enumerated() {
            let token = stripQuotes(rawToken)
            let tokenLower = token.lowercased()

            // Known provider key prefixes (require realistic minimum length to avoid false positives)
            for prefix in knownTokenPrefixes {
                if tokenLower.hasPrefix(prefix), token.count >= max(prefix.count + 8, 14) {
                    return true
                }
            }

            // `KEY=VALUE` or `--flag=VALUE`
            if let eqIdx = token.firstIndex(of: "=") {
                let lhs = String(token[..<eqIdx]).lowercased()
                let rhs = stripQuotes(String(token[token.index(after: eqIdx)...]))
                if !rhs.isEmpty, !rhs.hasPrefix("$") {
                    let cleanKey = lhs.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
                    if sensitiveFlags.contains(lhs)
                        || sensitiveAssignmentKeys.contains(where: { cleanKey.contains($0) })
                    {
                        return true
                    }
                }
            }

            // `--password <value>` (two-token form)
            if sensitiveFlags.contains(tokenLower), idx + 1 < tokens.count {
                let nextVal = stripQuotes(tokens[idx + 1])
                if !nextVal.isEmpty, !nextVal.hasPrefix("$"), !nextVal.hasPrefix("-") {
                    return true
                }
            }
        }

        return false
    }

    private static func hasURLCredentials(_ text: String) -> Bool {
        guard let schemeRange = text.range(of: "://") else { return false }
        let afterScheme = text[schemeRange.upperBound...]
        let endIdx = afterScheme.firstIndex(where: { $0.isWhitespace || $0 == "/" }) ?? afterScheme.endIndex
        let authority = afterScheme[..<endIdx]
        guard let atIdx = authority.firstIndex(of: "@") else { return false }
        let userInfo = authority[..<atIdx]
        guard let colonIdx = userInfo.firstIndex(of: ":") else { return false }
        let passwordPart = userInfo[userInfo.index(after: colonIdx)...]
        return !passwordPart.isEmpty && !passwordPart.hasPrefix("$")
    }

    private static func stripQuotes(_ s: String) -> String {
        var result = s
        if (result.hasPrefix("\"") && result.hasSuffix("\""))
            || (result.hasPrefix("'") && result.hasSuffix("'")),
            result.count >= 2
        {
            result = String(result.dropFirst().dropLast())
        }
        return result
    }
}
