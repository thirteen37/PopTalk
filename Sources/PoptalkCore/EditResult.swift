import Foundation

public enum EditAction: String, Codable, Sendable { case replace, correct, edit, insertBefore, insertAfter }

public struct EditResult: Codable, Sendable, Equatable {
    public var action: EditAction
    public var text: String
    public var vocabulary: VocabTerm?
    public var remember: Bool

    public init(action: EditAction, text: String, vocabulary: VocabTerm? = nil, remember: Bool = false) {
        self.action = action
        self.text = text
        self.vocabulary = vocabulary
        self.remember = remember
    }

    // Without a JSON schema, models omit `remember` when it would be false.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(action: try c.decode(EditAction.self, forKey: .action), text: try c.decode(String.self, forKey: .text),
                  vocabulary: try c.decodeIfPresent(VocabTerm.self, forKey: .vocabulary),
                  remember: try c.decodeIfPresent(Bool.self, forKey: .remember) ?? false)
    }
}

public struct LLMError: Error, CustomStringConvertible {
    public var description: String
    public init(description: String) { self.description = description }
}

extension EditResult {
    /// Decodes the first balanced JSON object in `raw`, tolerating prose and code fences around it.
    public static func parse(_ raw: String) throws -> EditResult {
        let chars = Array(Pipeline.stripChatter(raw))
        guard let start = chars.firstIndex(of: "{") else { throw LLMError(description: "No JSON in reply") }
        var depth = 0, inString = false, escaped = false
        for i in start..<chars.count {
            let c = chars[i]
            if inString {
                if escaped { escaped = false } else if c == "\\" { escaped = true } else if c == "\"" { inString = false }
                continue
            }
            switch c {
            case "\"": inString = true
            case "{": depth += 1
            case "}":
                depth -= 1
                if depth == 0 {
                    return try JSONDecoder().decode(EditResult.self, from: Data(String(chars[start...i]).utf8))
                }
            default: break
            }
        }
        throw LLMError(description: "Unterminated JSON in reply")
    }
}
