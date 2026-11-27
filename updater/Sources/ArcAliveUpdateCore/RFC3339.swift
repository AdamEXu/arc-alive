import Foundation

public enum RFC3339 {
    public static func parse(_ string: String) -> Date? {
        guard string.count == 20 else { return nil }
        let formatter = makeFormatter()
        guard let date = formatter.date(from: string), formatter.string(from: date) == string else {
            return nil
        }
        return date
    }

    public static func format(_ date: Date) -> String {
        makeFormatter().string(from: date)
    }

    private static func makeFormatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss'Z'"
        formatter.isLenient = false
        return formatter
    }
}
