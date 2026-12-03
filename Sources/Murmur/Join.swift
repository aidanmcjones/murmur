import AppKit

/// Punctuation fixes on the whole dictation, for every mode (det, LLM, timeout). Character scans rather than
/// regexes so the Windows port (murmur-core punct.rs) matches exactly.
enum Punct {
    static let abbrevs: Set<String> = ["etc", "vs", "approx", "al", "cf", "ca", "fig", "no", "vol", "pp", "dept", "est",
                                       "inc", "ltd", "co", "jr", "sr", "st", "mr", "mrs", "ms", "dr", "prof"]
    static let titles: Set<String> = ["Dr", "Mr", "Mrs", "Ms", "Prof"]
    static let pronouns: Set<String> = ["i", "we", "you", "he", "she", "they", "it"]

    static func polish(_ text: String, vocab: [String]) -> String {
        if text.isEmpty { return text }
        var c = collapse(Array(text))
        c = pausePeriods(c, vocab: vocab)
        c = titlePeriods(c)
        c = finalPeriod(c)
        c = fragment(c)
        return String(c)
    }

    private static func isWordChar(_ ch: Character) -> Bool { ch.isLetter || ch.isNumber }

    /// End (exclusive) of the letter run starting at `s`.
    private static func letterRun(_ c: [Character], from s: Int) -> Int {
        var e = s
        while e < c.count, c[e].isLetter { e += 1 }
        return e
    }

    /// ",," -> ","; "[,;:] ?[.!?]" before whitespace/end -> the terminal; "<letter>.." before whitespace/end -> ".".
    static func collapse(_ c: [Character]) -> [Character] {
        var a: [Character] = []
        for ch in c where !(ch == "," && a.last == ",") { a.append(ch) }
        var b: [Character] = []
        var i = 0
        while i < a.count {
            if ",;:".contains(a[i]) {
                var j = i + 1
                if j < a.count, a[j] == " " { j += 1 }
                if j < a.count, ".!?".contains(a[j]), j + 1 >= a.count || a[j + 1].isWhitespace { i = j; continue }
            }
            b.append(a[i]); i += 1
        }
        var out: [Character] = []
        i = 0
        while i < b.count {
            if b[i] == ".", i + 1 < b.count, b[i + 1] == ".", i > 0, b[i - 1].isLetter, i + 2 >= b.count || b[i + 2].isWhitespace {
                out.append("."); i += 2; continue
            }
            out.append(b[i]); i += 1
        }
        return out
    }

    /// Token at `s` looks like code (npm-run, foo_bar, main.swift, pip3; trailing punctuation ignored) or is a
    /// vocabulary term.
    private static func codeToken(_ c: [Character], from s: Int, vocab: [String]) -> Bool {
        var e = s
        while e < c.count, !c[e].isWhitespace { e += 1 }
        var t = Array(c[s..<e])
        while let l = t.last, ".,;:!?".contains(l) { t.removeLast() }
        if t.contains(where: { "-_.".contains($0) || $0.isNumber }) { return true }
        let w = String(t)
        return vocab.contains(where: { $0 == w || $0.split(separator: " ").first.map(String.init) == w })
    }

    /// "<word of 2+ letters>. <lowercase>" -> drop the period (a pause the ASR read as a sentence end), unless the
    /// next token is code or a vocabulary term ("Run the tests. npm test").
    static func pausePeriods(_ c: [Character], vocab: [String]) -> [Character] {
        var out: [Character] = []
        var i = 0
        while i < c.count {
            guard c[i].isLetter, i == 0 || !(isWordChar(c[i - 1]) || c[i - 1] == ".") else { out.append(c[i]); i += 1; continue }
            let e = letterRun(c, from: i)
            out.append(contentsOf: c[i..<e])
            if e - i >= 2, e + 2 < c.count, c[e] == ".", c[e + 1] == " ", c[e + 2].isLetter, c[e + 2].isLowercase,
               !abbrevs.contains(String(c[i..<e]).lowercased()), !codeToken(c, from: e + 2, vocab: vocab) {
                i = e + 1  // skip the period
            } else { i = e }
        }
        return out
    }

    /// "Dr Nieu" -> "Dr. Nieu".
    static func titlePeriods(_ c: [Character]) -> [Character] {
        var out: [Character] = []
        var i = 0
        while i < c.count {
            guard c[i].isLetter, i == 0 || !isWordChar(c[i - 1]) else { out.append(c[i]); i += 1; continue }
            let e = letterRun(c, from: i)
            out.append(contentsOf: c[i..<e])
            if titles.contains(String(c[i..<e])), e + 1 < c.count, c[e] == " ", c[e + 1].isUppercase { out.append(".") }
            i = e
        }
        return out
    }

    /// True when the "." at `i` ends an abbreviation (etc., Dr.) or a dotted token (e.g., U.S.).
    static func abbrevDot(_ c: [Character], _ i: Int) -> Bool {
        var s = i
        while s > 0, c[s - 1].isLetter { s -= 1 }
        if s == i { return false }
        if s > 0, c[s - 1] == "." { return true }
        return abbrevs.contains(String(c[s..<i]).lowercased())
    }

    /// Two or more sentences and the last one (3+ words) lacks its period -> append ".".
    static func finalPeriod(_ c: [Character]) -> [Character] {
        guard let l = c.last, isWordChar(l) else { return c }
        var last = -1
        var i = 0
        while i + 2 < c.count {
            if ".!?".contains(c[i]), c[i + 1] == " ", c[i + 2].isUppercase, !(c[i] == "." && abbrevDot(c, i)) { last = i }
            i += 1
        }
        guard last >= 0 else { return c }
        let words = String(c[(last + 1)...]).split(whereSeparator: { $0.isWhitespace }).count
        return words >= 3 ? c + ["."] : c
    }

    /// "Sounds good." -> "Sounds good": a one-word fragment, or a two-word one not led by a pronoun ("I agree."
    /// keeps it), loses its single period.
    static func fragment(_ c: [Character]) -> [Character] {
        let n = c.count
        guard n >= 2, c[n - 1] == ".", c[n - 2] != "." else { return c }
        if c[0..<(n - 1)].contains(where: { ".!?".contains($0) }) { return c }
        let words = String(c).split(whereSeparator: { $0.isWhitespace })
        guard (1...2).contains(words.count) else { return c }
        if words.count == 2, pronouns.contains(words[0].lowercased()) { return c }
        if abbrevDot(c, n - 1) { return c }
        return Array(c[0..<(n - 1)])
    }
}

/// Fits a dictation into the text around the caret: first-word case, leading space, trailing punctuation/space.
enum Join {
    enum Lead: String { case unknown, start, mid, neutral }

    static let closers: Set<Character> = ["\"", "'", "\u{201D}", "\u{2019}", ")", "]"]
    static let midAbbrevs: Set<String> = ["e.g", "i.e", "vs", "cf", "dr", "mr", "mrs", "ms", "prof"]
    static let midChars: Set<Character> = [",", ";", ":", "(", "\u{2013}", "\u{2014}", "-", "&", "/"]
    static let noSpaceAfter: Set<Character> = ["(", "[", "{", "\u{201C}", "\u{2018}", "/", "\u{2014}"]
    static let noSpaceBefore: Set<Character> = [",", ".", ";", ":", "!", "?", ")", "]", "}", "%", "\u{201D}", "\u{2019}"]
    static let pronounI: Set<String> = ["I", "I'm", "I'll", "I've", "I'd"]

    /// Capitalized-only words (web2 + propernames): "Texas", "Friday", "John" stay capitalized mid-sentence.
    static let propers: Set<String> = Set(Res.text("propers", "txt").split(whereSeparator: { $0.isNewline }).map(String.init))
    /// First names (/usr/share/dict/propernames), some also common words: "Mark, can you" keeps "Mark" when addressed.
    static let firstNames: Set<String> = Set(Res.text("firstnames", "txt").split(whereSeparator: { $0.isNewline }).map(String.init))

    static func known(_ w: String) -> Bool { !VocabDiff.unknownToSpellChecker(w) }

    private static func isBullet(_ line: [Character]) -> Bool {
        if line.count == 1, "-*\u{2022}".contains(line[0]) { return true }
        guard line.count >= 2, ".)".contains(line[line.count - 1]) else { return false }
        return line.dropLast().allSatisfy { $0.isASCII && $0.isNumber }
    }

    static func lead(_ before: String?) -> Lead {
        guard let before else { return .unknown }
        var b = Array(before)
        while let l = b.last, l == " " || l == "\t" { b.removeLast() }
        guard let last = b.last else { return .start }
        if last.isNewline { return .start }
        var line = b[((b.lastIndex(where: { $0.isNewline }) ?? -1) + 1)...]
        while let f = line.first, f == " " || f == "\t" { line = line.dropFirst() }
        if isBullet(Array(line)) { return .start }
        var i = b.count - 1
        while i >= 0, closers.contains(b[i]) { i -= 1 }
        if i >= 0, ".!?".contains(b[i]) {
            if b[i] == "." {
                var s = i
                while s > 0, b[s - 1].isLetter || b[s - 1] == "." { s -= 1 }
                if midAbbrevs.contains(String(b[s..<i]).lowercased()) { return .mid }
            }
            return .start
        }
        if last.isLetter || last.isNumber || midChars.contains(last) { return .mid }
        return .neutral
    }

    /// Lowercases a sentence-case common word ("Grocery" -> "grocery"); keeps I, proper nouns and vocabulary.
    private static func lowerFirst(_ c: inout [Character], vocab: [String]) {
        var e = 0
        while e < c.count, c[e].isLetter || c[e] == "'" || c[e] == "\u{2019}" { e += 1 }
        guard e > 0, c[0].isLetter, c[0].isUppercase else { return }
        if e < c.count, c[e].isNumber { return }
        let word = String(c[0..<e])
        guard word.dropFirst().allSatisfy({ !$0.isLetter || $0.isLowercase }) else { return }
        if pronounI.contains(word.replacingOccurrences(of: "\u{2019}", with: "'")) { return }
        let base = String(word.prefix(while: { $0 != "'" && $0 != "\u{2019}" }))
        if base.isEmpty || propers.contains(base) { return }
        if e < c.count, c[e] == ",", firstNames.contains(base) { return }
        if vocab.contains(where: { $0.split(separator: " ").first.map(String.init) == base || $0 == word }) { return }
        guard known(word.lowercased()) else { return }
        c.replaceSubrange(0..<1, with: Array(String(c[0]).lowercased()))
    }

    private static func upperFirst(_ c: inout [Character]) {
        guard let f = c.first, f.isLetter, f.isLowercase else { return }
        var e = 0
        while e < c.count, c[e].isLetter { e += 1 }
        if c[0..<e].contains(where: { $0.isUppercase }) { return }  // iPhone, eBay
        var t = 0
        while t < c.count, !c[t].isWhitespace { t += 1 }
        for k in 0..<t {  // me@example.com, a/b, foo_bar, 3d, example.com
            if "@/_".contains(c[k]) || c[k].isNumber { return }
            if c[k] == ".", k + 1 < t, c[k + 1].isLetter || c[k + 1].isNumber { return }
        }
        c.replaceSubrange(0..<1, with: Array(String(f).uppercased()))
    }

    /// Last whitespace token (final "." removed) is an abbreviation or dotted (etc., a.m., e.g., U.S.).
    private static func endsWithAbbrev(_ c: [Character]) -> Bool {
        guard c.last == "." else { return false }
        var s = c.count - 1
        while s > 0, !c[s - 1].isWhitespace { s -= 1 }
        let tok = String(c[s..<(c.count - 1)].drop(while: { !$0.isLetter })).lowercased()
        return tok.contains(".") || Punct.abbrevs.contains(tok)
    }

    /// Text attaches to the left with no space: closing punctuation, or a dot run followed by whitespace/end
    /// ("..." yes, ".gitignore" no).
    private static func gluesLeft(_ c: [Character]) -> Bool {
        guard let f = c.first else { return false }
        if f != "." { return noSpaceBefore.contains(f) }
        var i = 0
        while i < c.count, c[i] == "." { i += 1 }
        return i == c.count || c[i].isWhitespace
    }

    static func fit(_ text: String, before: String?, after: String?, vocab: [String]) -> String {
        if text.isEmpty { return text }
        var c = Array(text)
        switch lead(before) {
        case .start: upperFirst(&c)
        case .mid: lowerFirst(&c, vocab: vocab)
        case .unknown, .neutral: break
        }
        if let before, let l = before.last, !l.isWhitespace, !noSpaceAfter.contains(l), !gluesLeft(c) {
            c.insert(" ", at: 0)
        }
        if let after, let f0 = after.first, !f0.isNewline {
            if let a0 = after.first(where: { $0 != " " && $0 != "\t" }) {
                if (a0.isLetter && a0.isLowercase) || a0.isNumber {
                    let n = c.count
                    if c.last == ".", !(n >= 2 && c[n - 2] == "."), !endsWithAbbrev(c) { c.removeLast() }
                } else if ",.;:!?".contains(a0), let l = c.last, ".!?,;:".contains(l) {
                    c.removeLast()
                }
            }
            if f0.isLetter || f0.isNumber || f0 == "(" || f0 == "\u{201C}", let l = c.last, !l.isWhitespace { c.append(" ") }
        }
        return String(c)
    }
}
