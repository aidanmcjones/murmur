//! Deterministic vocabulary snap (port of Snap.swift): a 1-3 word span the ASR misspelled ("Colabtree") becomes
//! the dictionary term ("Kolabtree") when it is close in spelling and starts with the same sound. Only unknown words
//! are snapped away, the term must normalize to >= 5 characters, and casing-only differences are left alone.
//! Context terms (names in the text around the caret) snap with a stricter threshold and are never persisted.
//!
//! Similarity is edit distance on normalized forms with vowel-for-vowel substitutions costing 0.5, so a name seen
//! once snaps on a vowel slip ("waldren" -> "Waldron") but not across spellings ("Steven" vs "Stephen"). The looser
//! same-sound floor applies only to context names seen at least twice. Known-word lookups are a HashSet hit here,
//! so unlike the macOS side no cache is needed.

use crate::dictionary::fuzzy::{norm, word_ranges};
use crate::spell;
use crate::vocab::phonetic_key;
use std::collections::{HashMap, HashSet};

pub const TERM_THRESHOLD: f64 = 0.85;
pub const CONTEXT_THRESHOLD: f64 = 0.9;
/// Identical phonetic key: context names seen >= REPEATED_CONTEXT times use this floor instead.
pub const SOUND_FLOOR: f64 = 0.85;
pub const REPEATED_CONTEXT: usize = 2;
/// Context harvest window: last/first N words of the text before/after the caret.
pub const CONTEXT_WORDS: usize = 300;
/// Inflections of a term are left alone ("two Kolabtrees").
pub const SUFFIXES: [&str; 5] = ["s", "es", "ed", "ing", "er"];

struct Cand {
    term: String,
    norm: Vec<char>,
    key: String,
    threshold: f64,
    sound: bool,
}

fn is_vowel(c: char) -> bool {
    matches!(c, 'a' | 'e' | 'i' | 'o' | 'u')
}

pub fn similarity(a: &[char], b: &[char]) -> f64 {
    let m = a.len().max(b.len());
    if m == 0 {
        return 1.0;
    }
    if a.is_empty() || b.is_empty() {
        return 0.0;
    }
    // Half-cost vowel slips only in longer words (>= 7) and never on either word's first vowel:
    // "Allen"/"Ellen", "Karen"/"Karin" stay distinct names.
    let half = m >= 7;
    let fa = a.iter().position(|&c| is_vowel(c));
    let fb = b.iter().position(|&c| is_vowel(c));
    let mut prev: Vec<f64> = (0..=b.len()).map(|x| x as f64).collect();
    for i in 1..=a.len() {
        let mut cur = vec![0.0; b.len() + 1];
        cur[0] = i as f64;
        for j in 1..=b.len() {
            let sub = if a[i - 1] == b[j - 1] {
                0.0
            } else if half && Some(i - 1) != fa && Some(j - 1) != fb && is_vowel(a[i - 1]) && is_vowel(b[j - 1]) {
                0.5
            } else {
                1.0
            };
            cur[j] = (prev[j] + 1.0).min(cur[j - 1] + 1.0).min(prev[j - 1] + sub);
        }
        prev = cur;
    }
    1.0 - prev[b.len()] / m as f64
}

fn known(w: &str) -> bool {
    !spell::unknown(&w.to_lowercase())
}

/// A token glued to ". / @ _" is part of a URL, path, email or identifier ("colabtree.com", "x.waldren@y.com").
/// A trailing "." counts only when a letter or digit follows it (a sentence-final word is fine).
pub fn code_adjacent(text: &str, s: usize, e: usize) -> bool {
    if let Some(p) = text[..s].chars().next_back() {
        if matches!(p, '.' | '/' | '@' | '_') {
            return true;
        }
    }
    let mut it = text[e..].chars();
    match it.next() {
        Some('/') | Some('@') | Some('_') => true,
        Some('.') => it.next().map_or(false, |c| c.is_alphabetic() || c.is_numeric()),
        _ => false,
    }
}

fn is_inflection(n: &str, norms: &HashSet<String>) -> bool {
    SUFFIXES.iter().any(|suf| n.chars().count() > suf.len() && n.ends_with(suf) && norms.contains(&n[..n.len() - suf.len()]))
}

/// Names near the caret with how often they occur: capitalized words, or lowercase unknown words seen at least
/// twice (a single lowercase unknown token is usually code). Normalized >= 5 chars, no digits, not glued to ./@_.
pub fn harvest(before: Option<&str>, after: Option<&str>) -> Vec<(String, usize)> {
    let mut order: Vec<String> = vec![];
    let mut first: HashMap<String, String> = HashMap::new();
    let mut counts: HashMap<String, usize> = HashMap::new();
    let mut cap_seen: HashSet<String> = HashSet::new();
    let mut take = |s: &str, last: bool| {
        let rs = word_ranges(s);
        let rs: &[(usize, usize)] = if last { &rs[rs.len().saturating_sub(CONTEXT_WORDS)..] } else { &rs[..rs.len().min(CONTEXT_WORDS)] };
        for &(a, b) in rs {
            let w = &s[a..b];
            if norm(w).chars().count() < 5 || w.chars().any(|c| c.is_numeric()) || code_adjacent(s, a, b) {
                continue;
            }
            let cap = w.chars().next().map_or(false, |c| c.is_uppercase());
            if !cap && known(w) {
                continue;
            }
            let k = w.to_lowercase();
            if !first.contains_key(&k) {
                first.insert(k.clone(), w.to_string());
                order.push(k.clone());
            }
            if cap {
                cap_seen.insert(k.clone());
            }
            *counts.entry(k).or_insert(0) += 1;
        }
    };
    if let Some(b) = before {
        take(b, true);
    }
    if let Some(a) = after {
        take(a, false);
    }
    order
        .into_iter()
        .filter_map(|k| {
            let n = counts[&k];
            if !cap_seen.contains(&k) && n < REPEATED_CONTEXT {
                return None;
            }
            Some((first[&k].clone(), n))
        })
        .collect()
}

pub fn apply(text: &str, terms: &[String], context: &[(String, usize)]) -> String {
    let term_set: HashSet<String> = terms.iter().map(|t| t.to_lowercase()).collect();
    let mut cands: Vec<Cand> = vec![];
    let mut add = |t: &str, th: f64, sound: bool| {
        let n = norm(t);
        if n.chars().count() >= 5 {
            cands.push(Cand { term: t.to_string(), key: phonetic_key(&n), norm: n.chars().collect(), threshold: th, sound });
        }
    };
    for t in terms {
        add(t, TERM_THRESHOLD, true);
    }
    for (t, n) in context {
        if !term_set.contains(&t.to_lowercase()) {
            add(t, CONTEXT_THRESHOLD, *n >= REPEATED_CONTEXT);
        }
    }
    if cands.is_empty() {
        return text.to_string();
    }
    let mut all_norms: HashSet<String> = terms.iter().map(|t| norm(t)).collect();
    all_norms.extend(cands.iter().map(|c| c.norm.iter().collect::<String>()));
    let max_len = cands.iter().map(|c| c.norm.len()).max().unwrap_or(0);
    let words = word_ranges(text);
    let joined = |i: usize, j: usize| {
        let gap = &text[words[i].1..words[j].0];
        !gap.is_empty() && gap.chars().all(|c| c == ' ' || c == '\t' || c == '-' || c == '\u{2013}')
    };
    let mut hits: Vec<(usize, usize, String)> = vec![];
    let mut i = 0;
    while i < words.len() {
        let mut best: Option<(usize, &str, f64)> = None;
        let mut acc = String::new();
        for len in 1..=3 {
            if i + len > words.len() {
                break;
            }
            if len > 1 && !joined(i + len - 2, i + len - 1) {
                break;
            }
            let (ws, we) = words[i + len - 1];
            let w = &text[ws..we];
            let wn = norm(w);
            // Never snap away a term or its inflection, digits, URL/path/email parts, or a real word.
            if all_norms.contains(&wn)
                || is_inflection(&wn, &all_norms)
                || w.chars().any(|c| c.is_numeric())
                || code_adjacent(text, ws, we)
                || known(w)
            {
                break;
            }
            acc.push_str(&wn);
            let a: Vec<char> = acc.chars().collect();
            if a.len() > max_len + 3 {
                break;
            }
            if all_norms.contains(&acc) || is_inflection(&acc, &all_norms) {
                continue; // already a term (or casing-only)
            }
            let key = phonetic_key(&acc);
            let first = key.chars().next();
            if first.is_none() {
                continue;
            }
            for c in &cands {
                if c.key.chars().next() != first {
                    continue;
                }
                let s = similarity(&a, &c.norm);
                if !(s >= c.threshold || (c.sound && key == c.key && s >= SOUND_FLOOR)) {
                    continue;
                }
                if best.map_or(true, |b| s > b.2) {
                    best = Some((len, &c.term, s));
                }
            }
        }
        if let Some((len, term, _)) = best {
            hits.push((words[i].0, words[i + len - 1].1, term.to_string()));
            i += len;
        } else {
            i += 1;
        }
    }
    let mut out = text.to_string();
    for (s, e, t) in hits.into_iter().rev() {
        out.replace_range(s..e, &t);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn v(a: &[&str]) -> Vec<String> {
        a.iter().map(|s| s.to_string()).collect()
    }

    #[test]
    fn spot_checks() {
        assert_eq!(apply("take control of my Colabtree tab", &v(&["Kolabtree"]), &[]), "take control of my Kolabtree tab");
        assert_eq!(apply("I knew it was new and nice", &v(&["Niu"]), &[]), "I knew it was new and nice");
        assert_eq!(apply("two Kolabtrees here", &v(&["Kolabtree"]), &[]), "two Kolabtrees here");
        assert_eq!(apply("visit colabtree.com now", &v(&["Kolabtree"]), &[]), "visit colabtree.com now");
        let ctx = harvest(Some("Notes from Dr. Waldron on Monday."), None);
        assert_eq!(apply("ask waldren about it", &[], &ctx), "ask Waldron about it");
        assert_eq!(apply("the Waldrons and the walled garden", &[], &ctx), "the Waldrons and the walled garden");
        assert_eq!(apply("mail x.waldren@y.com", &[], &ctx), "mail x.waldren@y.com");
        let st = harvest(Some("Stephen said hi. Stephen again."), None);
        assert_eq!(apply("ask Steven and Stefan", &[], &st), "ask Steven and Stefan");
    }
}
