import Foundation

/// "20" and "twenty" are said the same, so the recognizer can't tell which form an edit named.
extension Pipeline {
    struct WrittenNumber: Equatable {
        var range: Range<String.Index>, text: String, value: Int, ordinal: Bool, digits: Bool
        func same(as n: WrittenNumber) -> Bool { value == n.value && ordinal == n.ordinal }
    }

    private static let numerals = try! NSRegularExpression(
        pattern: #"(?<![\p{L}\p{N}$€£#.,:/\-])(\d{1,3}(?:,\d{3})+|\d{1,9})(st|nd|rd|th)?(?![\p{L}\p{N}%:/\-]|[.,]\d)"#)

    /// The whole numbers of `s`, in digits ("20", "3rd") or words ("forty-five", "third"), in order. Prices, times, decimals
    /// and number words that aren't one number ("twelve fifty") are left out.
    static func writtenNumbers(_ s: String) -> [WrittenNumber] {
        let all = NSRange(s.startIndex..., in: s)
        var found = numerals.matches(in: s, range: all).compactMap { m -> WrittenNumber? in
            guard let range = Range(m.range, in: s), let digits = Range(m.range(at: 1), in: s), let value = Int(s[digits].filter(\.isNumber)) else { return nil }
            return WrittenNumber(range: range, text: String(s[range]), value: value, ordinal: m.range(at: 2).location != NSNotFound, digits: true)
        }
        let words = s.matches(of: /[A-Za-z]+/).map { (range: $0.range, text: $0.output.lowercased()) }
        var i = 0
        while i < words.count {
            guard isNumberWord(words[i].text) else { i += 1; continue }
            var j = i + 1
            func joined(_ k: Int) -> Bool {
                guard k < words.count else { return false }
                let gap = s[words[k - 1].range.upperBound..<words[k].range.lowerBound]
                return gap == "-" || !gap.isEmpty && gap.allSatisfy { $0 == " " }
            }
            while joined(j) {
                if isNumberWord(words[j].text) { j += 1 }
                else if words[j].text == "and", ["hundred", "thousand"].contains(words[j - 1].text), joined(j + 1), isNumberWord(words[j + 1].text) { j += 2 }
                else { break }
            }
            if let (value, ordinal) = parse(words[i..<j].map(\.text)) {
                let range = words[i].range.lowerBound..<words[j - 1].range.upperBound
                found.append(WrittenNumber(range: range, text: String(s[range]), value: value, ordinal: ordinal, digits: false))
            }
            i = j
        }
        return found.sorted { $0.range.lowerBound < $1.range.lowerBound }
    }

    /// `n` in its other form: "twenty" for "20", "3rd" for "third". Nil for words from 1,000 up: "1984" may be a year.
    static func otherForm(_ n: WrittenNumber) -> String? {
        if !n.digits {
            let digits = n.value >= 10_000 ? n.value.formatted(.number.locale(Locale(identifier: "en_US"))) : "\(n.value)"
            let suffix = (11...13).contains(n.value % 100) ? "th" : [1: "st", 2: "nd", 3: "rd"][n.value % 10] ?? "th"
            return digits + (n.ordinal ? suffix : "")
        }
        guard n.value < 1000 else { return nil }
        func word(_ v: Int, _ ordinal: Bool) -> String? {
            ordinal && v == 2 ? "second" : number.first { $0.value.value == v && $0.value.ordinal == ordinal }?.key
        }
        func below100(_ v: Int, _ ordinal: Bool) -> String? {
            if v < 20 || v % 10 == 0 { return word(v, ordinal) }
            return word(v - v % 10, false).flatMap { tens in word(v % 10, ordinal).map { tens + "-" + $0 } }
        }
        let (hundreds, rest) = (n.value / 100, n.value % 100)
        guard hundreds > 0 else { return below100(rest, n.ordinal) }
        guard let first = word(hundreds, false) else { return nil }
        if rest == 0 { return first + (n.ordinal ? " hundredth" : " hundred") }
        return below100(rest, n.ordinal).map { first + " hundred " + $0 }
    }

    private static func replacingNumbers(_ s: String, _ new: (WrittenNumber) -> String?) -> String {
        writtenNumbers(s).reversed().reduce(into: s) { out, n in
            // `n.range` stays valid: everything before it is unchanged.
            if let text = new(n) {
                let start = s.distance(from: s.startIndex, to: n.range.lowerBound), length = s.distance(from: n.range.lowerBound, to: n.range.upperBound)
                let from = out.index(out.startIndex, offsetBy: start)
                out.replaceSubrange(from..<out.index(from, offsetBy: length), with: text)
            }
        }
    }

    private static let spellOut = try! NSRegularExpression(
        pattern: #"^\s*(?:please\s+)?spell(?:ed)?\s+out\s+(\S.*?)[\s.!?]*$"#, options: .caseInsensitive)

    /// "Spell out the numbers" as "write the numbers as words", and "spell out 20" as "change 20 to twenty": the edit model
    /// gives a text with several numbers back unchanged for the first of each.
    private static func numbersSpelledOut(_ utterance: String, selection: String) -> String? {
        let ns = utterance as NSString
        guard let m = spellOut.firstMatch(in: utterance, range: NSRange(location: 0, length: ns.length)) else { return nil }
        let what = ns.substring(with: m.range(at: 1)), words = SpeechMetrics.words(what)
        if words.last == "numbers", words.dropLast().allSatisfy({ ["all", "the", "these", "those"].contains($0) }) { return "write \(what) as words" }
        guard let n = writtenNumbers(what).first, n.text == droppingPointer(what),
              let there = writtenNumbers(selection).first(where: { $0.digits && $0.same(as: n) }), let form = otherForm(there) else { return nil }
        return "change \(there.text) to \(form)"
    }

    /// "change X to Y" with X's numbers as the selection writes them: "change 20 to 30" over "twenty" is "change twenty to
    /// 30". A number said twice ("change 20 to 20") asks for its other form, so Y gets the one the selection doesn't have.
    /// As said when that finds no X in the selection, or the number is also another word ("change two to two": "too").
    static func numbersAsWritten(_ utterance: String, selection: String) -> String {
        let ns = utterance as NSString
        if let asked = numbersSpelledOut(utterance, selection: selection) { return asked }
        guard changeParts(utterance) != nil,
              let m = change.firstMatch(in: utterance, range: NSRange(location: 0, length: ns.length)) else { return utterance }
        let rx = m.range(at: 1).location != NSNotFound ? m.range(at: 1) : m.range(at: 2), ry = m.range(at: 3)
        let (x, y) = (ns.substring(with: rx), ns.substring(with: ry))
        guard !writtenNumbers(x).isEmpty else { return utterance }
        let there = writtenNumbers(selection)
        var named = x
        if occurrences(of: droppingPointer(x), in: selection) == 0 {
            named = replacingNumbers(x) { n in there.first { $0.same(as: n) }?.text }
            guard named != x, occurrences(of: droppingPointer(named), in: selection) > 0 else { return utterance }
        }
        let key = { (s: String) in
            SpeechMetrics.words(replacingNumbers(droppingPointer(trimmedSpan(s))) { "\($0.value)" + ($0.ordinal ? "th" : "") })
        }
        var wanted = y
        if key(x) == key(y) {
            let old = writtenNumbers(named), new = writtenNumbers(y)
            guard old.count == new.count else { return utterance }
            // Said twice, it is the word itself that's named, without "the".
            named = droppingPointer(named)
            wanted = droppingPointer(y)
            let sameWord = zip(old, new).contains { !$0.digits && !$1.digits && !Homophones.of($0.text).isEmpty }
            if !sameWord {
                var forms = old.compactMap(otherForm)
                guard forms.count == old.count else { return utterance }
                wanted = replacingNumbers(wanted) { _ in forms.popLast() }  // it goes from the last to the first
                // At the start of a sentence the words get a capital.
                if let at = selection.range(of: named, options: .caseInsensitive), wanted.first?.isLowercase == true, named.first?.isNumber == true,
                   selection[..<at.lowerBound].last(where: { !$0.isWhitespace || $0.isNewline }).map({ ".!?\n".contains($0) }) ?? true {
                    wanted = wanted.prefix(1).uppercased() + wanted.dropFirst()
                }
            }
        }
        return (ns.replacingCharacters(in: ry, with: wanted) as NSString).replacingCharacters(in: rx, with: named)
    }
}
