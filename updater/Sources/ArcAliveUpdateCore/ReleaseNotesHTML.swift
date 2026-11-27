import Foundation

public enum ReleaseNotesHTMLValidationError: Error, Equatable, CustomStringConvertible {
    case exceedsSizeLimit(byteCount: Int)
    case containsForbiddenSequence
    case malformed(String)
    case disallowedElement(String)
    case disallowedAttribute(element: String, attribute: String)
    case missingLinkTarget
    case insecureLinkTarget(String)

    public var description: String {
        switch self {
        case .exceedsSizeLimit(let byteCount): "exceeds 32 KB size limit (\(byteCount) bytes)"
        case .containsForbiddenSequence: "contains the forbidden sequence ]]>"
        case .malformed(let detail): "malformed HTML: \(detail)"
        case .disallowedElement(let element): "disallowed element <\(element)>"
        case .disallowedAttribute(let element, let attribute): "disallowed attribute \(attribute) on <\(element)>"
        case .missingLinkTarget: "link is missing an https target"
        case .insecureLinkTarget(let target): "link target is not a valid https URL: \(target)"
        }
    }
}

public struct ReleaseNotesHTML: Equatable, Sendable {
    public static let maximumUTF8ByteCount = 32 * 1024

    public let html: String

    public init(validating html: String) throws {
        try ReleaseNotesHTMLValidator.validate(html)
        self.html = html
    }
}

private enum ReleaseNotesHTMLValidator {
    private static let allowedElements: Set<String> = [
        "a", "code", "em", "h1", "h2", "h3", "h4", "h5", "h6", "li", "ol", "p", "strong", "ul"
    ]

    static func validate(_ html: String) throws {
        guard html.utf8.count <= ReleaseNotesHTML.maximumUTF8ByteCount else {
            throw ReleaseNotesHTMLValidationError.exceedsSizeLimit(byteCount: html.utf8.count)
        }
        guard !html.contains("]]>") else {
            throw ReleaseNotesHTMLValidationError.containsForbiddenSequence
        }

        let characters = Array(html)
        var index = 0
        var stack: [String] = []
        while index < characters.count {
            if characters[index] == "<" {
                index = try parseTag(characters, at: index, stack: &stack)
            } else if characters[index] == "&" {
                index = try validateEntity(characters, at: index)
            } else {
                index += 1
            }
        }
        guard stack.isEmpty else {
            throw ReleaseNotesHTMLValidationError.malformed("unclosed element <\(stack.last ?? "")>")
        }
    }

    private static func parseTag(_ characters: [Character], at start: Int, stack: inout [String]) throws -> Int {
        var index = start + 1
        guard index < characters.count else {
            throw ReleaseNotesHTMLValidationError.malformed("unterminated tag")
        }
        if characters[index] == "!" || characters[index] == "?" {
            throw ReleaseNotesHTMLValidationError.malformed("markup declarations are not allowed")
        }
        if characters[index] == "/" {
            index += 1
            let (name, afterName) = try parseTagName(characters, at: index)
            index = skipWhitespace(characters, from: afterName)
            guard index < characters.count, characters[index] == ">" else {
                throw ReleaseNotesHTMLValidationError.malformed("closing tag </\(name)> is malformed")
            }
            guard stack.last == name else {
                throw ReleaseNotesHTMLValidationError.malformed("unmatched closing tag </\(name)>")
            }
            stack.removeLast()
            return index + 1
        }

        let (name, afterName) = try parseTagName(characters, at: index)
        guard allowedElements.contains(name) else {
            throw ReleaseNotesHTMLValidationError.disallowedElement(name)
        }
        index = afterName
        var attributes: [String: String] = [:]
        while true {
            let afterWhitespace = skipWhitespace(characters, from: index)
            let hadWhitespace = afterWhitespace != index
            index = afterWhitespace
            guard index < characters.count else {
                throw ReleaseNotesHTMLValidationError.malformed("unterminated tag <\(name)>")
            }
            if characters[index] == ">" {
                index += 1
                break
            }
            if characters[index] == "/" {
                throw ReleaseNotesHTMLValidationError.malformed("self-closing syntax is not valid HTML for <\(name)>")
            }
            guard hadWhitespace else {
                throw ReleaseNotesHTMLValidationError.malformed("attributes in <\(name)> must be separated by whitespace")
            }
            let (attribute, afterAttribute) = try parseAttributeName(characters, at: index)
            guard allowedAttribute(attribute, isAllowedOn: name) else {
                throw ReleaseNotesHTMLValidationError.disallowedAttribute(element: name, attribute: attribute)
            }
            index = skipWhitespace(characters, from: afterAttribute)
            guard index < characters.count, characters[index] == "=" else {
                throw ReleaseNotesHTMLValidationError.malformed("attribute \(attribute) on <\(name)> has no value")
            }
            index = skipWhitespace(characters, from: index + 1)
            let (value, afterValue) = try parseAttributeValue(characters, at: index)
            guard attributes.updateValue(value, forKey: attribute) == nil else {
                throw ReleaseNotesHTMLValidationError.malformed("duplicate attribute \(attribute) on <\(name)>")
            }
            index = afterValue
        }

        if name == "a" {
            guard let target = attributes["href"] else {
                throw ReleaseNotesHTMLValidationError.missingLinkTarget
            }
            try validateLinkTarget(target)
            guard !stack.contains("a") else {
                throw ReleaseNotesHTMLValidationError.malformed("links must not be nested")
            }
        }
        stack.append(name)
        return index
    }

    private static func parseTagName(_ characters: [Character], at start: Int) throws -> (String, Int) {
        var index = start
        guard index < characters.count, isASCIILetter(characters[index]) else {
            throw ReleaseNotesHTMLValidationError.malformed("tag name expected")
        }
        while index < characters.count, isASCIIAlphanumeric(characters[index]) {
            index += 1
        }
        return (String(characters[start..<index]).lowercased(), index)
    }

    private static func parseAttributeName(_ characters: [Character], at start: Int) throws -> (String, Int) {
        var index = start
        guard index < characters.count, isASCIILetter(characters[index]) else {
            throw ReleaseNotesHTMLValidationError.malformed("attribute name expected")
        }
        while index < characters.count, isAttributeNameCharacter(characters[index]) {
            index += 1
        }
        return (String(characters[start..<index]).lowercased(), index)
    }

    private static func parseAttributeValue(_ characters: [Character], at start: Int) throws -> (String, Int) {
        var index = start
        guard index < characters.count else {
            throw ReleaseNotesHTMLValidationError.malformed("attribute value expected")
        }
        if characters[index] == "\"" || characters[index] == "'" {
            let quote = characters[index]
            index += 1
            let valueStart = index
            while index < characters.count, characters[index] != quote {
                if characters[index] == "<" {
                    throw ReleaseNotesHTMLValidationError.malformed("attribute values must not contain <")
                }
                index += 1
            }
            guard index < characters.count else {
                throw ReleaseNotesHTMLValidationError.malformed("unterminated quoted attribute value")
            }
            let raw = String(characters[valueStart..<index])
            return (try decodeEntities(raw), index + 1)
        }

        let valueStart = index
        while index < characters.count, !isWhitespace(characters[index]), characters[index] != ">" {
            if characters[index] == "<" || characters[index] == "\"" || characters[index] == "'" || characters[index] == "=" {
                throw ReleaseNotesHTMLValidationError.malformed("unquoted attribute value contains a reserved character")
            }
            index += 1
        }
        guard index > valueStart else {
            throw ReleaseNotesHTMLValidationError.malformed("attribute value expected")
        }
        let raw = String(characters[valueStart..<index])
        return (try decodeEntities(raw), index)
    }

    private static func validateEntity(_ characters: [Character], at start: Int) throws -> Int {
        var index = start + 1
        let entityStart = index
        while index < characters.count, characters[index] != ";", index - entityStart < 32 {
            guard isASCIIAlphanumeric(characters[index]) || characters[index] == "#" else {
                throw ReleaseNotesHTMLValidationError.malformed("invalid character reference")
            }
            index += 1
        }
        guard index < characters.count, characters[index] == ";", index > entityStart else {
            throw ReleaseNotesHTMLValidationError.malformed("unterminated character reference")
        }
        return index + 1
    }

    private static func decodeEntities(_ value: String) throws -> String {
        let characters = Array(value)
        var result = ""
        var index = 0
        while index < characters.count {
            guard characters[index] == "&" else {
                result.append(characters[index])
                index += 1
                continue
            }
            let entityStart = index
            let end = try validateEntity(characters, at: index)
            let entity = String(characters[(entityStart + 1)..<(end - 1)])
            result.append(decodedEntity(entity) ?? "&\(entity);")
            index = end
        }
        return result
    }

    private static func decodedEntity(_ entity: String) -> String? {
        switch entity {
        case "amp": return "&"
        case "lt": return "<"
        case "gt": return ">"
        case "quot": return "\""
        case "apos": return "'"
        case "nbsp": return "\u{00a0}"
        default:
            if entity.hasPrefix("#x") || entity.hasPrefix("#X"), let scalar = UInt32(entity.dropFirst(2), radix: 16) {
                return Unicode.Scalar(scalar).map { String($0) }
            }
            if entity.hasPrefix("#"), let scalar = UInt32(entity.dropFirst(), radix: 10) {
                return Unicode.Scalar(scalar).map { String($0) }
            }
            return nil
        }
    }

    private static func validateLinkTarget(_ target: String) throws {
        guard !target.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value == 0x7f }),
              let components = URLComponents(string: target),
              components.scheme?.lowercased() == "https",
              let host = components.host,
              !host.isEmpty else {
            throw ReleaseNotesHTMLValidationError.insecureLinkTarget(target)
        }
    }

    private static func allowedAttribute(_ attribute: String, isAllowedOn element: String) -> Bool {
        element == "a" && attribute == "href"
    }

    private static func skipWhitespace(_ characters: [Character], from start: Int) -> Int {
        var index = start
        while index < characters.count, isWhitespace(characters[index]) {
            index += 1
        }
        return index
    }

    private static func isWhitespace(_ character: Character) -> Bool {
        character == " " || character == "\t" || character == "\n" || character == "\r" || character == "\u{0c}"
    }

    private static func isASCIILetter(_ character: Character) -> Bool {
        guard let value = character.asciiValue else { return false }
        return (value >= UInt8(ascii: "a") && value <= UInt8(ascii: "z")) ||
            (value >= UInt8(ascii: "A") && value <= UInt8(ascii: "Z"))
    }

    private static func isASCIIAlphanumeric(_ character: Character) -> Bool {
        guard let value = character.asciiValue else { return false }
        return isASCIILetter(character) || (value >= UInt8(ascii: "0") && value <= UInt8(ascii: "9"))
    }

    private static func isAttributeNameCharacter(_ character: Character) -> Bool {
        isASCIIAlphanumeric(character) || character == "-" || character == "_" || character == ":" || character == "."
    }
}
