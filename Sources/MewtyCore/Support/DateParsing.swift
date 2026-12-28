import Foundation

/// Allocation-light ISO-8601 and Unix epoch timestamp parser shared across log adapters
/// and transcript readers (replaces per-line `ISO8601DateFormatter` instantiation).
public enum DateParsing {
    private static let fractionalISO = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let standardISO = Date.ISO8601FormatStyle(includingFractionalSeconds: false)

    /// Parses an ISO-8601 string (with or without fractional seconds) or numeric Unix timestamp
    /// (seconds or milliseconds).
    public static func parseTimestamp(_ raw: Any?) -> Date? {
        if let str = raw as? String {
            return parseISO8601(str)
        }
        if let num = raw as? NSNumber {
            // Guard against CFBoolean bridging as NSNumber.
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return nil
            }
            return parseEpoch(num.doubleValue)
        }
        if let doubleVal = raw as? Double {
            return parseEpoch(doubleVal)
        }
        if let intVal = raw as? Int {
            return parseEpoch(Double(intVal))
        }
        return nil
    }

    public static func parseISO8601(_ string: String) -> Date? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let date = try? fractionalISO.parse(trimmed) {
            return date
        }
        if let date = try? standardISO.parse(trimmed) {
            return date
        }
        return nil
    }

    public static func parseEpoch(_ raw: Double) -> Date? {
        guard raw.isFinite, raw > 0 else { return nil }
        let seconds = raw > 1_000_000_000_000 ? raw / 1000.0 : raw
        return Date(timeIntervalSince1970: seconds)
    }
}
