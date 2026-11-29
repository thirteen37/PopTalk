import MLXLMCommon
import PoptalkCore

/// A decision request as prompt tokens (#75), token for token what training/decider_request.py `render` makes
/// (DecisionPromptTests checks decider_golden.jsonl's ids on E2B's tokenizer).
enum DecisionPrompt {
    /// Python's STATE_CAP_TOKENS: covers 95% of the training states (E2B tokens).
    static let stateCap = 1024

    /// Escapes the state, caps it, builds the message and applies the chat template (thinking off, generation prompt;
    /// the template emits `<bos>`).
    static func tokens(tokenizer: any Tokenizer, state: String, question: DecisionQuestion, cap: Int = stateCap) throws -> [Int] {
        try DecisionRequest.validate(question)
        let state = truncate(tokenizer: tokenizer, DecisionRequest.escape(state), cap: cap)
        let messages = DecisionRequest.messages(state: state, question: question).map { ["role": $0.role, "content": $0.content] }
        return try tokenizer.applyChatTemplate(messages: messages, tools: nil, additionalContext: ["enable_thinking": false])
    }

    /// Over `cap` tokens, keeps the head and tail `cap / 2` tokens, decoded, around " […] ". The cap counts state
    /// tokens only. A cut inside a multi-byte character decodes to U+FFFD, as in Python.
    static func truncate(tokenizer: any Tokenizer, _ state: String, cap: Int) -> String {
        let ids = tokenizer.encode(text: state, addSpecialTokens: false)
        guard ids.count > cap else { return state }
        return tokenizer.decode(tokenIds: Array(ids.prefix(cap / 2))) + " […] " + tokenizer.decode(tokenIds: Array(ids.suffix(cap / 2)))
    }

    /// The readout rows: the one token each answer is, the spellings base E2B emits first (bare `A`–`T`, lowercase
    /// `yes`/`no`).
    static func answerIds(tokenizer: any Tokenizer) throws -> (codes: [Int], yes: Int, no: Int) {
        func one(_ w: String) throws -> Int {
            let ids = tokenizer.encode(text: w, addSpecialTokens: false)
            guard ids.count == 1 else { throw LLMError(description: "decider: \(w) is \(ids.count) tokens") }
            return ids[0]
        }
        return (try DecisionRequest.codes.map(one), try one("yes"), try one("no"))
    }
}
