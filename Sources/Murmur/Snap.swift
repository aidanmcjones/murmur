import Foundation

/// Deterministic vocabulary snap: a 1-3 word span the ASR misspelled ("Colabtree") becomes the dictionary term
/// ("Kolabtree") when it is close in spelling and starts with the same sound. Only unknown (non-dictionary) words are
/// ever snapped away, the term must normalize to >= 5 characters, and casing-only differences are left alone.
/// Context terms (names in the text around the caret) snap with a stricter threshold and are never persisted.
///
/// Spelling similarity is edit distance on `Fuzzy.norm` forms where a vowel-for-vowel substitution costs 0.5 only when
/// the longer form has >= 7 characters and the vowel is not the word's first ("waldren" vs "Waldron" = 0.93; Allen vs
/// Ellen and Karen vs Karin stay distinct), so a name seen once in the document snaps on a vowel slip but not on a different
/// spelling of a similar name ("Steven" vs "Stephen" = 0.71). The looser same-sound floor applies only to context names
/// seen at least twice.
enum Snap {
    static let termThreshold = 0.85
    static let contextThreshold = 0.9
    /// Identical phonetic key: context names seen >= `repeatedContext` times use this floor instead.
    static let soundFloor = 0.85
    static let repeatedContext = 2
    /// Context harvest window: last/first N words of the text before/after the caret.
    static let contextWords = 300
    /// Inflections of a term are left alone ("two Kolabtrees").
    static let suffixes = ["s", "es", "ed", "ing", "er"]

    private static let wordRe = try! NSRegularExpression(pattern: "[\\p{L}\\p{N}]+")

    private struct Cand { let term: String; let norm: [Character]; let key: String; let threshold: Double; let sound: Bool }

    static func similarity(_ a: [Character], _ b: [Character]) -> Double {
        let m = max(a.count, b.count)
        if m == 0 { return 1 }
        if a.isEmpty || b.isEmpty { return 0 }
        let vowels: Set<Character> = ["a", "e", "i", "o", "u"]
        // Half-cost vowel slips only in longer words (>= 7) and never on either word's first vowel:
        // "Allen"/"Ellen", "Karen"/"Karin" stay distinct names.
        let half = m >= 7
        let fa = a.firstIndex(where: { vowels.contains($0) }) ?? -1, fb = b.firstIndex(where: { vowels.contains($0) }) ?? -1
        var prev = (0...b.count).map(Double.init)
        for i in 1...a.count {
            var cur = [Double(i)] + Array(repeating: 0.0, count: b.count)
            for j in 1...b.count {
                let sub: Double = a[i - 1] == b[j - 1] ? 0 : (half && i - 1 != fa && j - 1 != fb && vowels.contains(a[i - 1]) && vowels.contains(b[j - 1]) ? 0.5 : 1)
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + sub)
            }
            prev = cur
        }
        return 1 - prev[b.count] / Double(m)
    }

    // MARK: known-word cache (NSSpellChecker is the per-paste cost)

    private static let cacheLock = NSLock()
    private static var knownCache: [String: Bool] = [:]
    static let knownCacheLimit = 5_000

    static func known(_ w: String) -> Bool {
        let l = w.lowercased()
        cacheLock.lock()
        if let k = knownCache[l] { cacheLock.unlock(); return k }
        cacheLock.unlock()
        let k = Join.known(l)
        cacheLock.lock()
        if knownCache.count >= knownCacheLimit { knownCache.removeAll(keepingCapacity: true) }
        knownCache[l] = k
        cacheLock.unlock()
        return k
    }

    /// A token glued to ". / @ _" is part of a URL, path, email or identifier ("colabtree.com", "x.waldren@y.com").
    /// A trailing "." counts only when a letter or digit follows it (a sentence-final word is fine).
    static func codeAdjacent(_ ns: NSString, _ r: NSRange) -> Bool {
        if r.location > 0, let p = Unicode.Scalar(ns.character(at: r.location - 1)), "./@_".unicodeScalars.contains(p) { return true }
        guard r.upperBound < ns.length, let n = Unicode.Scalar(ns.character(at: r.upperBound)) else { return false }
        if "/@_".unicodeScalars.contains(n) { return true }
        if n == ".", r.upperBound + 1 < ns.length {
            let c = Character(ns.substring(with: ns.rangeOfComposedCharacterSequence(at: r.upperBound + 1)))
            return c.isLetter || c.isNumber
        }
        return false
    }

    static func isInflection(_ n: String, of norms: Set<String>) -> Bool {
        suffixes.contains { n.count > $0.count && n.hasSuffix($0) && norms.contains(String(n.dropLast($0.count))) }
    }

    /// Names near the caret with how often they occur: capitalized words, or lowercase unknown words seen at least
    /// twice (a single lowercase unknown token is usually code). Normalized >= 5 chars, no digits, not glued to ./@_.
    static func harvest(before: String?, after: String?) -> [(term: String, count: Int)] {
        var order: [String] = []
        var first: [String: String] = [:]
        var counts: [String: Int] = [:]
        var capSeen: Set<String> = []
        func take(_ s: String, last: Bool) {
            let ns = s as NSString
            var rs = wordRe.matches(in: s, range: NSRange(location: 0, length: ns.length)).map { $0.range }
            rs = last ? Array(rs.suffix(contextWords)) : Array(rs.prefix(contextWords))
            for r in rs {
                let w = ns.substring(with: r)
                guard Fuzzy.norm(w).count >= 5, !w.contains(where: { $0.isNumber }), !codeAdjacent(ns, r) else { continue }
                let cap = w.first?.isUppercase ?? false
                guard cap || !known(w) else { continue }
                let k = w.lowercased()
                if first[k] == nil { first[k] = w; order.append(k) }
                if cap { capSeen.insert(k) }
                counts[k, default: 0] += 1
            }
        }
        if let before { take(before, last: true) }
        if let after { take(after, last: false) }
        return order.compactMap { k in
            let n = counts[k] ?? 0
            if !capSeen.contains(k), n < repeatedContext { return nil }
            return (first[k]!, n)
        }
    }

    static func apply(_ text: String, terms: [String], context: [(term: String, count: Int)] = []) -> String {
        let termSet = Set(terms.map { $0.lowercased() })
        var cands: [Cand] = []
        func add(_ t: String, _ th: Double, sound: Bool) {
            let n = Fuzzy.norm(t)
            guard n.count >= 5 else { return }
            cands.append(Cand(term: t, norm: Array(n), key: VocabDiff.phoneticKey(n), threshold: th, sound: sound))
        }
        for t in terms { add(t, termThreshold, sound: true) }
        for c in context where !termSet.contains(c.term.lowercased()) { add(c.term, contextThreshold, sound: c.count >= repeatedContext) }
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
                let r = words[i + len - 1]
                let w = ns.substring(with: r)
                let wn = Fuzzy.norm(w)
                // Never snap away a term or its inflection, digits, URL/path/email parts, or a real word.
                if allNorms.contains(wn) || isInflection(wn, of: allNorms) || w.contains(where: { $0.isNumber })
                    || codeAdjacent(ns, r) || known(w) { break }
                acc += wn
                if acc.count > maxLen + 3 { break }
                if allNorms.contains(acc) || isInflection(acc, of: allNorms) { continue }  // already a term (or casing-only)
                let a = Array(acc)
                let key = VocabDiff.phoneticKey(acc)
                for c in cands where key.first != nil && key.first == c.key.first {
                    let s = similarity(a, c.norm)
                    guard s >= c.threshold || (c.sound && key == c.key && s >= soundFloor) else { continue }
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
        (["Kolabtree"], nil, "two Kolabtrees and a Kolabtree's tab", "two Kolabtrees and a Kolabtree's tab"),
        (["Kolabtree"], nil, "visit colabtree.com or colabtree/x now", "visit colabtree.com or colabtree/x now"),
        (["Niu"], nil, "I knew it was new and nice", "I knew it was new and nice"),
        (["Niu"], nil, "ask Dr. Nieu about it", "ask Dr. Nieu about it"),
        ([], "Notes from Dr. Waldron on Monday.", "ask waldren about it", "ask Waldron about it"),
        ([], "Notes from Dr. Waldron on Monday.", "the Waldrons and the walled garden", "the Waldrons and the walled garden"),
        ([], "Notes from Dr. Waldron on Monday.", "mail x.waldren@y.com", "mail x.waldren@y.com"),
        ([], "Stephen said hi. Stephen again.", "ask Steven and Stefan", "ask Steven and Stefan"),
    ]

    static func selfTest() -> Int {
        var fails = 0
        for (terms, before, input, want) in cases {
            let got = apply(input, terms: terms, context: harvest(before: before, after: nil))
            let ok = got == want
            if !ok { fails += 1 }
            print("\(ok ? "PASS" : "FAIL") snap \"\(input)\" -> \"\(got)\"\(ok ? "" : " (expected \(want))")")
        }
        // Per-paste cost: ~50 terms + ~400 chars of context, warm known-word cache.
        let terms = (0..<50).map { "Termword\($0)" } + ["Kolabtree", "Supabase"]
        let ctx = String(repeating: "Notes from Dr. Waldron about the Kolabtree rollout and Supabase plans. ", count: 6).prefix(400)
        let input = "ask waldren to check the colabtree tab and the supabace logs before we ship the release tomorrow"
        _ = apply(input, terms: terms, context: harvest(before: String(ctx), after: nil))
        let n = 50
        let t0 = Date()
        for _ in 0..<n { _ = apply(input, terms: terms, context: harvest(before: String(ctx), after: nil)) }
        let ms = Date().timeIntervalSince(t0) * 1000 / Double(n)
        let ok = ms < 10
        if !ok { fails += 1 }
        print("\(ok ? "PASS" : "FAIL") snap-perf \(String(format: "%.2f", ms)) ms/paste (50 terms, 400 chars context)")
        return fails
    }
}
