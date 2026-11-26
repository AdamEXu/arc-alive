import Foundation

enum RFC3339 {
    static func parse(_ string: String) -> Date? {
        guard string.count == 20 else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss'Z'"
        formatter.isLenient = false
        guard let date = formatter.date(from: string), formatter.string(from: date) == string else {
            return nil
        }
        return date
    }
}
