//! Fits a dictation into the text around the caret (port of `Join` in Join.swift): first-word case, leading
//! space, trailing punctuation and space.

use std::collections::HashSet;
use std::sync::OnceLock;

/// Capitalized-only words (web2 + propernames), shared with the macOS app.
static PROPERS_TXT: &str = include_str!("../../../Sources/Murmur/Resources/propers.txt");

fn propers() -> &'static HashSet<&'static str> {
    static P: OnceLock<HashSet<&'static str>> = OnceLock::new();
    P.get_or_init(|| PROPERS_TXT.lines().map(|l| l.trim_end_matches('\r')).filter(|l| !l.is_empty()).collect())
}

/// First names (/usr/share/dict/propernames), some also common words: "Mark, can you" keeps "Mark" when addressed.
static FIRSTNAMES_TXT: &str = include_str!("../../../Sources/Murmur/Resources/firstnames.txt");

fn first_names() -> &'static HashSet<&'static str> {
    static F: OnceLock<HashSet<&'static str>> = OnceLock::new();
    F.get_or_init(|| FIRSTNAMES_TXT.lines().map(|l| l.trim_end_matches('\r')).filter(|l| !l.is_empty()).collect())
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Lead {
    Unknown,
    Start,
    Mid,
    Neutral,
}

const CLOSERS: &[char] = &['"', '\'', '\u{201D}', '\u{2019}', ')', ']'];
const MID_ABBREVS: &[&str] = &["e.g", "i.e", "vs", "cf", "dr", "mr", "mrs", "ms", "prof"];
const MID_CHARS: &[char] = &[',', ';', ':', '(', '\u{2013}', '\u{2014}', '-', '&', '/'];
const NO_SPACE_AFTER: &[char] = &['(', '[', '{', '\u{201C}', '\u{2018}', '/', '\u{2014}'];
const NO_SPACE_BEFORE: &[char] = &[',', '.', ';', ':', '!', '?', ')', ']', '}', '%', '\u{201D}', '\u{2019}'];
const PRONOUN_I: &[&str] = &["I", "I'm", "I'll", "I've", "I'd"];

/// Matches Swift's `Character.isNewline`.
fn is_newline(c: char) -> bool {
    matches!(c, '\n' | '\r' | '\u{0B}' | '\u{0C}' | '\u{85}' | '\u{2028}' | '\u{2029}')
}

fn is_bullet(line: &[char]) -> bool {
    if line.len() == 1 && "-*\u{2022}".contains(line[0]) {
        return true;
    }
    if line.len() < 2 || !".)".contains(line[line.len() - 1]) {
        return false;
    }
    line[..line.len() - 1].iter().all(|c| c.is_ascii_digit())
}

pub fn lead(before: Option<&str>) -> Lead {
    let Some(before) = before else { return Lead::Unknown };
    let mut b: Vec<char> = before.chars().collect();
    while matches!(b.last(), Some(' ') | Some('\t')) {
        b.pop();
    }
    let Some(&last) = b.last() else { return Lead::Start };
    if is_newline(last) {
        return Lead::Start;
    }
    let ls = b.iter().rposition(|c| is_newline(*c)).map(|p| p + 1).unwrap_or(0);
    let mut line = &b[ls..];
    while matches!(line.first(), Some(' ') | Some('\t')) {
        line = &line[1..];
    }
    if is_bullet(line) {
        return Lead::Start;
    }
    let mut i = b.len() as isize - 1;
    while i >= 0 && CLOSERS.contains(&b[i as usize]) {
        i -= 1;
    }
    if i >= 0 && ".!?".contains(b[i as usize]) {
        let i = i as usize;
        if b[i] == '.' {
            let mut s = i;
            while s > 0 && (b[s - 1].is_alphabetic() || b[s - 1] == '.') {
                s -= 1;
            }
            let tok = b[s..i].iter().collect::<String>().to_lowercase();
            if MID_ABBREVS.contains(&tok.as_str()) {
                return Lead::Mid;
            }
        }
        return Lead::Start;
    }
    if last.is_alphabetic() || last.is_numeric() || MID_CHARS.contains(&last) {
        return Lead::Mid;
    }
    Lead::Neutral
}

/// Lowercases a sentence-case common word ("Grocery" -> "grocery"); keeps I, proper nouns and vocabulary.
fn lower_first(c: &mut Vec<char>, vocab: &[String]) {
    let mut e = 0;
    while e < c.len() && (c[e].is_alphabetic() || c[e] == '\'' || c[e] == '\u{2019}') {
        e += 1;
    }
    if e == 0 || !c[0].is_alphabetic() || !c[0].is_uppercase() {
        return;
    }
    if e < c.len() && c[e].is_numeric() {
        return;
    }
    let word: String = c[..e].iter().collect();
    if !c[1..e].iter().all(|ch| !ch.is_alphabetic() || ch.is_lowercase()) {
        return;
    }
    if PRONOUN_I.contains(&word.replace('\u{2019}', "'").as_str()) {
        return;
    }
    let base: String = word.chars().take_while(|ch| *ch != '\'' && *ch != '\u{2019}').collect();
    if base.is_empty() || propers().contains(base.as_str()) {
        return;
    }
    if e < c.len() && c[e] == ',' && first_names().contains(base.as_str()) {
        return;
    }
    if vocab.iter().any(|v| v.split(' ').next() == Some(base.as_str()) || *v == word) {
        return;
    }
    if !crate::spell::is_known(&word.to_lowercase()) {
        return;
    }
    let lo: Vec<char> = c[0].to_lowercase().collect();
    c.splice(0..1, lo);
}

fn upper_first(c: &mut Vec<char>) {
    let Some(&f) = c.first() else { return };
    if !f.is_alphabetic() || !f.is_lowercase() {
        return;
    }
    let mut e = 0;
    while e < c.len() && c[e].is_alphabetic() {
        e += 1;
    }
    if c[..e].iter().any(|ch| ch.is_uppercase()) {
        return; // iPhone, eBay
    }
    let mut t = 0;
    while t < c.len() && !c[t].is_whitespace() {
        t += 1;
    }
    for k in 0..t {
        // me@example.com, a/b, foo_bar, 3d, example.com
        if "@/_".contains(c[k]) || c[k].is_numeric() {
            return;
        }
        if c[k] == '.' && k + 1 < t && (c[k + 1].is_alphabetic() || c[k + 1].is_numeric()) {
            return;
        }
    }
    let up: Vec<char> = f.to_uppercase().collect();
    c.splice(0..1, up);
}

/// Last whitespace token (final "." removed) is an abbreviation or dotted (etc., a.m., e.g., U.S.).
fn ends_with_abbrev(c: &[char]) -> bool {
    if c.last() != Some(&'.') {
        return false;
    }
    let mut s = c.len() - 1;
    while s > 0 && !c[s - 1].is_whitespace() {
        s -= 1;
    }
    let tok: String = c[s..c.len() - 1].iter().skip_while(|ch| !ch.is_alphabetic()).collect::<String>().to_lowercase();
    tok.contains('.') || crate::punct::is_abbrev(&tok)
}

/// Text attaches to the left with no space: closing punctuation, or a dot run followed by whitespace/end
/// ("..." yes, ".gitignore" no).
fn glues_left(c: &[char]) -> bool {
    let Some(&f) = c.first() else { return false };
    if f != '.' {
        return NO_SPACE_BEFORE.contains(&f);
    }
    let mut i = 0;
    while i < c.len() && c[i] == '.' {
        i += 1;
    }
    i == c.len() || c[i].is_whitespace()
}

pub fn fit(text: &str, before: Option<&str>, after: Option<&str>, vocab: &[String]) -> String {
    if text.is_empty() {
        return String::new();
    }
    let mut c: Vec<char> = text.chars().collect();
    match lead(before) {
        Lead::Start => upper_first(&mut c),
        Lead::Mid => lower_first(&mut c, vocab),
        Lead::Unknown | Lead::Neutral => {}
    }
    if let Some(l) = before.and_then(|b| b.chars().last()) {
        if !l.is_whitespace() && !NO_SPACE_AFTER.contains(&l) && !glues_left(&c) {
            c.insert(0, ' ');
        }
    }
    if let Some(f0) = after.and_then(|a| a.chars().next()) {
        if !is_newline(f0) {
            if let Some(a0) = after.unwrap().chars().find(|ch| *ch != ' ' && *ch != '\t') {
                let n = c.len();
                if (a0.is_alphabetic() && a0.is_lowercase()) || a0.is_numeric() {
                    if c.last() == Some(&'.') && !(n >= 2 && c[n - 2] == '.') && !ends_with_abbrev(&c) {
                        c.pop();
                    }
                } else if ",.;:!?".contains(a0) && c.last().is_some_and(|l| ".!?,;:".contains(*l)) {
                    c.pop();
                }
            }
            if (f0.is_alphabetic() || f0.is_numeric() || f0 == '(' || f0 == '\u{201C}')
                && c.last().is_some_and(|l| !l.is_whitespace())
            {
                c.push(' ');
            }
        }
    }
    c.into_iter().collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn basics() {
        assert_eq!(fit("Grocery store", Some("I went to the "), Some(" and"), &[]), "grocery store");
        assert_eq!(fit("the plan", Some("Hello. "), None, &[]), "The plan");
        assert_eq!(fit("the plan", None, None, &[]), "the plan");
        assert_eq!(fit("Texas is big", Some("through "), None, &[]), "Texas is big");
        assert_eq!(lead(Some("- ")), Lead::Start);
        assert_eq!(lead(Some("see e.g. ")), Lead::Mid);
    }
}
