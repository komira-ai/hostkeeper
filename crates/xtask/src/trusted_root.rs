//! `cargo xtask trusted-root --repo <owner>/<repo> --committed <file> --live <file>`: the
//! Sigstore trusted root every package of a release carries, held against the live one, with
//! the difference kept in one GitHub issue.
//!
//! Every package of a release (the deb and the rpm of each Linux platform, the Mac's installer
//! pkg) carries the one committed root, `packaging/sigstore/trusted_root.json`, as
//! `gh attestation trusted-root` printed it: one compact JSON trusted root a line, Sigstore's
//! public-good instance and GitHub's. No release fetches a root of its own, so a rotation of a
//! key or certificate authority never stops a release, and every package of a release holds the
//! same bytes. `.github/workflows/trusted-root.yml` fetches the live root daily (gh fetches it
//! through the TUF repositories of the two instances and checks it against the TUF root gh
//! embeds) and runs this verb on it.
//!
//! The verb reads both files and refuses either unless it holds a trusted root on each
//! non-blank line, and at least one (the check `release nfpm-stage` makes of the root it
//! stages). Then the issue titled [`TITLE`], read through the [`GitHubRuns`] port (`gh api`,
//! the adapter the release verbs use), is brought to match ([`decide`]):
//!
//! | the two files | open issue | does |
//! |---|---|---|
//! | the same bytes | none | nothing |
//! | the same bytes | yes | comments [`CLOSE_COMMENT`] and closes it |
//! | other bytes | none | opens it with the body [`render`] gives |
//! | other bytes | yes | replaces its body, when the body differs |
//!
//! When more than one open issue has the title, the lowest number is the one. The body is a
//! pure function of the two files' bytes, so a run that finds what the last one found writes
//! nothing. The verb exits 0 in every row: the issue is the signal, the run informational. It
//! exits 1 when a file cannot be read or is not a trusted root, or a GitHub call failed, and
//! then leaves the issue as it is.

use std::path::Path;

use sha2::Digest;

use crate::release::contract::Repo;
use crate::release::package::nfpm_stage::check_trusted_root;
use crate::release::ports::{GitHubRuns, Issue, PortError};

/// The title of the one issue the difference is kept in.
pub(crate) const TITLE: &str = "The committed Sigstore trusted root is not the live one";

/// The comment the issue is closed with.
pub(crate) const CLOSE_COMMENT: &str = "The committed Sigstore trusted root is the one \
     `gh attestation trusted-root` prints again. Closing; the trusted-root workflow opens a new \
     issue when they differ.";

/// Why the verb failed.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub(crate) enum Error {
    /// GitHub could not be asked.
    #[error(transparent)]
    Port(#[from] PortError),
    /// A file could not be read.
    #[error("read {path}: {why}")]
    Read { path: String, why: String },
    /// A file is not a trusted root.
    #[error("{0}")]
    NotARoot(String),
}

/// What to do with the issue.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum Action {
    /// The same bytes and no open issue.
    Nothing,
    /// The same bytes: comment and close the open issue.
    Close(u64),
    /// Other bytes and no open issue: open one.
    Create,
    /// Other bytes and an open issue with another body: replace it.
    Update(u64),
    /// Other bytes and an open issue that already holds the body.
    Unchanged(u64),
}

/// The bytes of `path`, refused unless they are a trusted root.
fn root(path: &Path) -> Result<Vec<u8>, Error> {
    let bytes = std::fs::read(path).map_err(|e| Error::Read {
        path: path.display().to_string(),
        why: e.to_string(),
    })?;
    check_trusted_root(path, &bytes).map_err(|e| Error::NotARoot(e.to_string()))?;
    Ok(bytes)
}

/// Compares the root at `committed` with the one at `live` and brings the issue of `repo` to
/// match; the line to print.
pub(crate) fn sync(
    committed: &Path,
    live: &Path,
    github: &dyn GitHubRuns,
    repo: &Repo,
) -> Result<Vec<String>, Error> {
    let ours = root(committed)?;
    let theirs = root(live)?;
    let issues = github.open_issues(repo)?;
    let open = issues
        .iter()
        .filter(|issue| issue.title == TITLE)
        .min_by_key(|issue| issue.number);
    let same = ours == theirs;
    let body = render(&committed.display().to_string(), &ours, &theirs);
    let line = match decide(same, &body, open) {
        Action::Nothing => "the committed root is the live one, and no issue is open".to_owned(),
        Action::Close(number) => {
            github.close_issue(repo, number, CLOSE_COMMENT)?;
            format!("the committed root is the live one: closed issue #{number}")
        }
        Action::Create => {
            let number = github.open_issue(repo, TITLE, &body)?;
            format!("the committed root is not the live one: opened issue #{number}")
        }
        Action::Update(number) => {
            github.edit_issue(repo, number, &body)?;
            format!("the committed root is not the live one: updated issue #{number}")
        }
        Action::Unchanged(number) => {
            format!("the committed root is not the live one: issue #{number} is up to date")
        }
    };
    Ok(vec![line])
}

/// What to do, given whether the two roots are the same bytes, the body they render to and the
/// open issue.
pub(crate) fn decide(same: bool, body: &str, open: Option<&Issue>) -> Action {
    match (same, open) {
        (true, None) => Action::Nothing,
        (true, Some(issue)) => Action::Close(issue.number),
        (false, None) => Action::Create,
        (false, Some(issue)) if issue.body == body => Action::Unchanged(issue.number),
        (false, Some(issue)) => Action::Update(issue.number),
    }
}

/// The SHA-256 of `bytes`, in lowercase hex.
fn sha256(bytes: &[u8]) -> String {
    sha2::Sha256::digest(bytes)
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect()
}

/// The lines of `text`: a newline ends a line, so a last newline starts none.
fn lines_of(text: &[u8]) -> Vec<&[u8]> {
    let mut lines: Vec<&[u8]> = text.split(|&c| c == b'\n').collect();
    if lines.last().is_some_and(|last| last.is_empty()) {
        lines.pop();
    }
    lines
}

/// The numbers (from 1) of the lines in which `a` and `b` differ, a line one of them lacks
/// included. Two texts whose lines are the same but one ends in a newline and the other does
/// not have none.
pub(crate) fn differing_lines(a: &[u8], b: &[u8]) -> Vec<usize> {
    let a = lines_of(a);
    let b = lines_of(b);
    (0..a.len().max(b.len()))
        .filter(|&i| a.get(i) != b.get(i))
        .map(|i| i + 1)
        .collect()
}

/// The body of the issue: a pure function of the path of the committed root and the two
/// roots' bytes.
pub(crate) fn render(path: &str, committed: &[u8], live: &[u8]) -> String {
    let numbers: Vec<String> = differing_lines(committed, live)
        .iter()
        .map(usize::to_string)
        .collect();
    let lines = if numbers.is_empty() {
        "none; only the last line's newline differs".to_owned()
    } else {
        numbers.join(", ")
    };
    format!(
        "The Sigstore trusted root committed at `{path}` is not the one \
         `gh attestation trusted-root` prints now: Sigstore or GitHub changed a key, a \
         certificate authority or a validity window of their trusted roots.\n\n\
         | Root | SHA-256 |\n|---|---|\n\
         | committed | `{ours}` |\n\
         | live | `{theirs}` |\n\n\
         Lines that differ: {lines}.\n\n\
         Every package of a release carries the committed root, so releases go on and ship it \
         as it is. To ship the live one, refresh the committed root in a pull request as \
         `docs/deploy/verify-a-release.md` says (\"Refreshing the trusted root\"): what changed \
         goes in its description. The trusted-root workflow \
         (`.github/workflows/trusted-root.yml`) compares the two daily, keeps this issue up to \
         date, and closes it once they are the same again.\n",
        ours = sha256(committed),
        theirs = sha256(live),
    )
}

#[cfg(test)]
mod tests;
