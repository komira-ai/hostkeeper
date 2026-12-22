use std::cell::RefCell;
use std::path::PathBuf;

use super::*;
use crate::release::contract::Commit;
use crate::release::fakes::FakeRuns;
use crate::release::ports::{Job, Run};
use crate::testdir::TestDir;

/// A trusted root of one instance, as one compact JSON line, told apart by `tag`.
fn line(tag: &str) -> String {
    format!(
        "{{\"mediaType\":\"application/vnd.dev.sigstore.trustedroot+json;version=0.1\",\"tlogs\":[{{\"baseUrl\":\"{tag}\"}}]}}"
    )
}

/// The committed root of these tests: two instances, a line each, as gh prints them.
fn old_root() -> String {
    format!("{}\n{}\n", line("public-good"), line("github-old"))
}

/// The same root after the second instance rotated its authority.
fn new_root() -> String {
    format!("{}\n{}\n", line("public-good"), line("github-new"))
}

/// The SHA-256 of [`old_root`] and of [`new_root`], by `sha256sum`.
const OLD_SHA: &str = "77ef168d1bc91e731fd44e691ac330521bcf75ea0fb9ba1f016f4964199261f7";
const NEW_SHA: &str = "13db08cfcb7d1585de2636c798538b470ba532062218ac364857a527747f2c6b";

/// The body of the issue for [`old_root`] against [`new_root`], byte for byte.
fn new_body() -> String {
    format!(
        "The Sigstore trusted root committed at `packaging/sigstore/trusted_root.json` is not the one `gh attestation trusted-root` prints now: Sigstore or GitHub changed a key, a certificate authority or a validity window of their trusted roots.

| Root | SHA-256 |
|---|---|
| committed | `{OLD_SHA}` |
| live | `{NEW_SHA}` |

Lines that differ: 2.

Every package of a release carries the committed root, so releases go on and ship it as it is. To ship the live one, refresh the committed root in a pull request as `docs/deploy/verify-a-release.md` says (\"Refreshing the trusted root\"): what changed goes in its description. The trusted-root workflow (`.github/workflows/trusted-root.yml`) compares the two daily, keeps this issue up to date, and closes it once they are the same again.
"
    )
}

/// A scratch directory holding the committed root at `packaging/sigstore/trusted_root.json`
/// and the live one at `live.json`.
struct Roots {
    dir: TestDir,
}

impl Roots {
    fn new(name: &str, committed: &str, live: &str) -> Roots {
        let exe = std::env::current_exe().expect("test binary");
        let dir = TestDir::under(
            &exe.parent().expect("deps").join("xtask-trusted-root-unit"),
            name,
        );
        let roots = Roots { dir };
        std::fs::create_dir_all(roots.committed().parent().expect("parent")).expect("mkdir");
        std::fs::write(roots.committed(), committed).expect("write the committed root");
        std::fs::write(roots.live(), live).expect("write the live root");
        roots
    }

    fn committed(&self) -> PathBuf {
        self.dir.join("packaging/sigstore/trusted_root.json")
    }

    fn live(&self) -> PathBuf {
        self.dir.join("live.json")
    }

    /// One run of the verb on the two files.
    fn sync(&self, github: &dyn GitHubRuns) -> Result<Vec<String>, Error> {
        sync(&self.committed(), &self.live(), github, &repo())
    }
}

fn repo() -> Repo {
    "komira-ai/hostkeeper".parse().expect("a repository")
}

fn issue(number: u64, title: &str, body: &str) -> Issue {
    Issue {
        number,
        title: title.to_owned(),
        body: body.to_owned(),
    }
}

fn writes(github: &FakeRuns) -> Vec<String> {
    github.writes.borrow().clone()
}

/// The body for `roots`, as [`render`] gives it for the scratch path, rewritten to the
/// repository's path.
fn body_of(roots: &Roots, committed: &str, live: &str) -> String {
    render(
        &roots.committed().display().to_string(),
        committed.as_bytes(),
        live.as_bytes(),
    )
    .replace(
        &roots.committed().display().to_string(),
        "packaging/sigstore/trusted_root.json",
    )
}

#[test]
fn the_body_names_both_sha256s_and_the_lines_that_differ_byte_for_byte() {
    // Catches: a body that drifts with the run (a time, a run id), so every run rewrites the
    // issue; a wrong hash; and a body that does not say which line changed or how to fix it.
    assert_eq!(
        render(
            "packaging/sigstore/trusted_root.json",
            old_root().as_bytes(),
            new_root().as_bytes()
        ),
        new_body()
    );
    assert_eq!(sha256(old_root().as_bytes()), OLD_SHA);
    assert_eq!(sha256(new_root().as_bytes()), NEW_SHA);
}

#[test]
fn differing_lines_counts_from_one_and_takes_a_line_only_one_side_has() {
    // Catches: an off-by-one line number, and a root that gains or loses an instance (a third
    // line) reported as no difference.
    assert_eq!(differing_lines(b"a\nb\n", b"a\nb\n"), Vec::<usize>::new());
    assert_eq!(differing_lines(b"a\nb\n", b"a\nc\n"), [2]);
    assert_eq!(differing_lines(b"a\nb\n", b"x\nb\nc\n"), [1, 3]);
    assert_eq!(differing_lines(b"a\nb\nc", b"a\nb"), [3]);
    assert_eq!(differing_lines(b"a\nb\nc\n", b"a\nb\n"), [3]);
    assert_eq!(differing_lines(b"", b"a"), [1]);
    assert_eq!(differing_lines(b"a\nb\n", b"a\nb"), Vec::<usize>::new());
    // Then the body still says what differs.
    assert!(
        render("r.json", b"a\nb\n", b"a\nb")
            .contains("Lines that differ: none; only the last line's newline differs.\n"),
    );
}

#[test]
fn the_same_root_with_no_issue_open_writes_nothing() {
    // Catches: an issue opened when nothing changed.
    let roots = Roots::new("same", &old_root(), &old_root());
    let github = FakeRuns::default();
    assert_eq!(
        roots.sync(&github),
        Ok(vec![
            "the committed root is the live one, and no issue is open".to_owned()
        ])
    );
    assert_eq!(writes(&github), Vec::<String>::new());
}

#[test]
fn a_rotated_root_opens_the_one_issue_then_leaves_it_as_it_is() {
    // Catches: a rotation that opens no issue (the silent red of a scheduled check), an issue
    // rewritten on every run that finds the same, and a second issue for the same rotation.
    let roots = Roots::new("rotated", &old_root(), &new_root());
    let github = FakeRuns::default();
    assert_eq!(
        roots.sync(&github),
        Ok(vec![
            "the committed root is not the live one: opened issue #1".to_owned()
        ])
    );
    let body = body_of(&roots, &old_root(), &new_root());
    assert_eq!(body, new_body());
    assert_eq!(
        github.issues(),
        vec![issue(
            1,
            TITLE,
            &render(
                &roots.committed().display().to_string(),
                old_root().as_bytes(),
                new_root().as_bytes()
            )
        )]
    );
    assert_eq!(
        roots.sync(&github),
        Ok(vec![
            "the committed root is not the live one: issue #1 is up to date".to_owned()
        ])
    );
    assert_eq!(writes(&github), ["open #1"]);
}

#[test]
fn a_second_rotation_rewrites_the_open_issue() {
    // Catches: an open issue left naming a live root that has since changed again.
    let roots = Roots::new("again", &old_root(), &new_root());
    let github = FakeRuns::default();
    github
        .open_issue(&repo(), TITLE, "the hashes of an earlier rotation")
        .expect("issue");
    github.writes.borrow_mut().clear();
    assert_eq!(
        roots.sync(&github),
        Ok(vec![
            "the committed root is not the live one: updated issue #1".to_owned()
        ])
    );
    assert_eq!(writes(&github), ["edit #1"]);
    let body = &github.issues()[0].body;
    assert!(body.contains(NEW_SHA), "{body}");
}

#[test]
fn a_refreshed_committed_root_closes_the_issue_with_its_comment() {
    // Catches: an issue left open after the pull request that refreshed the root merged.
    let roots = Roots::new("refreshed", &new_root(), &new_root());
    let github = FakeRuns::default();
    github.open_issue(&repo(), TITLE, "old").expect("issue");
    github.writes.borrow_mut().clear();
    assert_eq!(
        roots.sync(&github),
        Ok(vec![
            "the committed root is the live one: closed issue #1".to_owned()
        ])
    );
    assert_eq!(writes(&github), [format!("close #1: {CLOSE_COMMENT}")]);
    assert_eq!(github.issues(), Vec::<Issue>::new());
}

#[test]
fn of_two_open_issues_of_the_title_the_lowest_number_is_the_one_and_others_are_left_alone() {
    // Catches: the newer of two duplicates kept while the older goes stale, and an issue of
    // another title rewritten or closed.
    let roots = Roots::new("two", &old_root(), &new_root());
    let github = FakeRuns::default();
    github
        .open_issue(&repo(), "Releases are held", "x")
        .expect("issue");
    github.open_issue(&repo(), TITLE, "first").expect("issue");
    github.open_issue(&repo(), TITLE, "second").expect("issue");
    github.writes.borrow_mut().clear();
    assert_eq!(
        roots.sync(&github),
        Ok(vec![
            "the committed root is not the live one: updated issue #2".to_owned()
        ])
    );
    let same = Roots::new("two-same", &new_root(), &new_root());
    assert_eq!(
        same.sync(&github),
        Ok(vec![
            "the committed root is the live one: closed issue #2".to_owned()
        ])
    );
    assert_eq!(
        writes(&github),
        ["edit #2".to_owned(), format!("close #2: {CLOSE_COMMENT}")]
    );
    assert_eq!(
        github.issues(),
        vec![
            issue(1, "Releases are held", "x"),
            issue(3, TITLE, "second")
        ]
    );
}

#[test]
fn a_file_that_is_missing_or_no_trusted_root_fails_before_github_is_asked() {
    // Catches: a fetch that printed nothing or an error page read as a rotation (an issue
    // opened for nothing) or as the same root (an open issue closed); a committed file that
    // went bad passed over; and the issue touched on a run that failed.
    let down = Down::default();
    let good = old_root();
    let serde = serde_json::from_str::<serde_json::Value>("not json")
        .expect_err("not JSON")
        .to_string();
    let not_json = format!("line 1 is not JSON: {serde}");
    let cases: [(&str, &str, &str); 5] = [
        ("", "live", "it is empty"),
        ("not json\n", "live", &not_json),
        ("[1]\n", "live", "line 1 is not a JSON object"),
        (
            "{\"mediaType\":\"application/json\"}\n",
            "live",
            "line 1 has mediaType \"application/json\", not application/vnd.dev.sigstore.trustedroot+json",
        ),
        ("{}\n", "committed", "line 1 has no mediaType"),
    ];
    for (n, (bad, which, why)) in cases.into_iter().enumerate() {
        let roots = if which == "live" {
            Roots::new(&format!("bad-{n}"), &good, bad)
        } else {
            Roots::new(&format!("bad-{n}"), bad, &good)
        };
        let path = if which == "live" {
            roots.live()
        } else {
            roots.committed()
        };
        assert_eq!(
            roots.sync(&down),
            Err(Error::NotARoot(format!(
                "{} is not a Sigstore trusted root: {why}",
                path.display()
            )))
        );
    }
    let missing = Roots::new("missing", &good, &good);
    std::fs::remove_file(missing.live()).expect("remove the live root");
    let err = missing.sync(&down).expect_err("no live root");
    assert_eq!(
        err.to_string(),
        format!(
            "read {}: No such file or directory (os error 2)",
            missing.live().display()
        )
    );
    assert_eq!(*down.calls.borrow(), Vec::<&str>::new());
}

/// A GitHub whose every call fails, and a record of the calls asked of it.
#[derive(Default)]
struct Down {
    calls: RefCell<Vec<&'static str>>,
}

impl Down {
    fn fail(&self, what: &'static str) -> PortError {
        self.calls.borrow_mut().push(what);
        PortError::new(format!("gh {what}"), "HTTP 502")
    }
}

impl GitHubRuns for Down {
    fn runs(&self, _: &Repo, _: &str, _: &Commit) -> Result<Vec<Run>, PortError> {
        Err(self.fail("runs"))
    }
    fn jobs(&self, _: &Repo, _: u64) -> Result<Vec<Job>, PortError> {
        Err(self.fail("jobs"))
    }
    fn on_main(&self, _: &Repo, _: &Commit) -> Result<bool, PortError> {
        Err(self.fail("on_main"))
    }
    fn open_issues(&self, _: &Repo) -> Result<Vec<Issue>, PortError> {
        Err(self.fail("open_issues"))
    }
    fn open_issue(&self, _: &Repo, _: &str, _: &str) -> Result<u64, PortError> {
        Err(self.fail("open_issue"))
    }
    fn edit_issue(&self, _: &Repo, _: u64, _: &str) -> Result<(), PortError> {
        Err(self.fail("edit_issue"))
    }
    fn close_issue(&self, _: &Repo, _: u64, _: &str) -> Result<(), PortError> {
        Err(self.fail("close_issue"))
    }
}

/// A GitHub that lists `open` and whose every write fails.
struct ReadOnly {
    open: Vec<Issue>,
    down: Down,
}

impl GitHubRuns for ReadOnly {
    fn runs(&self, repo: &Repo, w: &str, c: &Commit) -> Result<Vec<Run>, PortError> {
        self.down.runs(repo, w, c)
    }
    fn jobs(&self, repo: &Repo, run: u64) -> Result<Vec<Job>, PortError> {
        self.down.jobs(repo, run)
    }
    fn on_main(&self, repo: &Repo, c: &Commit) -> Result<bool, PortError> {
        self.down.on_main(repo, c)
    }
    fn open_issues(&self, _: &Repo) -> Result<Vec<Issue>, PortError> {
        Ok(self.open.clone())
    }
    fn open_issue(&self, repo: &Repo, t: &str, b: &str) -> Result<u64, PortError> {
        self.down.open_issue(repo, t, b)
    }
    fn edit_issue(&self, repo: &Repo, n: u64, b: &str) -> Result<(), PortError> {
        self.down.edit_issue(repo, n, b)
    }
    fn close_issue(&self, repo: &Repo, n: u64, c: &str) -> Result<(), PortError> {
        self.down.close_issue(repo, n, c)
    }
}

#[test]
fn a_github_call_that_fails_fails_the_verb_with_its_reason() {
    // Catches: a failed list read as "no open issue" (which would open a second one), and a
    // failed open, rewrite or close reported as done.
    let rotated = Roots::new("down-rotated", &old_root(), &new_root());
    let same = Roots::new("down-same", &new_root(), &new_root());
    let down = Down::default();
    assert_eq!(
        rotated.sync(&down).map_err(|e| e.to_string()),
        Err("gh open_issues: HTTP 502".to_owned())
    );
    assert_eq!(*down.calls.borrow(), ["open_issues"]);
    for (roots, open, call) in [
        (&rotated, vec![], "open_issue"),
        (&rotated, vec![issue(3, TITLE, "old")], "edit_issue"),
        (&same, vec![issue(3, TITLE, "old")], "close_issue"),
    ] {
        let github = ReadOnly {
            open,
            down: Down::default(),
        };
        assert_eq!(
            roots.sync(&github),
            Err(Error::Port(PortError::new(
                format!("gh {call}"),
                "HTTP 502"
            )))
        );
        assert_eq!(*github.down.calls.borrow(), [call]);
    }
    // The fakes' other ports fail too, and are never asked by this verb.
    let commit = crate::release::fakes::nth_commit(1);
    assert!(down.runs(&repo(), "ci.yml", &commit).is_err());
    assert!(down.jobs(&repo(), 1).is_err());
    assert!(down.on_main(&repo(), &commit).is_err());
    let read_only = ReadOnly {
        open: vec![],
        down: Down::default(),
    };
    assert!(read_only.runs(&repo(), "ci.yml", &commit).is_err());
    assert!(read_only.jobs(&repo(), 1).is_err());
    assert!(read_only.on_main(&repo(), &commit).is_err());
}

#[test]
fn decide_covers_every_row_of_the_table() {
    // Catches: a row of the module's table that does something else.
    let open = issue(4, TITLE, "body");
    assert_eq!(decide(true, "body", None), Action::Nothing);
    assert_eq!(decide(true, "body", Some(&open)), Action::Close(4));
    assert_eq!(decide(false, "body", None), Action::Create);
    assert_eq!(decide(false, "body", Some(&open)), Action::Unchanged(4));
    assert_eq!(decide(false, "other", Some(&open)), Action::Update(4));
}
