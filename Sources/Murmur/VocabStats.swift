import Foundation

/// Adaptive vocabulary state, kept in a sidecar (vocab_stats.json) because dictionary.json readers drop unknown fields.
/// `terms` is keyed by `Fuzzy.norm` of the spelling a dictionary entry produces (its replacement, else its phrase).
struct VocabStats: Codable, Equatable {
    struct Term: Codable, Equatable {
        var hits = 0
        /// Seconds since 1970 of the last dictation that produced the term (or when it was auto-added).
        var lastUsed: Double = 0
    }
    var terms: [String: Term] = [:]
    /// Times each correction pair (`pairKey`: normalized heard|wanted) was seen in the user's edits.
    var corrections: [String: Int] = [:]
    /// Pairs the user explicitly dismissed in the suggestion panel: never auto-added.
    var dismissed: [String] = []

    /// A correction pair seen this many times is added to the dictionary without asking.
    static let autoAddAt = 3
    /// Auto-added entries unused this long are pruned at launch; manual entries never are.
    static let pruneAfter: TimeInterval = 60 * 86_400

    /// Pair key on `Fuzzy.norm` forms, so "collab tree", "Colab tree" and "collab-tree" count as one correction.
    static func pairKey(_ heard: String, _ wanted: String) -> String { Fuzzy.norm(heard) + "|" + Fuzzy.norm(wanted) }

    static var url: URL { Paths.support.appendingPathComponent("vocab_stats.json") }

    /// Read-only callers: a missing or unreadable sidecar reads as empty (never written from here).
    static func load(from u: URL = url) -> VocabStats { loadStrict(from: u) ?? VocabStats() }

    /// nil when the file exists but cannot be read or decoded.
    static func loadStrict(from u: URL = url) -> VocabStats? {
        guard FileManager.default.fileExists(atPath: u.path) else { return VocabStats() }
        guard let d = try? Data(contentsOf: u) else { return nil }
        return try? JSONDecoder().decode(VocabStats.self, from: d)
    }

    func save(to u: URL = VocabStats.url) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        if let d = try? enc.encode(self) { try? d.write(to: u, options: .atomic) }
    }

    private static let lock = NSLock()

    /// Serialized load -> modify -> save of the app's sidecar. A corrupt sidecar is first moved to
    /// vocab_stats.json.bad (replacing an older .bad) and logged, then the stats start fresh.
    @discardableResult
    static func update<T>(at u: URL = url, log: Bool = true, _ f: (inout VocabStats) -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        var s: VocabStats
        if let l = loadStrict(from: u) {
            s = l
        } else {
            let bad = u.appendingPathExtension("bad")
            try? FileManager.default.removeItem(at: bad)
            let moved = (try? FileManager.default.moveItem(at: u, to: bad)) != nil
            if log { DebugLog.log("vocab: \(u.lastPathComponent) unreadable, \(moved ? "moved to \(bad.lastPathComponent)" : "backup failed"); starting fresh") }
            guard moved else { var tmp = VocabStats(); return f(&tmp) }  // could not back up: leave the file alone
            s = VocabStats()
        }
        let r = f(&s)
        s.save(to: u)
        return r
    }

    static func key(_ e: DictEntry) -> String {
        if let r = e.replacement, !r.isEmpty { return Fuzzy.norm(r) }
        return Fuzzy.norm(e.phrase)
    }

    mutating func touch(_ key: String, now: Date, hit: Bool) {
        guard !key.isEmpty else { return }
        var t = terms[key] ?? Term()
        if hit { t.hits += 1 }
        t.lastUsed = now.timeIntervalSince1970
        terms[key] = t
    }

    /// Counts every dictionary spelling present (whole word, any case) in the inserted text, snapped or replaced
    /// spans included. Returns the keys hit.
    @discardableResult
    mutating func recordHits(final: String, dictionary: [DictEntry], now: Date = Date()) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for e in dictionary {
            let s = (e.replacement?.isEmpty ?? true) ? e.phrase : e.replacement!
            let k = Self.key(e)
            guard !s.isEmpty, !k.isEmpty, !seen.contains(k) else { continue }
            let pat = "(?<![\\p{L}\\p{N}_])" + NSRegularExpression.escapedPattern(for: s) + "(?![\\p{L}\\p{N}_])"
            guard let re = try? NSRegularExpression(pattern: pat, options: [.caseInsensitive]),
                  re.firstMatch(in: final, range: NSRange(final.startIndex..., in: final)) != nil else { continue }
            seen.insert(k)
            touch(k, now: now, hit: true)
            out.append(k)
        }
        return out
    }

    /// Records one sighting of a correction; returns how many times the pair has now been seen.
    mutating func recordCorrection(heard: String, wanted: String) -> Int {
        let k = Self.pairKey(heard, wanted)
        corrections[k, default: 0] += 1
        return corrections[k]!
    }

    /// True when a pair seen `count` times should be added without the panel: 3rd sighting, never dismissed or rejected.
    func shouldAutoAdd(heard: String, wanted: String, count: Int, rejected: Set<String>) -> Bool {
        return count >= Self.autoAddAt && !rejected.contains(VocabDiff.pairKey(heard, wanted))
            && !dismissed.contains(Self.pairKey(heard, wanted))
    }

    mutating func dismiss(heard: String, wanted: String) {
        let k = Self.pairKey(heard, wanted)
        if !dismissed.contains(k) { dismissed.append(k) }
    }

    /// Drops auto-added entries whose term has not been used for `pruneAfter`; manual entries always stay.
    /// Auto entries with no usage record yet are kept (the caller stamps them).
    func prune(_ entries: [DictEntry], now: Date = Date()) -> [DictEntry] {
        entries.filter { e in
            guard e.auto == true, let t = terms[Self.key(e)] else { return true }
            return now.timeIntervalSince1970 - t.lastUsed <= Self.pruneAfter
        }
    }

    /// Plain vocabulary terms ordered by hits, then recency (stable for ties): Whisper prompt / LLM / boost order.
    func ranked(_ entries: [DictEntry]) -> [String] {
        let v = UserDictionary.vocabulary(entries)
        return v.enumerated().sorted { a, b in
            let x = terms[Fuzzy.norm(a.element)] ?? Term(), y = terms[Fuzzy.norm(b.element)] ?? Term()
            if x.hits != y.hits { return x.hits > y.hits }
            if x.lastUsed != y.lastUsed { return x.lastUsed > y.lastUsed }
            return a.offset < b.offset
        }.map { $0.element }
    }

    // MARK: Self-test (pure: injected dictionary, stats and rejected set; sidecar round-trip in a temp file)

    static func selfTest() -> Int {
        var fails = 0
        func check(_ name: String, _ ok: Bool) {
            if !ok { fails += 1 }
            print("\(ok ? "PASS" : "FAIL") adaptive-\(name)")
        }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        // 3rd sighting auto-adds (auto=true on both new entries); 1st and 2nd do not.
        var s = VocabStats()
        var dict: [DictEntry] = []
        var decisions: [Bool] = []
        for h in ["collab tree", "Colab tree", "collab-tree"] {
            let n = s.recordCorrection(heard: h, wanted: "Kolabtree")
            let go = s.shouldAutoAdd(heard: "collab tree", wanted: "Kolabtree", count: n, rejected: [])
            decisions.append(go)
            if go { UserDictionary.addLearned(heard: "collab tree", wanted: "Kolabtree", auto: true, to: &dict) }
        }
        check("third-time-auto-add", decisions == [false, false, true] && dict.count == 2 && dict.allSatisfy { $0.auto == true }
              && dict.contains { $0.phrase == "Kolabtree" && $0.replacement == nil })
        // Rejected (never) and dismissed pairs are not added however often they are seen.
        var r = VocabStats()
        var rd: [DictEntry] = []
        for _ in 0..<4 {
            let n = r.recordCorrection(heard: "glorp", wanted: "Zyntrex")
            if r.shouldAutoAdd(heard: "glorp", wanted: "Zyntrex", count: n, rejected: [VocabDiff.pairKey("glorp", "Zyntrex")]) {
                UserDictionary.addLearned(heard: "glorp", wanted: "Zyntrex", auto: true, to: &rd)
            }
        }
        r.dismiss(heard: "Frobnic", wanted: "frobnicator")
        for _ in 0..<4 {
            let n = r.recordCorrection(heard: "frobnic", wanted: "Frobnicator")
            if r.shouldAutoAdd(heard: "frobnic", wanted: "Frobnicator", count: n, rejected: []) {
                UserDictionary.addLearned(heard: "frobnic", wanted: "Frobnicator", auto: true, to: &rd)
            }
        }
        check("rejected-pair-not-added", rd.isEmpty && r.corrections[VocabStats.pairKey("glorp", "Zyntrex")] == 4)
        // 60-day prune removes stale auto entries only.
        var p = VocabStats()
        let old = Date(timeIntervalSince1970: now.timeIntervalSince1970 - 61 * 86_400)
        let recent = Date(timeIntervalSince1970: now.timeIntervalSince1970 - 59 * 86_400)
        p.touch(Fuzzy.norm("Staleterm"), now: old, hit: true)
        p.touch(Fuzzy.norm("Freshterm"), now: recent, hit: true)
        p.touch(Fuzzy.norm("Manualterm"), now: old, hit: true)
        let entries = [DictEntry(phrase: "Staleterm", auto: true), DictEntry(phrase: "stale term", replacement: "Staleterm", learned: true, auto: true),
                       DictEntry(phrase: "Freshterm", auto: true), DictEntry(phrase: "Manualterm"),
                       DictEntry(phrase: "Unstamped", auto: true)]
        let kept = p.prune(entries, now: now).map { $0.phrase }
        check("prune-60-days-auto-only", kept == ["Freshterm", "Manualterm", "Unstamped"])
        // Hits: snapped / replaced spellings count once per dictation, whole words only.
        var h = VocabStats()
        let hd = [DictEntry(phrase: "Kolabtree"), DictEntry(phrase: "collab tree", replacement: "Kolabtree", learned: true),
                  DictEntry(phrase: "Niu"), DictEntry(phrase: "Supabase")]
        let got = h.recordHits(final: "Open my Kolabtree tab, ask Dr. Niu; supabases", dictionary: hd, now: now)
        check("record-hits", got == ["kolabtre", "niu"] && h.terms["kolabtre"]?.hits == 1 && h.terms["supabase"] == nil)
        // Ranking: hits first, then recency, else dictionary order.
        h.touch("supabase", now: Date(timeIntervalSince1970: now.timeIntervalSince1970 + 10), hit: false)
        h.recordHits(final: "Niu again", dictionary: hd, now: now)
        check("ranked", h.ranked(hd + [DictEntry(phrase: "Zeta")]) == ["Niu", "Kolabtree", "Supabase", "Zeta"])
        // Sidecar round-trip, and dictionary entries keep `auto` through encode/decode.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("murmur-selftest-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var rt = h
        rt.dismiss(heard: "a", wanted: "b")
        _ = rt.recordCorrection(heard: "x", wanted: "Y")
        let f = dir.appendingPathComponent("vocab_stats.json")
        rt.save(to: f)
        let back = VocabStats.load(from: f)
        let de = (try? JSONEncoder().encode(entries)).flatMap { try? JSONDecoder().decode([DictEntry].self, from: $0) }
        let legacy = try? JSONDecoder().decode([DictEntry].self, from: Data(#"[{"phrase":"Old","learned":true}]"#.utf8))
        check("stats-sidecar-round-trip", back == rt && !back.terms.isEmpty && de == entries && legacy?.first?.auto == nil)
        // Corrupt sidecar: backed up to .bad (content kept), then fresh stats are written.
        let bad = Data("{not json".utf8)
        try? bad.write(to: f)
        let n = VocabStats.update(at: f, log: false) { $0.recordCorrection(heard: "glorp", wanted: "Zyntrex") }
        let backup = try? Data(contentsOf: f.appendingPathExtension("bad"))
        check("stats-corrupt-backed-up", n == 1 && backup == bad && VocabStats.loadStrict(from: f)?.corrections.count == 1)
        // Corrupt dictionary.json: modify refuses and leaves the file byte-for-byte; concurrent writers lose nothing.
        let df = dir.appendingPathComponent("dictionary.json")
        try? bad.write(to: df)
        let r1 = UserDictionary.modify(at: df) { UserDictionary.addLearned(heard: "glorp", wanted: "Zyntrex", auto: false, to: &$0) }
        let untouched = (try? Data(contentsOf: df)) == bad
        try? FileManager.default.removeItem(at: df)
        let r2 = UserDictionary.modify(at: df) { UserDictionary.addLearned(heard: "glorp", wanted: "Zyntrex", auto: false, to: &$0) }
        DispatchQueue.concurrentPerform(iterations: 20) { k in
            UserDictionary.modify(at: df) { UserDictionary.addLearned(heard: nil, wanted: "Term\(k)x", auto: true, to: &$0) }
        }
        let final = UserDictionary.loadStrict(from: df)
        check("dictionary-corrupt-not-overwritten", r1 == nil && untouched && r2 == 2 && final?.count == 22)
        return fails
    }
}
