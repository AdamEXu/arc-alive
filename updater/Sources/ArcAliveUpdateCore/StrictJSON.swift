import Foundation

public enum StrictJSON {
    // Callers run this only after JSONDecoder accepted the same bytes, so the input is known to be valid JSON.
    // JSONDecoder keeps the first of two duplicate keys while jq and Python keep the last; rejecting duplicates
    // means every parser that inspects a signed document sees the same values the client acts on.
    public static func problem(in data: Data) -> String? {
        let bytes = [UInt8](data)
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) || bytes.contains(0) || String(data: data, encoding: .utf8) == nil {
            return "document must be UTF-8 without a byte order mark"
        }

        struct Frame {
            let isObject: Bool
            var keys: Set<String> = []
            var expectingKey: Bool
        }
        let quote = UInt8(ascii: "\""), backslash = UInt8(ascii: "\\")
        var frames: [Frame] = []
        var index = 0
        while index < bytes.count {
            switch bytes[index] {
            case UInt8(ascii: "{"):
                frames.append(Frame(isObject: true, expectingKey: true))
            case UInt8(ascii: "["):
                frames.append(Frame(isObject: false, expectingKey: false))
            case UInt8(ascii: "}"), UInt8(ascii: "]"):
                if !frames.isEmpty { frames.removeLast() }
            case UInt8(ascii: ","):
                if let last = frames.indices.last, frames[last].isObject {
                    frames[last].expectingKey = true
                }
            case quote:
                let start = index
                index += 1
                while index < bytes.count, bytes[index] != quote {
                    if bytes[index] == backslash { index += 1 }
                    index += 1
                }
                guard index < bytes.count else { return "unterminated string" }
                if let last = frames.indices.last, frames[last].isObject, frames[last].expectingKey {
                    frames[last].expectingKey = false
                    let token = Data(bytes[start...index])
                    guard let key = (try? JSONSerialization.jsonObject(with: token, options: .fragmentsAllowed)) as? String else {
                        return "undecodable object key"
                    }
                    if !frames[last].keys.insert(key).inserted {
                        return "duplicate key \(key)"
                    }
                }
            default:
                break
            }
            index += 1
        }
        return nil
    }
}
