//! The check of the operator API's reference pages (`src/reference.rs`), on directories of pages
//! the tests write, by hand, as `protodoc pages` lays them out: every method's page or reason
//! against the real protos and docs/docs.toml, a page of another package's service, the golden
//! page of `Releases/Converge`, and the command line and inputs it refuses.

use std::ffi::OsString;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

use hostkeeper_doc_examples::reference::{Args, ReferenceError, Refusal, check, parse, run};
use hostkeeper_proto::FILE_DESCRIPTOR_SET;
use hostkeeper_proto::api_set::OPERATOR_PACKAGE;
use hostkeeper_testkit::Scratch;
use prost_reflect::DescriptorPool;

/// A package the operator package's files import, whose page the reference may hold.
const AGENT_PACKAGE: &str = "hostkeeper.agent.v1";

/// A path of the repository.
fn repo(path: &str) -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../..")
        .join(path)
}

/// The golden page of `Releases/Converge`, written by hand.
fn golden() -> PathBuf {
    repo("docs/reference/releases_converge.md.golden")
}

/// A new, empty directory of this test's own, removed when it is dropped.
fn scratch(name: &str) -> Scratch {
    Scratch::under(Path::new(env!("CARGO_TARGET_TMPDIR")), name).expect("a scratch directory")
}

/// `text` at `dir/page`, its directory made.
fn put(dir: &Path, page: &str, text: &[u8]) {
    let path = dir.join(page);
    std::fs::create_dir_all(path.parent().expect("a parent")).expect("the directory");
    std::fs::write(path, text).expect("the page");
}

/// Every `<Service>/<Method>` of the operator package.
fn methods() -> Vec<String> {
    let pool = DescriptorPool::decode(FILE_DESCRIPTOR_SET).expect("the set decodes");
    pool.services()
        .filter(|s| s.package_name() == OPERATOR_PACKAGE)
        .flat_map(|s| {
            s.methods()
                .map(|m| format!("{}/{}", s.name(), m.name()))
                .collect::<Vec<_>>()
        })
        .collect()
}

/// The pages of every method but those that start with one of `skip`, and the package's page, in
/// `dir`.
fn pages(dir: &Path, skip: &[&str]) {
    for method in methods() {
        if skip.iter().any(|s| method.starts_with(s)) {
            continue;
        }
        put(dir, &format!("{method}.md"), b"# a page\n");
        let service = method.split('/').next().expect("a service");
        put(dir, &format!("{service}.md"), b"# a service\n");
    }
    put(dir, &format!("{OPERATOR_PACKAGE}.md"), b"# the package\n");
    // The pages of the types a method page reaches, a directory per package.
    put(
        dir,
        &format!("{OPERATOR_PACKAGE}/Convergence.md"),
        b"# a message\n",
    );
    put(
        dir,
        &format!("{AGENT_PACKAGE}/HostIdentity.md"),
        b"# a message of a package a page reaches\n",
    );
    put(
        dir,
        &format!("{AGENT_PACKAGE}.md"),
        b"# a package a page reaches\n",
    );
}

/// The arguments of a check of `api` with docs.toml `docs` and `goldens`.
fn args(docs: PathBuf, api: &Path, goldens: &[(&str, PathBuf)]) -> Args {
    Args {
        docs,
        api: api.to_path_buf(),
        goldens: goldens
            .iter()
            .map(|(p, f)| ((*p).to_owned(), f.clone()))
            .collect(),
    }
}

/// Catches: a method of `hostkeeper.operator.v1` with no page and no reason in docs.toml's
/// `[api.excluded]`, which would leave the reference without it unsaid; and a reason taken from
/// an `[api.excluded]` entry that gives none.
#[test]
fn every_method_has_a_page_or_a_reason() {
    let dir = scratch("reference-every-method");
    // The Mdm methods have no page: docs/docs.toml gives each a reason.
    pages(dir.path(), &["Mdm/"]);
    let docs = repo("docs/docs.toml");
    assert_eq!(
        check(FILE_DESCRIPTOR_SET, &args(docs.clone(), dir.path(), &[])).expect("checked"),
        []
    );

    std::fs::remove_file(dir.path().join("Releases/Converge.md")).expect("removed");
    assert_eq!(
        check(FILE_DESCRIPTOR_SET, &args(docs, dir.path(), &[])).expect("checked"),
        [Refusal::NoPage {
            method: "Releases/Converge".to_owned(),
            page: "Releases/Converge.md".to_owned(),
        }]
    );

    // A docs.toml whose only reason is blank, and that has no other: every Mdm method is refused.
    let blank = dir.path().join("blank.toml");
    std::fs::write(&blank, "[api.excluded]\n\"Mdm/Status\" = \"  \"\n").expect("written");
    let refusals = check(FILE_DESCRIPTOR_SET, &args(blank, dir.path(), &[])).expect("checked");
    let mdm = methods().iter().filter(|m| m.starts_with("Mdm/")).count();
    assert_eq!(refusals.len(), mdm + 1, "{refusals:?}");
    assert!(refusals.contains(&Refusal::NoPage {
        method: "Mdm/Status".to_owned(),
        page: "Mdm/Status.md".to_owned(),
    }));
    let Refusal::NoPage { method, page } = &refusals[0] else {
        panic!("{refusals:?}");
    };
    assert_eq!(
        refusals[0].to_string(),
        format!(
            "{method}: no page {page} and no reason in docs.toml's [api.excluded]; a method has its \
             page or a reason"
        )
    );
}

/// Catches: the page of `Releases/Converge` differing from the page written by hand, which
/// buildrules' protodoc holds its own output of the same method to, and the first line that
/// differs misnamed; and a golden whose page is not there passing.
#[expect(
    non_snake_case,
    reason = "named for the method whose page it holds, Releases/Converge"
)]
#[test]
fn reference_page_for_Releases_Converge_equals_golden() {
    let dir = scratch("reference-golden");
    pages(dir.path(), &["Mdm/"]);
    let docs = repo("docs/docs.toml");
    let text = std::fs::read(golden()).expect("the golden");
    put(dir.path(), "Releases/Converge.md", &text);
    let goldens = [("Releases/Converge.md", golden())];
    assert_eq!(
        check(
            FILE_DESCRIPTOR_SET,
            &args(docs.clone(), dir.path(), &goldens)
        )
        .expect("checked"),
        []
    );

    // Line 3, the method's header line, says another access.
    let changed = String::from_utf8(text.clone())
        .expect("UTF-8")
        .replace("access: read-only", "access: write");
    put(dir.path(), "Releases/Converge.md", changed.as_bytes());
    let refusals = check(
        FILE_DESCRIPTOR_SET,
        &args(docs.clone(), dir.path(), &goldens),
    )
    .expect("checked");
    assert_eq!(
        refusals,
        [Refusal::Golden {
            page: "Releases/Converge.md".to_owned(),
            golden: golden().display().to_string(),
            line: 3,
        }]
    );
    assert_eq!(
        refusals[0].to_string(),
        format!(
            "Releases/Converge.md: differs from {} at line 3",
            golden().display()
        )
    );

    // The page cut short after its first line: it differs at the line it lacks.
    put(dir.path(), "Releases/Converge.md", b"# Releases.Converge\n");
    let refusals = check(
        FILE_DESCRIPTOR_SET,
        &args(docs.clone(), dir.path(), &goldens),
    )
    .expect("checked");
    assert!(
        matches!(refusals[..], [Refusal::Golden { line: 2, .. }]),
        "{refusals:?}"
    );

    let missing = [("Releases/Gone.md", golden())];
    let refusals = check(FILE_DESCRIPTOR_SET, &args(docs, dir.path(), &missing)).expect("checked");
    assert_eq!(
        refusals,
        [Refusal::GoldenMissing {
            page: "Releases/Gone.md".to_owned(),
            golden: golden().display().to_string(),
        }]
    );
    assert_eq!(
        refusals[0].to_string(),
        format!(
            "Releases/Gone.md: no such page, though {} is its golden",
            golden().display()
        )
    );
}

/// Catches: pages of a service of another package (the host API's `Coordinator`, the frozen
/// `Admin`) in the operator API's reference, as a set that kept their services would write.
#[test]
fn a_page_of_another_package_s_service_is_refused() {
    let dir = scratch("reference-foreign");
    pages(dir.path(), &["Mdm/"]);
    put(dir.path(), "Coordinator/Heartbeat.md", b"# x\n");
    put(dir.path(), "Admin.md", b"# x\n");
    put(dir.path(), "notes.txt", b"not a page\n");
    let refusals = check(
        FILE_DESCRIPTOR_SET,
        &args(repo("docs/docs.toml"), dir.path(), &[]),
    )
    .expect("checked");
    assert_eq!(
        refusals,
        [
            Refusal::Foreign {
                page: "Coordinator".to_owned(),
                name: "Coordinator".to_owned(),
            },
            Refusal::Foreign {
                page: "Admin.md".to_owned(),
                name: "Admin".to_owned(),
            },
        ]
    );
    assert_eq!(
        refusals[1].to_string(),
        "Admin.md: a page of Admin, which is no service of hostkeeper.operator.v1"
    );
}

/// `parse` of string arguments.
fn parsed(words: &[&str]) -> Result<Args, String> {
    parse(words.iter().map(OsString::from)).map_err(|e| e.to_string())
}

/// Catches: a command line other than the usage line's taken, a flag given twice taking the last,
/// or a golden that is not `PAGE=FILE`.
#[test]
fn a_command_line_that_is_not_the_usage_line_is_refused() {
    assert_eq!(
        parsed(&[
            "--docs", "d.toml", "--api", "api", "--golden", "A/B.md=g", "--golden", "C.md=h"
        ]),
        Ok(Args {
            docs: PathBuf::from("d.toml"),
            api: PathBuf::from("api"),
            goldens: vec![
                ("A/B.md".to_owned(), PathBuf::from("g")),
                ("C.md".to_owned(), PathBuf::from("h")),
            ],
        })
    );
    let usage = Err(
        "usage: hostkeeper-doc-reference --docs FILE --api DIR [--golden PAGE=FILE]...".to_owned(),
    );
    for words in [
        &[][..],
        &["--docs", "d.toml"],
        &["--api", "api"],
        &["--docs", "d.toml", "--api"],
        &["--docs", "", "--api", "api"],
        &["--docs", "d", "--docs", "e", "--api", "api"],
        &["--docs", "d", "--api", "a", "--api", "b"],
        &["--docs", "d", "--api", "a", "--golden", "nofile"],
        &["--docs", "d", "--api", "a", "--golden", "=g"],
        &["--docs", "d", "--api", "a", "--golden", "p="],
        &["--docs", "d", "--api", "a", "--other", "x"],
    ] {
        assert_eq!(parsed(words), usage, "{words:?}");
    }
    let not_utf8 = parse([
        OsString::from("--docs"),
        OsString::from("d"),
        OsString::from("--api"),
        OsString::from("a"),
        OsString::from("--golden"),
        <OsString as std::os::unix::ffi::OsStringExt>::from_vec(b"p=\xff".to_vec()),
    ]);
    assert!(matches!(not_utf8, Err(ReferenceError::Usage)));
}

/// Catches: an input the check cannot read, or a docs.toml it cannot take, judged as if it were
/// empty instead of ending the check.
#[test]
fn an_input_that_cannot_be_read_ends_the_check() {
    let dir = scratch("reference-inputs");
    let api = dir.path().join("api");
    pages(&api, &[]);
    let write = |name: &str, text: &str| {
        let path = dir.path().join(name);
        std::fs::write(&path, text).expect("written");
        path
    };
    let cases: Vec<(PathBuf, &str)> = vec![
        (write("bad.toml", "[api\n"), ""),
        (
            write("table.toml", "[api]\nexcluded = 1\n"),
            "[api.excluded] is not a table",
        ),
        (
            write("text.toml", "[api.excluded]\n\"Mdm/Status\" = 1\n"),
            "[api.excluded] \"Mdm/Status\" is not a text",
        ),
    ];
    for (docs, why) in cases {
        let error =
            check(FILE_DESCRIPTOR_SET, &args(docs.clone(), &api, &[])).expect_err("refused");
        assert!(matches!(error, ReferenceError::Docs { .. }), "{error:?}");
        let text = error.to_string();
        let expected = format!("{}: {why}", docs.display());
        assert!(text.starts_with(&expected), "{text}");
    }
    let gone = dir.path().join("gone.toml");
    let error = check(FILE_DESCRIPTOR_SET, &args(gone.clone(), &api, &[])).expect_err("no file");
    assert!(
        error
            .to_string()
            .starts_with(&format!("cannot read {}: ", gone.display())),
        "{error}"
    );
    // A docs.toml with no [api] gives no reason: every method has its page here.
    let empty = write("empty.toml", "schema = 1\n");
    assert_eq!(
        check(FILE_DESCRIPTOR_SET, &args(empty.clone(), &api, &[])).expect("checked"),
        []
    );
    // The directory of the pages is not there.
    let error = check(
        FILE_DESCRIPTOR_SET,
        &args(empty.clone(), &dir.path().join("none"), &[]),
    )
    .expect_err("no directory");
    assert!(matches!(error, ReferenceError::Read { .. }), "{error:?}");
    // A golden that cannot be read.
    let error = check(
        FILE_DESCRIPTOR_SET,
        &args(
            empty.clone(),
            &api,
            &[("Releases/Converge.md", dir.path().join("none.golden"))],
        ),
    )
    .expect_err("no golden");
    assert!(error.to_string().starts_with("cannot read "), "{error}");
    // A set that does not decode.
    let error = check(&[0x0b], &args(empty, &api, &[])).expect_err("no set");
    assert!(
        error
            .to_string()
            .starts_with("the descriptor set does not decode: "),
        "{error}"
    );
}

/// Catches: the program's exit status not saying whether the pages passed, refused or could not
/// be checked, or its lines not naming why.
#[test]
fn the_program_exits_0_1_or_2_with_a_line_for_each_refusal() {
    let dir = scratch("reference-run");
    let api = dir.path().join("api");
    pages(&api, &["Mdm/"]);
    let docs = repo("docs/docs.toml").display().to_string();
    let words = |api: &Path| {
        vec![
            OsString::from("--docs"),
            OsString::from(&docs),
            OsString::from("--api"),
            api.as_os_str().to_owned(),
        ]
    };
    let mut err = Vec::new();
    assert_eq!(run(FILE_DESCRIPTOR_SET, words(&api), &mut err), 0);
    assert_eq!(String::from_utf8_lossy(&err), "");

    put(&api, "Admin.md", b"# x\n");
    let mut err = Vec::new();
    assert_eq!(run(FILE_DESCRIPTOR_SET, words(&api), &mut err), 1);
    assert_eq!(
        String::from_utf8_lossy(&err),
        "hostkeeper-doc-reference: Admin.md: a page of Admin, which is no service of \
         hostkeeper.operator.v1\n"
    );

    let mut err = Vec::new();
    assert_eq!(
        run(FILE_DESCRIPTOR_SET, Vec::<OsString>::new(), &mut err),
        2
    );
    assert_eq!(
        String::from_utf8_lossy(&err),
        "hostkeeper-doc-reference: usage: hostkeeper-doc-reference --docs FILE --api DIR \
         [--golden PAGE=FILE]...\n"
    );

    // The program itself, as the docs build runs it.
    let mut command = Command::new(env!("CARGO_BIN_EXE_hostkeeper-doc-reference"));
    command.env_clear().stdin(Stdio::null());
    #[expect(
        clippy::disallowed_methods,
        reason = "the coverage tool's own variable, passed on to the instrumented binary; no setting"
    )]
    let profile = std::env::var_os("LLVM_PROFILE_FILE");
    command.envs(profile.map(|p| ("LLVM_PROFILE_FILE", p)));
    let out = command.output().expect("run hostkeeper-doc-reference");
    assert_eq!(out.status.code(), Some(2));
}
