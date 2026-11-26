import Foundation

public enum CanonicalJSONError: Error, Equatable {
    case unsupportedValue(String)
}

public enum CanonicalJSON {
    public static func encode(_ value: Any) throws -> Data {
        var output = ""
        try encode(value, into: &output)
        return Data(output.utf8)
    }

    private static func encode(_ value: Any, into output: inout String) throws {
        switch value {
        case is NSNull:
            output += "null"
        case let dictionary as [String: Any]:
            let keys = dictionary.keys.sorted { lhs, rhs in
                lhs.utf8.lexicographicallyPrecedes(rhs.utf8)
            }
            output += "{"
            for (index, key) in keys.enumerated() {
                if index != 0 { output += "," }
                encodeString(key, into: &output)
                output += ":"
                try encode(dictionary[key] as Any, into: &output)
            }
            output += "}"
        case let array as [Any]:
            output += "["
            for (index, item) in array.enumerated() {
                if index != 0 { output += "," }
                try encode(item, into: &output)
            }
            output += "]"
        case let string as String:
            encodeString(string, into: &output)
        case let number as NSNumber:
            try encodeNumber(number, into: &output)
        default:
            throw CanonicalJSONError.unsupportedValue(String(describing: type(of: value)))
        }
    }

    private static func encodeNumber(_ number: NSNumber, into output: inout String) throws {
        if CFGetTypeID(number) == CFBooleanGetTypeID() {
            output += number.boolValue ? "true" : "false"
            return
        }
        let double = number.doubleValue
        let safeLimit = 9_007_199_254_740_991.0
        guard double.isFinite,
              double.rounded(.towardZero) == double,
              abs(double) <= safeLimit else {
            throw CanonicalJSONError.unsupportedValue("non-integer or unsafe number")
        }
        output += String(number.int64Value)
    }

    private static func encodeString(_ string: String, into output: inout String) {
        output += "\""
        for scalar in string.unicodeScalars {
            switch scalar.value {
            case 0x22:
                output += "\\\""
            case 0x5c:
                output += "\\\\"
            case 0x08:
                output += "\\b"
            case 0x09:
                output += "\\t"
            case 0x0a:
                output += "\\n"
            case 0x0c:
                output += "\\f"
            case 0x0d:
                output += "\\r"
            case 0x00...0x1f:
                output += String(format: "\\u%04x", scalar.value)
            default:
                output.unicodeScalars.append(scalar)
            }
        }
        output += "\""
    }
}
