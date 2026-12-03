//! Punctuation fixes on the whole dictation, for every mode (port of `Punct` in Join.swift). Character scans,
//! no regexes, so results match the Swift code exactly.

pub const ABBREVS: &[&str] = &[
    "etc", "vs", "approx", "al", "cf", "ca", "fig", "no", "vol", "pp", "dept", "est", "inc", "ltd", "co", "jr", "sr",
    "st", "mr", "mrs", "ms", "dr", "prof",
];
const TITLES: &[&str] = &["Dr", "Mr", "Mrs", "Ms", "Prof"];
const PRONOUNS: &[&str] = &["i", "we", "you", "he", "she", "they", "it"];

pub fn is_abbrev(w: &str) -> bool {
    ABBREVS.contains(&w)
}

fn is_word_char(c: char) -> bool {
    c.is_alphabetic() || c.is_numeric()
}

fn letter_run(c: &[char], s: usize) -> usize {
    let mut e = s;
    while e < c.len() && c[e].is_alphabetic() {
        e += 1;
    }
    e
}

fn lower(c: &[char]) -> String {
    c.iter().collect::<String>().to_lowercase()
}

pub fn polish(text: &str, vocab: &[String]) -> String {
    if text.is_empty() {
        return String::new();
    }
    let c: Vec<char> = text.chars().collect();
    let c = collapse(&c);
    let c = pause_periods(&c, vocab);
    let c = title_periods(&c);
    let c = final_period(c);
    fragment(c).into_iter().collect()
}

/// ",," -> ","; "[,;:] ?[.!?]" before whitespace/end -> the terminal; "<letter>.." before whitespace/end -> ".".
fn collapse(c: &[char]) -> Vec<char> {
    let mut a: Vec<char> = vec![];
    for &ch in c {
        if !(ch == ',' && a.last() == Some(&',')) {
            a.push(ch);
        }
    }
    let mut b: Vec<char> = vec![];
    let mut i = 0;
    while i < a.len() {
        if ",;:".contains(a[i]) {
            let mut j = i + 1;
            if j < a.len() && a[j] == ' ' {
                j += 1;
            }
            if j < a.len() && ".!?".contains(a[j]) && (j + 1 >= a.len() || a[j + 1].is_whitespace()) {
                i = j;
                continue;
            }
        }
        b.push(a[i]);
        i += 1;
    }
    let mut out: Vec<char> = vec![];
    i = 0;
    while i < b.len() {
        if b[i] == '.'
            && i + 1 < b.len()
            && b[i + 1] == '.'
            && i > 0
            && b[i - 1].is_alphabetic()
            && (i + 2 >= b.len() || b[i + 2].is_whitespace())
        {
            out.push('.');
            i += 2;
            continue;
        }
        out.push(b[i]);
        i += 1;
    }
    out
}

/// Token at `s` looks like code (npm-run, foo_bar, main.swift, pip3; trailing punctuation ignored) or is a
/// vocabulary term.
fn code_token(c: &[char], s: usize, vocab: &[String]) -> bool {
    let mut e = s;
    while e < c.len() && !c[e].is_whitespace() {
        e += 1;
    }
    let mut t = &c[s..e];
    while t.last().is_some_and(|l| ".,;:!?".contains(*l)) {
        t = &t[..t.len() - 1];
    }
    if t.iter().any(|ch| "-_.".contains(*ch) || ch.is_numeric()) {
        return true;
    }
    let w: String = t.iter().collect();
    vocab.iter().any(|v| *v == w || v.split(' ').next() == Some(w.as_str()))
}

/// "<word of 2+ letters>. <lowercase>" -> drop the period, unless the next token is code or a vocabulary term.
fn pause_periods(c: &[char], vocab: &[String]) -> Vec<char> {
    let mut out: Vec<char> = vec![];
    let mut i = 0;
    while i < c.len() {
        if !c[i].is_alphabetic() || (i > 0 && (is_word_char(c[i - 1]) || c[i - 1] == '.')) {
            out.push(c[i]);
            i += 1;
            continue;
        }
        let e = letter_run(c, i);
        out.extend_from_slice(&c[i..e]);
        if e - i >= 2
            && e + 2 < c.len()
            && c[e] == '.'
            && c[e + 1] == ' '
            && c[e + 2].is_alphabetic()
            && c[e + 2].is_lowercase()
            && !is_abbrev(&lower(&c[i..e]))
            && !code_token(c, e + 2, vocab)
        {
            i = e + 1;
        } else {
            i = e;
        }
    }
    out
}

/// "Dr Nieu" -> "Dr. Nieu".
fn title_periods(c: &[char]) -> Vec<char> {
    let mut out: Vec<char> = vec![];
    let mut i = 0;
    while i < c.len() {
        if !c[i].is_alphabetic() || (i > 0 && is_word_char(c[i - 1])) {
            out.push(c[i]);
            i += 1;
            continue;
        }
        let e = letter_run(c, i);
        out.extend_from_slice(&c[i..e]);
        let w: String = c[i..e].iter().collect();
        if TITLES.contains(&w.as_str()) && e + 1 < c.len() && c[e] == ' ' && c[e + 1].is_uppercase() {
            out.push('.');
        }
        i = e;
    }
    out
}

/// True when the "." at `i` ends an abbreviation (etc., Dr.) or a dotted token (e.g., U.S.).
pub fn abbrev_dot(c: &[char], i: usize) -> bool {
    let mut s = i;
    while s > 0 && c[s - 1].is_alphabetic() {
        s -= 1;
    }
    if s == i {
        return false;
    }
    if s > 0 && c[s - 1] == '.' {
        return true;
    }
    is_abbrev(&lower(&c[s..i]))
}

/// Two or more sentences and the last one (3+ words) lacks its period -> append ".".
fn final_period(mut c: Vec<char>) -> Vec<char> {
    match c.last() {
        Some(&l) if is_word_char(l) => {}
        _ => return c,
    }
    let mut last: Option<usize> = None;
    let mut i = 0;
    while i + 2 < c.len() {
        if ".!?".contains(c[i]) && c[i + 1] == ' ' && c[i + 2].is_uppercase() && !(c[i] == '.' && abbrev_dot(&c, i)) {
            last = Some(i);
        }
        i += 1;
    }
    let Some(last) = last else { return c };
    let words = c[last + 1..].iter().collect::<String>().split_whitespace().count();
    if words >= 3 {
        c.push('.');
    }
    c
}

/// "Sounds good." -> "Sounds good": a one-word fragment, or a two-word one not led by a pronoun ("I agree."
/// keeps it), loses its single period.
fn fragment(mut c: Vec<char>) -> Vec<char> {
    let n = c.len();
    if n < 2 || c[n - 1] != '.' || c[n - 2] == '.' {
        return c;
    }
    if c[..n - 1].iter().any(|ch| ".!?".contains(*ch)) {
        return c;
    }
    let s: String = c.iter().collect();
    let words: Vec<&str> = s.split_whitespace().collect();
    if !(1..=2).contains(&words.len()) || abbrev_dot(&c, n - 1) {
        return c;
    }
    if words.len() == 2 && PRONOUNS.contains(&words[0].to_lowercase().as_str()) {
        return c;
    }
    c.pop();
    c
}

#[cfg(test)]
mod tests {
    use super::*;
    fn polish_(t: &str) -> String {
        polish(t, &[])
    }
    #[test]
    fn basics() {
        assert_eq!(polish_("It reached neurodegeneration. based on it"), "It reached neurodegeneration based on it");
        assert_eq!(polish_("Ask Dr Nieu about it"), "Ask Dr. Nieu about it");
        assert_eq!(polish_("Use it, i.e. the hammer"), "Use it, i.e. the hammer");
        assert_eq!(polish_("Sounds good."), "Sounds good");
        assert_eq!(polish_("This works. We should ship it"), "This works. We should ship it.");
        assert_eq!(polish_("We are done, ."), "We are done.");
    }
}
