import Foundation

enum MCPServiceError: LocalizedError {
    case permission(String)
    case invalid(String)
    case notFound(String)

    var errorDescription: String? {
        switch self {
        case let .permission(message), let .invalid(message), let .notFound(message): message
        }
    }
}

/// Reads one tool call's arguments and refuses what it does not understand.
///
/// An argument that is silently ignored is worse than an error: an agent that asks for
/// "since yesterday" in a format nobody parses gets the whole history back, believes it is
/// filtered, and has read far more of the user's text than it asked for. Every failure is one
/// English sentence saying what to send instead, because the reader is a model that will retry.
struct MCPArguments {
    private let values: [String: Any]
    private let calendar: Calendar

    init(_ raw: [String: Any], allowed: [String], calendar: Calendar) throws {
        let unknown = raw.keys.filter { !allowed.contains($0) }.sorted()
        guard unknown.isEmpty else {
            let accepted = allowed.isEmpty ? "This tool takes no arguments." : "Accepted: \(allowed.joined(separator: ", "))."
            throw MCPServiceError.invalid("Unknown argument: \(unknown.joined(separator: ", ")). \(accepted)")
        }
        // Clients fill optional arguments they do not use with null.
        values = raw.filter { !($0.value is NSNull) }
        self.calendar = calendar
    }

    /// Trimmed text; nil when absent or blank.
    func text(_ name: String, maximum: Int = 1_000) throws -> String? {
        guard let value = values[name] else { return nil }
        guard let string = value as? String else { throw MCPServiceError.invalid("\(name) must be a string.") }
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count <= maximum else {
            throw MCPServiceError.invalid("\(name) must be at most \(maximum) characters.")
        }
        return trimmed.isEmpty ? nil : trimmed
    }

    func texts(_ name: String, maximumCount: Int, maximumLength: Int = 200) throws -> [String]? {
        guard let value = values[name] else { return nil }
        guard let strings = value as? [String] else { throw MCPServiceError.invalid("\(name) must be an array of strings.") }
        guard strings.count <= maximumCount else {
            throw MCPServiceError.invalid("\(name) takes at most \(maximumCount) items.")
        }
        guard strings.allSatisfy({ $0.count <= maximumLength }) else {
            throw MCPServiceError.invalid("Each item of \(name) must be at most \(maximumLength) characters.")
        }
        return strings.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    func choice(_ name: String, of allowed: [String], default fallback: String) throws -> String {
        guard let value = try text(name) else { return fallback }
        guard allowed.contains(value) else {
            throw MCPServiceError.invalid("\(name) must be one of: \(allowed.joined(separator: ", ")).")
        }
        return value
    }

    /// Out-of-range numbers are clamped: the answer still means what was asked. Anything that is
    /// not a whole number is refused.
    func integer(_ name: String, default fallback: Int, in range: ClosedRange<Int>) throws -> Int {
        guard let value = values[name] else { return fallback }
        let parsed: Int?
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            parsed = Int(exactly: number.doubleValue)
        } else if let string = value as? String {
            parsed = Int(string)
        } else {
            parsed = nil
        }
        guard let parsed else { throw MCPServiceError.invalid("\(name) must be a whole number.") }
        return min(range.upperBound, max(range.lowerBound, parsed))
    }

    func identifier(_ name: String) throws -> UUID? {
        guard let value = try text(name) else { return nil }
        guard let identifier = UUID(uuidString: value) else {
            throw MCPServiceError.invalid("\(name) must be an ID returned by another Dictari tool.")
        }
        return identifier
    }

    func requiredIdentifier(_ name: String) throws -> UUID {
        guard let identifier = try identifier(name) else { throw MCPServiceError.invalid("\(name) is required.") }
        return identifier
    }

    /// "it", "it-IT" and "auto", as entries store them. A name ("Italian") matches no entry, and
    /// "nothing dictated in Italian" is a wrong answer rather than an empty one.
    func language() throws -> String? {
        guard let value = try text("language")?.lowercased() else { return nil }
        let code = String(value.prefix { $0 != "-" && $0 != "_" })
        guard code == "auto" || ((2...3).contains(code.count) && code.allSatisfy { $0.isASCII && $0.isLetter }) else {
            throw MCPServiceError.invalid("language must be a two-letter code such as it, or auto.")
        }
        return code
    }

    /// A cursor travels back exactly as it was handed out.
    func cursor() throws -> String? { try text("cursor", maximum: 500) }

    // MARK: Time

    /// The first instant `since` covers and the first instant after `until`.
    ///
    /// `until` includes everything its precision names: a day ends when the next one starts, and
    /// "12:30:05" copied from a result (results have whole seconds) still includes that entry.
    func interval() throws -> (since: Date?, before: Date?) {
        let since = try instant("since")?.start
        let before = try instant("until")?.end
        if let since, let before, since >= before {
            throw MCPServiceError.invalid("since must be earlier than until.")
        }
        return (since, before)
    }

    private func instant(_ name: String) throws -> (start: Date, end: Date)? {
        guard let value = values[name] else { return nil }
        // JSON numbers are Unix time everywhere else an agent looks. Beyond the year 9999 it is
        // milliseconds, which would match nothing and look like an empty history.
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
           (0..<253_402_300_800).contains(number.doubleValue) {
            let start = Date(timeIntervalSince1970: number.doubleValue)
            return (start, start.addingTimeInterval(1))
        }
        if let string = value as? String {
            if string.trimmingCharacters(in: .whitespaces).isEmpty { return nil }
            if let parsed = Self.parse(string, calendar: calendar) { return parsed }
        }
        throw MCPServiceError.invalid(
            "\(name) must be a day (2026-12-24, in the user's time zone) or a date and time (2026-12-24T18:30:00+01:00)."
        )
    }

    /// Nonisolated and allocation-light on purpose: parsed by hand because no single system
    /// formatter accepts a bare day, optional seconds, fractions and an optional offset, and one
    /// that returns nil for a valid spelling is how filters came to be ignored.
    static func parse(_ raw: String, calendar: Calendar) -> (start: Date, end: Date)? {
        let pattern = /(\d{4})-(\d{2})-(\d{2})(?:[Tt ](\d{2}):(\d{2})(?::(\d{2})(?:[.,](\d{1,9}))?)?(?:([Zz])|([+-])(\d{2}):?(\d{2}))?)?/
        guard let match = raw.trimmingCharacters(in: .whitespaces).wholeMatch(of: pattern) else { return nil }
        let fields = match.output
        guard let year = Int(fields.1), let month = Int(fields.2), let day = Int(fields.3),
              (1...12).contains(month) else { return nil }

        var calendar = calendar
        if fields.8 != nil {
            calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        } else if let sign = fields.9, let hours = fields.10.flatMap({ Int($0) }), let minutes = fields.11.flatMap({ Int($0) }) {
            guard hours <= 14, minutes < 60,
                  let zone = TimeZone(secondsFromGMT: (sign == "-" ? -1 : 1) * (hours * 3600 + minutes * 60)) else { return nil }
            calendar.timeZone = zone
        }
        guard let firstOfMonth = calendar.date(from: DateComponents(year: year, month: month, day: 1)),
              let days = calendar.range(of: .day, in: .month, for: firstOfMonth), days.contains(day) else { return nil }

        guard let hourText = fields.4, let hour = Int(hourText), let minuteText = fields.5, let minute = Int(minuteText) else {
            guard let start = calendar.date(from: DateComponents(year: year, month: month, day: day)),
                  let end = calendar.date(byAdding: .day, value: 1, to: start) else { return nil }
            return (start, calendar.startOfDay(for: end))
        }
        let second = fields.6.flatMap { Int($0) }
        guard hour < 24, minute < 60, (second ?? 0) < 60,
              let whole = calendar.date(from: DateComponents(year: year, month: month, day: day,
                                                             hour: hour, minute: minute, second: second ?? 0)) else { return nil }
        if let digits = fields.7, let fraction = Double("0.\(digits)") {
            let start = whole.addingTimeInterval(fraction)
            return (start, start.addingTimeInterval(0.001))
        }
        return (whole, whole.addingTimeInterval(second == nil ? 60 : 1))
    }

    /// "1:02:03", "62:03" → seconds into a recording.
    func offset(_ name: String) throws -> Double? {
        guard let value = values[name] else { return nil }
        if let string = value as? String {
            let parts = string.trimmingCharacters(in: .whitespaces).split(separator: ":", omittingEmptySubsequences: false).map { Int($0) }
            if (2...3).contains(parts.count), !parts.contains(nil), parts.dropFirst().allSatisfy({ (0..<60).contains($0!) }), parts[0]! >= 0 {
                // In Double: the first part has no upper bound, and an Int would overflow and trap.
                return parts.reduce(0.0) { $0 * 60 + Double($1!) }
            }
        }
        throw MCPServiceError.invalid("\(name) must be a position in the recording as HH:MM:SS.")
    }
}
