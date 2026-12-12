//! A small lexical scan of a Mojo source: which bytes are in a comment or a string.
//!
//! A Mojo source names its fields and modules as dotted names (`self.name`, `read.services`),
//! many of whose last label is a top-level domain, so the hygiene lint reads a bare dotted name
//! of a Mojo file only where it is text, as it does in a Rust file: a comment (`#` to the end of
//! the line) or a string (`"..."` and `'...'`, which end at their line, with backslash escapes,
//! and `"""..."""` and `'''...'''`, which may span lines, as a docstring does).

fn mark(mask: &mut [bool], from: usize, to: usize) {
    for slot in mask.iter_mut().take(to).skip(from) {
        *slot = true;
    }
}

/// The string whose opening quote, `quote` once or three times (`triple`), ends at `from`; marks
/// its body and returns the offset after its closing quote (or where an unclosed one stops: the end
/// of the line for a one-line string, of the text for a triple-quoted one).
fn string_body(b: &[u8], mask: &mut [bool], from: usize, quote: u8, triple: bool) -> usize {
    let closes = |i: usize| {
        if triple {
            b.get(i..i + 3) == Some(&[quote, quote, quote][..])
        } else {
            b[i] == quote
        }
    };
    let mut i = from;
    while i < b.len() && !closes(i) && (triple || b[i] != b'\n') {
        i += if b[i] == b'\\' { 2 } else { 1 };
    }
    let end = i.min(b.len());
    mark(mask, from, end);
    if end < b.len() && closes(end) {
        end + if triple { 3 } else { 1 }
    } else {
        end
    }
}

/// For every byte of a Mojo source, whether it is in a comment or a string. Read over the whole
/// file, so a `#` or a quote inside a string does not start a comment or another string.
pub fn mojo_text_mask(text: &str) -> Vec<bool> {
    let b = text.as_bytes();
    let mut mask = vec![false; b.len()];
    let mut i = 0;
    while i < b.len() {
        i = match b[i] {
            b'#' => {
                let end = b[i..]
                    .iter()
                    .position(|&c| c == b'\n')
                    .map_or(b.len(), |p| i + p);
                mark(&mut mask, i, end);
                end
            }
            quote @ (b'"' | b'\'') => {
                let triple = b.get(i..i + 3) == Some(&[quote, quote, quote][..]);
                let from = i + if triple { 3 } else { 1 };
                string_body(b, &mut mask, from, quote, triple)
            }
            _ => i + 1,
        };
    }
    mask
}

#[cfg(test)]
mod tests {
    use crate::rules::{Finding, hostnames};

    fn found(text: &str) -> Vec<String> {
        let public = vec!["github.com".to_string()];
        hostnames("src/a/b.mojo", text, &public)
            .iter()
            .map(Finding::to_string)
            .map(|f| f.split(": ").next().unwrap_or_default().to_string())
            .collect()
    }

    #[test]
    fn hygiene_lint_reads_comments_and_strings_of_a_mojo_file_lexically() {
        // Catches: a host in a comment, a one-line string of either quote, a string with an
        // escaped quote, or an interior line of a docstring that is not flagged; and a dotted
        // name in code (field access whose last label is a top-level domain), after a string
        // holding `#`, after a comment holding a quote, or after a closed docstring, that is
        // flagged.
        let name = ["svc", "dev"].join(".");
        let code = ["read", "services"].join(".");
        let at = |line: usize| vec![format!("src/a/b.mojo:{line}")];

        assert_eq!(found(&format!("var a = 1  # talks to {name}")), at(1));
        assert_eq!(found(&format!("var s = \"{name}\"")), at(1));
        assert_eq!(found(&format!("var s = '{name}'")), at(1));
        assert_eq!(found(&format!("var s = \"q\\\"{name}\"")), at(1));
        assert_eq!(
            found(&format!(
                "def f():\n    \"\"\"First.\n\n    {name}\n    \"\"\"\n    return {code}"
            )),
            at(4)
        );
        assert_eq!(found(&format!("var s = '''\n{name}\n'''")), at(2));
        // An unclosed docstring runs to the end of the file.
        assert_eq!(found(&format!("var s = \"\"\"\nfirst\n{name}")), at(3));

        for text in [
            format!("var a = {code}"),
            format!("var s = \"#\"; var a = {code}"),
            format!("var s = '#'; var a = {code}"),
            format!("# a \" quote\nvar a = {code}"),
            format!("\"\"\"doc\"\"\"\nvar a = {code}"),
            format!("var s = \"unclosed\nvar a = {code}"),
        ] {
            assert!(
                found(&text).is_empty(),
                "code is not read for hosts: {text:?}"
            );
        }
    }
}
