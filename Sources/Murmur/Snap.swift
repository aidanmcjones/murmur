import Foundation

/// Deterministic vocabulary snap: a 1-3 word span the ASR misspelled ("Colabtree") becomes the dictionary term
/// ("Kolabtree") when it is close in spelling and starts with the same sound. Only unknown (non-dictionary) words are
/// ever snapped away, the term must normalize to >= 5 characters, and casing-only differences are left alone.
/// Context terms (names in the text around the caret) snap with a stricter threshold and are never persisted.
enum Snap {
    static let termThreshold = 0.85
    static let contextThreshold = 0.9
    /// Identical phonetic key: context names use the term threshold instead ("waldren" vs "Waldron").
    static let soundFloor = 0.85
    /// Context harvest window: last/first N words of the text before/after the caret.
    static let contextWords = 300

    private static let wordRe = try! NSRegularExpression(pattern: "[\\p{L}\\p{N}]+")

    private struct Cand { let term: String; let norm: [Character]; let key: String; let threshold: Double }

    static func similarity(_ a: [Character], _ b: [Character]) -> Double {
        let m = max(a.count, b.count)
        return m == 0 ? 1 : 1 - Double(VocabDiff.levenshtein(a, b)) / Double(m)
    }

    /// Capitalized or unknown words (normalized >= 5 chars, no digits) near the caret: names already in the document.
    static func harvest(before: String?, after: String?) -> [String] {
        var out: [String] = []
        var seen = Set<String>()
        func take(_ s: String, last: Bool) {
            let ns = s as NSString
            var ms = wordRe.matches(in: s, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range) }
            ms = last ? Array(ms.suffix(contextWords)) : Array(ms.prefix(contextWords))
            for w in ms {
                guard Fuzzy.norm(w).count >= 5, !w.contains(where: { $0.isNumber }) else { continue }
                let cap = w.first?.isUppercase ?? false
                guard cap || !Join.known(w.lowercased()) else { continue }
                if seen.insert(w.lowercased()).inserted { out.append(w) }
            }
        }
        if let before { take(before, last: true) }
        if let after { take(after, last: false) }
        return out
    }

    static func apply(_ text: String, terms: [String], context: [String] = []) -> String {
        let termSet = Set(terms.map { $0.lowercased() })
        var cands: [Cand] = []
        func add(_ t: String, _ th: Double) {
            let n = Fuzzy.norm(t)
            guard n.count >= 5 else { return }
            cands.append(Cand(term: t, norm: Array(n), key: VocabDiff.phoneticKey(n), threshold: th))
        }
        for t in terms { add(t, termThreshold) }
        for t in context where !termSet.contains(t.lowercased()) { add(t, contextThreshold) }
        guard !cands.isEmpty else { return text }
        let allNorms = Set(terms.map(Fuzzy.norm) + cands.map { String($0.norm) })
        let maxLen = cands.map { $0.norm.count }.max() ?? 0
        let ns = text as NSString
        let words = wordRe.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { $0.range }
        func joined(_ i: Int, _ j: Int) -> Bool {  // same separator rule as Fuzzy.apply
            let gap = ns.substring(with: NSRange(location: words[i].upperBound, length: words[j].location - words[i].upperBound))
            return !gap.isEmpty && gap.allSatisfy { $0 == " " || $0 == "\t" || $0 == "-" || $0 == "\u{2013}" }
        }
        var hits: [(NSRange, String)] = []
        var i = 0
        while i < words.count {
            var best: (len: Int, term: String, sim: Double)?
            var acc = ""
            for len in 1...3 where i + len <= words.count {
                if len > 1, !joined(i + len - 2, i + len - 1) { break }
                let w = ns.substring(with: words[i + len - 1])
                let wn = Fuzzy.norm(w)
                // Never snap away a term itself, digits, or a real word.
                if allNorms.contains(wn) || w.contains(where: { $0.isNumber }) || Join.known(w.lowercased()) { break }
                acc += wn
                if acc.count > maxLen + 3 { break }
                if allNorms.contains(acc) { continue }  // span already equals a term (casing-only or another term)
                let a = Array(acc)
                let key = VocabDiff.phoneticKey(acc)
                for c in cands where key.first != nil && key.first == c.key.first {
                    let s = similarity(a, c.norm)
                    guard s >= c.threshold || (key == c.key && s >= soundFloor) else { continue }
                    if best == nil || s > best!.sim { best = (len, c.term, s) }
                }
            }
            if let b = best {
                hits.append((NSRange(location: words[i].location, length: words[i + b.len - 1].upperBound - words[i].location), b.term))
                i += b.len
            } else { i += 1 }
        }
        var out = text as NSString
        for (r, t) in hits.reversed() { out = out.replacingCharacters(in: r, with: t) as NSString }
        return out as String
    }

    /// Cases for --learn-selftest (terms, context before, input, expected).
    static let cases: [([String], String?, String, String)] = [
        (["Kolabtree"], nil, "take control of my Colabtree tab", "take control of my Kolabtree tab"),
        (["Kolabtree"], nil, "kolabtree is a site", "kolabtree is a site"),
        (["Niu"], nil, "I knew it was new and nice", "I knew it was new and nice"),
        (["Niu"], nil, "ask Dr. Nieu about it", "ask Dr. Nieu about it"),
        ([], "Notes from Dr. Waldron on Monday.", "ask waldren about it", "ask Waldron about it"),
        ([], "Notes from Dr. Waldron on Monday.", "the walled garden", "the walled garden"),
    ]

    static func selfTest() -> Int {
        var fails = 0
        for (terms, before, input, want) in cases {
            let got = apply(input, terms: terms, context: harvest(before: before, after: nil))
            let ok = got == want
            if !ok { fails += 1 }
            print("\(ok ? "PASS" : "FAIL") snap \"\(input)\" -> \"\(got)\"\(ok ? "" : " (expected \(want))")")
        }
        return fails
    }
}
