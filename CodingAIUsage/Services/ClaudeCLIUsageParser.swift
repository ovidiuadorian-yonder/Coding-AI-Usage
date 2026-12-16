import Foundation

struct ClaudeCLIUsageParser {
    static let trustRequiredMessage =
        "Claude Code: one-time setup needed - click \"Set Up Claude Usage\" in Settings"

    private static let sessionLabel = "Current session"
    private static let weekLabels = ["Current week (all models)", "Current week"]
    private static let trustMarkers = ["trust this folder", "quick safety check", "ready to code here", "press enter to continue"]
    private static let loginMarkers = ["claude login", "authentication required", "not logged in"]

    private let now: () -> Date

    init(now: @escaping () -> Date = Date.init) {
        self.now = now
    }

    /// Whether a capture of the interactive CLI holds everything `parse` needs, so the probe can
    /// stop it. True for a screen that will not change on its own (trust or login prompt), or once
    /// both windows are drawn and the CLI is no longer refreshing them — values shown during
    /// "Refreshing usage…" can be the CLI's cached ones.
    static func isCompleteScreen(_ output: String) -> Bool {
        let screen = TerminalScreen.render(output)
        let lowercased = screen.lowercased()
        if (trustMarkers + loginMarkers).contains(where: lowercased.contains) {
            return true
        }

        let lines = screen.components(separatedBy: .newlines)
        guard let session = lastLine(containing: sessionLabel, in: lines),
              percent(after: session, in: lines) != nil,
              let week = weekLabels.lazy.compactMap({ firstLine(containing: $0, in: lines, from: session) }).first,
              percent(after: week, in: lines) != nil else {
            return false
        }
        return !lowercased.contains("refreshing usage")
    }

    func parse(_ output: String) throws -> ServiceUsage {
        let clean = normalized(output)
        if let error = detectError(in: clean) {
            throw error
        }

        // The latest frame: the panel can be drawn more than once while it refreshes.
        let lines = clean.components(separatedBy: .newlines)
        guard let session = Self.lastLine(containing: Self.sessionLabel, in: lines),
              let fiveHourRemaining = Self.percent(after: session, in: lines) else {
            throw UsageError.networkError("Claude Code: unexpected CLI usage output")
        }

        // "all models" first: the per-model weekly rows that follow it share the "Current week" prefix.
        let week = Self.weekLabels.lazy
            .compactMap { Self.firstLine(containing: $0, in: lines, from: session) }
            .first
        let weeklyRemaining = week.flatMap { Self.percent(after: $0, in: lines) }
        let fiveHourReset = extractResetDate(after: session, in: lines)
        let weeklyReset = week.flatMap { extractResetDate(after: $0, in: lines) }

        var windows = [
            UsageWindow(
                id: "five_hour",
                name: "5-Hour",
                compactLabel: "5h",
                utilization: Double(100 - fiveHourRemaining) / 100.0,
                resetTime: fiveHourReset
            )
        ]

        if let weeklyRemaining {
            windows.append(
                UsageWindow(
                    id: "seven_day",
                    name: "Weekly",
                    compactLabel: "w",
                    utilization: Double(100 - weeklyRemaining) / 100.0,
                    resetTime: weeklyReset
                )
            )
        }

        return ServiceUsage(
            id: "claude",
            displayName: "Claude Code",
            shortLabel: "CC",
            windows: windows,
            lastUpdated: Date(),
            error: nil
        )
    }

    private func normalized(_ output: String) -> String {
        TerminalScreen.render(output)
    }

    private func detectError(in text: String) -> UsageError? {
        let lowercased = text.lowercased()

        if Self.trustMarkers.contains(where: lowercased.contains) {
            return .networkError(Self.trustRequiredMessage)
        }

        if Self.loginMarkers.contains(where: lowercased.contains) {
            return .noCredentials("Claude Code: not logged in")
        }

        if lowercased.contains("session expired") {
            return .authExpired("Claude Code: session expired - please re-login in Claude Code")
        }

        return nil
    }

    private static func lastLine(containing label: String, in lines: [String]) -> Int? {
        let label = label.lowercased()
        return lines.lastIndex { $0.lowercased().contains(label) }
    }

    private static func firstLine(containing label: String, in lines: [String], from start: Int) -> Int? {
        let label = label.lowercased()
        return lines[start...].firstIndex { $0.lowercased().contains(label) }
    }

    /// The first percentage within the few lines that belong to the label at `index`.
    private static func percent(after index: Int, in lines: [String]) -> Int? {
        for candidate in lines[index...].prefix(4) {
            if let percent = percentFromLine(candidate) {
                return percent
            }
        }
        return nil
    }

    private static func percentFromLine(_ line: String) -> Int? {
        let pattern = #"([0-9]{1,3})\s*%\s*(used|left)"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }

        let range = NSRange(line.startIndex..<line.endIndex, in: line)
        guard let match = regex.firstMatch(in: line, options: [], range: range),
              let valueRange = Range(match.range(at: 1), in: line),
              let kindRange = Range(match.range(at: 2), in: line),
              let value = Int(line[valueRange]) else {
            return nil
        }

        let kind = line[kindRange].lowercased()
        return kind.contains("used") ? max(0, 100 - value) : value
    }

    private func extractResetDate(after index: Int, in lines: [String]) -> Date? {
        for candidate in lines[index...].prefix(4) where candidate.lowercased().contains("reset") {
            if let date = parseResetDate(from: candidate) {
                return date
            }
        }
        return nil
    }

    private func parseResetDate(from line: String) -> Date? {
        if let isoDate = parseISOResetDate(from: line) {
            return isoDate
        }
        return parseHumanResetDate(from: line)
    }

    private func parseISOResetDate(from line: String) -> Date? {
        let pattern = #"(20[0-9]{2}-[0-9]{2}-[0-9]{2}T[^ ]+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(
                in: line,
                range: NSRange(line.startIndex..<line.endIndex, in: line)
              ),
              let range = Range(match.range(at: 1), in: line) else {
            return nil
        }

        let dateString = String(line[range])
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: dateString) {
            return date
        }

        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: dateString)
    }

    // Parses "Resets 9:40pm (Europe/Madrid)" or "Resets Nov 13, 2pm (America/New_York)".
    // No date token => the next occurrence of that local time (today if still future, else tomorrow).
    private func parseHumanResetDate(from line: String) -> Date? {
        guard let clock = parseClockTime(in: line) else { return nil }

        let timeZone = firstCaptureGroup(#"\(([A-Za-z]+(?:[/_\-][A-Za-z_]+)+)\)"#, in: line)
            .flatMap { TimeZone(identifier: $0) } ?? .current
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone

        let nowDate = now()
        var components = calendar.dateComponents([.year, .month, .day], from: nowDate)
        components.hour = clock.hour
        components.minute = clock.minute
        components.second = 0

        let monthDay = parseMonthDay(in: line)
        if let monthDay {
            components.month = monthDay.month
            components.day = monthDay.day
        }

        guard var candidate = calendar.date(from: components) else { return nil }

        if monthDay == nil {
            if candidate <= nowDate {
                candidate = calendar.date(byAdding: .day, value: 1, to: candidate) ?? candidate
            }
        } else if candidate < nowDate {
            // A dated reset already past this year resolves to next year.
            components.year = (components.year ?? 0) + 1
            candidate = calendar.date(from: components) ?? candidate
        }

        return candidate
    }

    private func parseClockTime(in line: String) -> (hour: Int, minute: Int)? {
        let pattern = #"([0-9]{1,2})(?::([0-9]{2}))?\s*(am|pm)"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(
                in: line,
                range: NSRange(line.startIndex..<line.endIndex, in: line)
              ),
              let hourRange = Range(match.range(at: 1), in: line),
              var hour = Int(line[hourRange]),
              let meridiemRange = Range(match.range(at: 3), in: line) else {
            return nil
        }

        var minute = 0
        if let minuteRange = Range(match.range(at: 2), in: line), let parsed = Int(line[minuteRange]) {
            minute = parsed
        }

        let meridiem = line[meridiemRange].lowercased()
        if meridiem == "pm" && hour != 12 { hour += 12 }
        if meridiem == "am" && hour == 12 { hour = 0 }

        return (hour, minute)
    }

    private func parseMonthDay(in line: String) -> (month: Int, day: Int)? {
        let months = ["jan", "feb", "mar", "apr", "may", "jun",
                      "jul", "aug", "sep", "oct", "nov", "dec"]
        let pattern = #"([A-Za-z]{3})[a-z]*\s+([0-9]{1,2})"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }

        let fullRange = NSRange(line.startIndex..<line.endIndex, in: line)
        for match in regex.matches(in: line, range: fullRange) {
            guard let monthRange = Range(match.range(at: 1), in: line),
                  let dayRange = Range(match.range(at: 2), in: line),
                  let monthIndex = months.firstIndex(of: line[monthRange].lowercased()),
                  let day = Int(line[dayRange]) else {
                continue
            }
            return (month: monthIndex + 1, day: day)
        }
        return nil
    }

    private func firstCaptureGroup(_ pattern: String, in line: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(
                in: line,
                range: NSRange(line.startIndex..<line.endIndex, in: line)
              ),
              let range = Range(match.range(at: 1), in: line) else {
            return nil
        }
        return String(line[range])
    }
}
