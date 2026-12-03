//! Deterministic vocabulary snap (port of Snap.swift): a 1-3 word span the ASR misspelled ("Colabtree") becomes
//! the dictionary term ("Kolabtree") when it is close in spelling and starts with the same sound. Only unknown words
//! are snapped away, the term must normalize to >= 5 characters, and casing-only differences are left alone.
//! Context terms (names in the text around the caret) snap with a stricter threshold and are never persisted.

use crate::dictionary::fuzzy::{norm, word_ranges};
use crate::spell;
use crate::vocab::{levenshtein, phonetic_key};
use std::collections::HashSet;

pub const TERM_THRESHOLD: f64 = 0.85;
pub const CONTEXT_THRESHOLD: f64 = 0.9;
/// Identical phonetic key: context names use the term threshold instead ("waldren" vs "Waldron").
pub const SOUND_FLOOR: f64 = 0.85;
/// Context harvest window: last/first N words of the text before/after the caret.
pub const CONTEXT_WORDS: usize = 300;

struct Cand {
    term: String,
    norm: Vec<char>,
    key: String,
    threshold: f64,
}

fn similarity(a: &[char], b: &[char]) -> f64 {
    let m = a.len().max(b.len());
    if m == 0 {
        1.0
    } else {
        1.0 - levenshtein(a, b) as f64 / m as f64
    }
}

fn known(w: &str) -> bool {
    !spell::unknown(&w.to_lowercase())
}

/// Capitalized or unknown words (normalized >= 5 chars, no digits) near the caret: names already in the document.
pub fn harvest(before: Option<&str>, after: Option<&str>) -> Vec<String> {
    let mut out = vec![];
    let mut seen = HashSet::new();
    let mut take = |s: &str, last: bool| {
        let ws: Vec<&str> = word_ranges(s).into_iter().map(|(a, b)| &s[a..b]).collect();
        let ws: &[&str] = if last { &ws[ws.len().saturating_sub(CONTEXT_WORDS)..] } else { &ws[..ws.len().min(CONTEXT_WORDS)] };
        for w in ws {
            if norm(w).chars().count() < 5 || w.chars().any(|c| c.is_numeric()) {
                continue;
            }
            let cap = w.chars().next().map_or(false, |c| c.is_uppercase());
            if !cap && known(w) {
                continue;
            }
            if seen.insert(w.to_lowercase()) {
                out.push(w.to_string());
            }
        }
    };
    if let Some(b) = before {
        take(b, true);
    }
    if let Some(a) = after {
        take(a, false);
    }
    out
}

pub fn apply(text: &str, terms: &[String], context: &[String]) -> String {
    let term_set: HashSet<String> = terms.iter().map(|t| t.to_lowercase()).collect();
    let mut cands: Vec<Cand> = vec![];
    let mut add = |t: &str, th: f64| {
        let n = norm(t);
        if n.chars().count() >= 5 {
            cands.push(Cand { term: t.to_string(), key: phonetic_key(&n), norm: n.chars().collect(), threshold: th });
        }
    };
    for t in terms {
        add(t, TERM_THRESHOLD);
    }
    for t in context {
        if !term_set.contains(&t.to_lowercase()) {
            add(t, CONTEXT_THRESHOLD);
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
            let w = &text[words[i + len - 1].0..words[i + len - 1].1];
            let wn = norm(w);
            // Never snap away a term itself, digits, or a real word.
            if all_norms.contains(&wn) || w.chars().any(|c| c.is_numeric()) || known(w) {
                break;
            }
            acc.push_str(&wn);
            let a: Vec<char> = acc.chars().collect();
            if a.len() > max_len + 3 {
                break;
            }
            if all_norms.contains(&acc) {
                continue; // span already equals a term (casing-only or another term)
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
                if !(s >= c.threshold || (key == c.key && s >= SOUND_FLOOR)) {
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
        let ctx = harvest(Some("Notes from Dr. Waldron on Monday."), None);
        assert_eq!(apply("ask waldren about it", &[], &ctx), "ask Waldron about it");
        assert_eq!(apply("the walled garden", &[], &ctx), "the walled garden");
    }
}
