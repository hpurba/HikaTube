import Foundation

/// Absolute API timestamps stay canonical; experimental provider ages are display text only.
public enum PublishedTimeFormat {
    public static func date(from timestamp: String?) -> Date? {
        guard let timestamp else { return nil }
        let value = timestamp.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.count <= 80 else { return nil }
        let pattern = #"^[0-9]{4}-(0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01])T([01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9](\.[0-9]{1,9})?(Z|[+-]([01][0-9]|2[0-3]):[0-5][0-9])$"#
        guard value.range(of: pattern, options: .regularExpression) != nil else { return nil }
        // ISO8601DateFormatter normalizes impossible days (e.g. February 30).
        let calendarDate = DateFormatter()
        calendarDate.locale = Locale(identifier: "en_US_POSIX")
        calendarDate.calendar = Calendar(identifier: .gregorian)
        calendarDate.timeZone = TimeZone(secondsFromGMT: 0)
        calendarDate.dateFormat = "yyyy-MM-dd"
        calendarDate.isLenient = false
        guard calendarDate.date(from: String(value.prefix(10))) != nil else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: value) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: value)
    }

    public static func relative(publishedAt: String?, providerText: String? = nil, now: Date = Date()) -> String? {
        guard let published = date(from: publishedAt) else { return cleanProviderText(providerText) }
        let elapsed = now.timeIntervalSince(published)
        // Future publication is not a completed upload; never label it "ago".
        guard elapsed.isFinite, elapsed >= 0 else { return nil }
        if elapsed < 60 { return "Just now" }
        let units: [(seconds: Double, name: String)] = [
            (365 * 86_400, "year"), (30 * 86_400, "month"), (7 * 86_400, "week"),
            (86_400, "day"), (3_600, "hour"), (60, "minute")
        ]
        for unit in units where elapsed >= unit.seconds {
            let value = elapsed / unit.seconds
            guard value < Double(Int.max) else { return nil }
            let count = Int(value)
            return "\(count) \(unit.name)\(count == 1 ? "" : "s") ago"
        }
        return nil
    }

    private static func cleanProviderText(_ value: String?) -> String? {
        guard let value else { return nil }
        let bounded = value.prefix(80).filter { character in
            character.isWhitespace || !character.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
        }
        let clean = bounded.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return clean.isEmpty ? nil : clean
    }
}
