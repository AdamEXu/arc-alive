import Foundation

public enum NumericVersion {
    public static func components(_ string: String) -> [UInt64]? {
        let parts = string.split(separator: ".", omittingEmptySubsequences: false)
        guard !parts.isEmpty else { return nil }
        var result: [UInt64] = []
        for part in parts {
            guard !part.isEmpty, part.allSatisfy(\.isNumber), let value = UInt64(part) else {
                return nil
            }
            result.append(value)
        }
        return result
    }

    public static func compare(_ lhs: String, _ rhs: String) -> ComparisonResult? {
        guard let left = components(lhs), let right = components(rhs) else { return nil }
        let count = max(left.count, right.count)
        for index in 0..<count {
            let l = index < left.count ? left[index] : 0
            let r = index < right.count ? right[index] : 0
            if l < r { return .orderedAscending }
            if l > r { return .orderedDescending }
        }
        return .orderedSame
    }
}
