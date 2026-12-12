//! The relative links of the repository's Markdown documents lead to tracked files: a link to a
//! file or a directory that was deleted or never added is refused, naming the file and the link.
//! Every tracked `.md` file is a document but those under a directory named `tests`, which are
//! fixtures and goldens whose links are relative to where a test writes them. A link to a path of
//! the docs site's reference output (`/reference/...`), which the build makes and the repository
//! never holds, is not a file of the repository; any other absolute path is refused.

use std::collections::BTreeSet;

use crate::{repo_root, texts, tracked_files};

/// The documents that must be among those checked, so that a check that read nothing fails.
const NAMED: [&str; 4] = [
    "MIGRATION.md",
    "README.md",
    "docs/gateway.md",
    "docs/operator-cli.md",
];

/// The URL path under which the docs site serves the reference the build writes: the command
/// line's (`/reference/cli/`) and the API's (`/reference/api/`).
const SITE_OUTPUT: &str = "/reference/";

/// Whether the tracked file `path` is a document whose links are checked: a Markdown file not
/// under a `tests` directory.
fn is_document(path: &str) -> bool {
    path.ends_with(".md") && !path.split('/').any(|part| part == "tests")
}

/// `target` resolved against the directory of `from`, with `.` and `..` components applied;
/// `None` when it climbs above the repository root.
fn resolve(from: &str, target: &str) -> Option<String> {
    let mut parts: Vec<&str> = from.split('/').collect();
    parts.pop();
    for part in target.split('/') {
        match part {
            "" | "." => {}
            ".." => {
                parts.pop()?;
            }
            _ => parts.push(part),
        }
    }
    Some(parts.join("/"))
}

/// The lines of `text` outside its fenced code blocks (from a line opening with three backticks
/// to the next such line), where code such as `decode_proto[T](bytes)` is no link.
fn prose(text: &str) -> impl Iterator<Item = &str> {
    let mut fenced = false;
    text.lines().filter(move |line| {
        if line.trim_start().starts_with("```") {
            fenced = !fenced;
            return false;
        }
        !fenced
    })
}

/// The targets of the inline links `[text](target)` of `text` outside its fenced code blocks, a
/// title after the target left out.
fn link_targets(text: &str) -> Vec<&str> {
    prose(text)
        .flat_map(|line| line.split("](").skip(1))
        .filter_map(|rest| rest.split(')').next())
        .filter_map(|inside| inside.split_whitespace().next())
        .collect()
}

/// `<path>: the link <target> leads to no tracked file` for each relative link of `text` (the
/// document at `path`) whose target, its `#fragment` left out, is neither a tracked file nor a
/// directory holding one, and for each absolute path outside [`SITE_OUTPUT`]. A link with a
/// scheme (`https:`), to an anchor of the same document, or to the site's reference output is not
/// checked.
fn broken_links(path: &str, text: &str, tracked: &BTreeSet<String>) -> Vec<String> {
    let mut found = Vec::new();
    for target in link_targets(text) {
        let file = target.split('#').next().unwrap_or_default();
        if file.is_empty() || file.contains(':') || file.starts_with(SITE_OUTPUT) {
            continue;
        }
        if file.starts_with('/') {
            found.push(format!(
                "{path}: the link {target} is an absolute path outside the site's {SITE_OUTPUT}"
            ));
            continue;
        }
        let leads = resolve(path, file).is_some_and(|resolved| {
            let below = format!("{resolved}/");
            tracked.contains(&resolved) || tracked.iter().any(|t| t.starts_with(&below))
        });
        if !leads {
            found.push(format!(
                "{path}: the link {target} leads to no tracked file"
            ));
        }
    }
    found
}

/// Catches: a link of a document (`README.md`, `MIGRATION.md`, `CONTRIBUTING.md`, or a page
/// under `docs/`) to a deleted crate (such as `crates/hostkeeper-rights`), a deleted page (such as
/// `docs/cli.md`), or a file or anchor target that is gone; an absolute path that is not the
/// site's reference output; and a check that passes because it read nothing. A tracked file, a
/// directory of tracked files, `..`, a fragment, a title, a web link, an anchor of the same
/// document and a path of the site's reference output pass; a missing file, a missing directory,
/// a path that climbs out of the repository and another absolute path are refused, each by name.
/// A Markdown file under a `tests` directory is no document, and a file that is not Markdown is
/// none either. Code in a fenced block (`decode_proto[T](bytes^)`) is no link, and a link after
/// the block's closing fence is read again.
#[test]
fn docs_have_no_dead_links() {
    let root = repo_root();
    let paths = tracked_files(&root);
    let tracked: BTreeSet<String> = paths.iter().cloned().collect();
    let documents: Vec<(String, String)> = texts(&root, paths)
        .into_iter()
        .filter(|(path, _)| is_document(path))
        .collect();
    for named in NAMED {
        assert!(
            documents.iter().any(|(path, _)| path == named),
            "{named} is not among the documents"
        );
    }
    let mut broken = Vec::new();
    let mut links = 0;
    for (path, text) in &documents {
        links += link_targets(text).len();
        broken.extend(broken_links(path, text, &tracked));
    }
    assert!(links > 0, "no link to check");
    assert_eq!(broken, Vec::<String>::new());

    assert!(is_document("docs/operator-cli.md"));
    assert!(is_document("crates/tests-helper/README.md"));
    assert!(!is_document(
        "crates/hostkeeper-measure/tests/golden/drift.fake-run.md"
    ));
    assert!(!is_document("tests/a.md"));
    assert!(!is_document("docs/notes.txt"));

    let tracked: BTreeSet<String> = ["LICENSE", "crates/hostkeeper-hook/src/lib.rs", "docs/a.md"]
        .map(str::to_string)
        .into();
    let text = "[l](LICENSE) [h](crates/hostkeeper-hook \"the hook\") [a](docs/a.md#top) \
                [w](https://example.com/x) [s](#force) [c](/reference/cli/) \
                [r](crates/hostkeeper-rights) [d](docs/b.md) [o](../outside.md) [x](./LICENSE) \
                [g](docs/cli.md#console) [p](/docs/a.md)";
    assert_eq!(
        broken_links("README.md", text, &tracked),
        vec![
            "README.md: the link crates/hostkeeper-rights leads to no tracked file".to_string(),
            "README.md: the link docs/b.md leads to no tracked file".to_string(),
            "README.md: the link ../outside.md leads to no tracked file".to_string(),
            "README.md: the link docs/cli.md#console leads to no tracked file".to_string(),
            "README.md: the link /docs/a.md is an absolute path outside the site's /reference/"
                .to_string(),
        ]
    );
    assert_eq!(
        broken_links(
            "docs/a.md",
            "[up](../LICENSE) [gone](../crates/hostkeeper-rights)",
            &tracked
        ),
        vec![
            "docs/a.md: the link ../crates/hostkeeper-rights leads to no tracked file".to_string()
        ]
    );
    let fenced = "[before](docs/gone.md)\n```mojo\nvar m = decode_proto[A](bytes^)\n  ```\n\
                  [after](docs/b.md) and `decode_proto[A](inline^)`";
    assert_eq!(
        broken_links("README.md", fenced, &tracked),
        vec![
            "README.md: the link docs/gone.md leads to no tracked file".to_string(),
            "README.md: the link docs/b.md leads to no tracked file".to_string(),
            "README.md: the link inline^ leads to no tracked file".to_string(),
        ]
    );
}
