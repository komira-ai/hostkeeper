//! A version of the binary directory that is a runnable directory (docs/design/mojo-hostkeeper.md,
//! step H33): a program and the `lib/` it loads its libraries from, staged, checked, switched to
//! and from, handed over to and compared beside the versions of one file.

use std::fs;
use std::io;
use std::os::unix::fs::{PermissionsExt, symlink};
use std::path::{Path, PathBuf};

use hostkeeper_steps::handover::{AtStart, at_start};
use hostkeeper_steps::runnable::{LIBS, PROGRAM};
use hostkeeper_steps::selfupdate::{FollowOn, Layout, SelfUpdateError, follow_on, settle};
use hostkeeper_steps::{ArtifactError, Settled, Staged};

use super::{UPDATER, binary, links, ok, release, updating};
use crate::support::Scratch;

/// A release tree under `dir` whose updater binary has `program`'s text and whose `bin/lib/`
/// holds one library per `(name, text)`, sealed.
fn release_with_libs(dir: &Path, name: &str, program: &str, libs: &[(&str, &str)]) -> Staged {
    let tree = dir.join(format!("release-{name}"));
    fs::create_dir_all(tree.join("bin/lib")).unwrap();
    fs::write(tree.join(UPDATER), program).unwrap();
    for (lib, text) in libs {
        fs::write(tree.join("bin/lib").join(lib), text).unwrap();
    }
    Staged::seal(&tree).unwrap()
}

/// Two library files under `dir`, `liba.dylib` and `libb.dylib`.
fn two_libs(dir: &Path) -> Vec<PathBuf> {
    vec![
        binary(dir, "liba.dylib", "lib a"),
        binary(dir, "libb.dylib", "lib b"),
    ]
}

fn mode(path: &Path) -> u32 {
    fs::symlink_metadata(path).unwrap().permissions().mode() & 0o7777
}

/// What the directory `dir` holds, each entry's relative name, mode and text (empty for a
/// directory), in name order.
fn entries(dir: &Path) -> Vec<(String, u32, String)> {
    fn walk(root: &Path, at: &Path, out: &mut Vec<(String, u32, String)>) {
        let mut names: Vec<_> = fs::read_dir(at)
            .unwrap()
            .map(|e| e.unwrap().path())
            .collect();
        names.sort();
        for path in names {
            let rel = path
                .strip_prefix(root)
                .unwrap()
                .to_string_lossy()
                .into_owned();
            let meta = fs::symlink_metadata(&path).unwrap();
            let text = match meta.is_file() {
                true => fs::read_to_string(&path).unwrap(),
                false => String::new(),
            };
            out.push((rel, meta.permissions().mode() & 0o7777, text));
            if meta.is_dir() {
                walk(root, &path, out);
            }
        }
    }
    let mut out = Vec::new();
    walk(dir, dir, &mut out);
    out
}

/// Catches a runnable directory staged as a file, with a lost library, the wrong mode or a moved
/// link: staging puts the program at `versions/<v>/hostkeeper` and each library at
/// `versions/<v>/lib/<name>`, every file and directory 0755, changes neither `current` nor
/// `previous`, leaves no staging name, and the version starts and runs by
/// `versions/<v>/hostkeeper`; a file version's program is the file.
#[test]
fn a_runnable_directory_is_staged_as_a_directory_version_beside_the_files() {
    let s = Scratch::new("su-run-stage");
    let layout = Layout::new(&s.path().join("bin"));
    layout
        .stage("1.0.0", &binary(s.path(), "one", "one"))
        .unwrap();
    layout.switch("1.0.0").unwrap();
    let libs = two_libs(s.path());
    layout
        .stage_runnable("2.0.0", &binary(s.path(), "two", "two"), &libs)
        .unwrap();
    let at = layout.dir().join("versions/2.0.0");
    assert_eq!(mode(&at), 0o755);
    assert_eq!(
        entries(&at),
        [
            ("hostkeeper".to_owned(), 0o755, "two".to_owned()),
            ("lib".to_owned(), 0o755, String::new()),
            ("lib/liba.dylib".to_owned(), 0o755, "lib a".to_owned()),
            ("lib/libb.dylib".to_owned(), 0o755, "lib b".to_owned()),
        ]
    );
    assert_eq!((PROGRAM, LIBS), ("hostkeeper", "lib"));
    assert_eq!(links(&layout), (Some("1.0.0".to_owned()), None));
    assert!(!layout.dir().join("versions/.2.0.0.stage").exists());
    layout.check_binary("2.0.0").unwrap();
    layout.check_binary("1.0.0").unwrap();
    assert_eq!(layout.program_path("2.0.0").unwrap(), at.join("hostkeeper"));
    assert_eq!(
        layout.program_path("1.0.0").unwrap(),
        layout.dir().join("versions/1.0.0")
    );
    assert_eq!(
        layout.program_path("3.0.0").unwrap_err().kind(),
        io::ErrorKind::NotFound
    );
}

/// Catches a runnable directory staged from what is not one, or over what runs: no library, two
/// libraries of one name and a library of a hidden name are refused before anything is written;
/// the version `current` or `previous` names is refused and left byte for byte; a package
/// directory stages no runnable directory; a library that cannot be read stages nothing.
#[test]
fn staging_a_runnable_directory_refuses_what_is_not_one() {
    let s = Scratch::new("su-run-refuse");
    let layout = Layout::new(&s.path().join("bin"));
    let program = binary(s.path(), "prog", "prog");
    let a = binary(s.path(), "liba.dylib", "a");
    let dot = binary(s.path(), ".liba.dylib", "a");
    let twice = s.path().join("other");
    fs::create_dir(&twice).unwrap();
    let twice = binary(&twice, "liba.dylib", "again");
    for libs in [vec![], vec![a.clone(), twice], vec![dot]] {
        let err = layout.stage_runnable("2.0.0", &program, &libs).unwrap_err();
        assert_eq!(err.kind(), io::ErrorKind::InvalidInput, "{libs:?}");
        assert!(!layout.dir().join("versions/2.0.0").exists());
    }
    assert!(
        layout
            .stage_runnable("2.0.0", &program, &[s.path().join("absent")])
            .is_err()
    );
    assert!(!layout.dir().join("versions/2.0.0").exists());

    layout
        .stage_runnable("1.0.0", &program, std::slice::from_ref(&a))
        .unwrap();
    layout.switch("1.0.0").unwrap();
    let before = entries(&layout.dir().join("versions"));
    let other = binary(s.path(), "new", "new");
    let err = layout
        .stage_runnable("1.0.0", &other, std::slice::from_ref(&a))
        .unwrap_err();
    assert_eq!(err.kind(), io::ErrorKind::AlreadyExists);
    assert_eq!(
        layout.stage("1.0.0", &other).unwrap_err().kind(),
        io::ErrorKind::AlreadyExists
    );
    assert_eq!(entries(&layout.dir().join("versions")), before);

    let packages = Layout::package(&s.path().join("packages"));
    let err = packages
        .stage_runnable("1.0.0", &program, &[a])
        .unwrap_err();
    assert_eq!(err.kind(), io::ErrorKind::InvalidInput);
}

/// Catches a staging that trips on, or keeps, what an earlier one left: a `.<v>.stage` left by a
/// crash, a file or a directory, is replaced by either kind of staging; a version staged before
/// and never switched to is replaced by the other kind, file by directory and directory by file.
#[test]
fn a_leftover_or_an_earlier_staging_of_either_kind_is_replaced() {
    let s = Scratch::new("su-run-leftover");
    let layout = Layout::new(&s.path().join("bin"));
    let versions = layout.dir().join("versions");
    fs::create_dir_all(versions.join(".v1.stage/lib")).unwrap();
    fs::write(versions.join(".v1.stage/hostkeeper"), "half").unwrap();
    layout.stage("v1", &binary(s.path(), "one", "one")).unwrap();
    assert_eq!(fs::read_to_string(versions.join("v1")).unwrap(), "one");
    assert!(!versions.join(".v1.stage").exists());

    fs::write(versions.join(".v2.stage"), "half a binary").unwrap();
    let libs = two_libs(s.path());
    layout
        .stage_runnable("v2", &binary(s.path(), "two", "two"), &libs)
        .unwrap();
    assert_eq!(
        fs::read_to_string(versions.join("v2/hostkeeper")).unwrap(),
        "two"
    );
    assert!(!versions.join(".v2.stage").exists());

    layout
        .stage("v3", &binary(s.path(), "three", "three"))
        .unwrap();
    layout
        .stage_runnable("v3", &binary(s.path(), "three-dir", "three dir"), &libs)
        .unwrap();
    assert_eq!(
        layout.program_path("v3").unwrap(),
        versions.join("v3/hostkeeper")
    );
    assert_eq!(
        fs::read_to_string(versions.join("v3/hostkeeper")).unwrap(),
        "three dir"
    );
    layout
        .stage("v3", &binary(s.path(), "three-file", "three file"))
        .unwrap();
    assert_eq!(
        fs::read_to_string(versions.join("v3")).unwrap(),
        "three file"
    );
    for v in ["v1", "v2", "v3"] {
        layout.check_binary(v).unwrap();
    }
}

/// Catches a directory taken for a runnable directory that cannot run: a directory version with
/// no program, a program that is not executable or is a link, a `lib` that is a link, missing or
/// holds a directory, an entry beside the two, and a `versions/<v>` that is itself a link to a
/// runnable directory, each does not start; `switch` and `set_next` refuse it and move no link.
#[test]
fn a_directory_version_that_is_not_a_runnable_directory_does_not_start() {
    let s = Scratch::new("su-run-odd");
    let layout = Layout::new(&s.path().join("bin"));
    let libs = two_libs(s.path());
    let good = s.path().join("good");
    let staged = Layout::new(&good);
    staged
        .stage_runnable("g", &binary(s.path(), "prog", "prog"), &libs)
        .unwrap();
    layout.stage("v1", &binary(s.path(), "one", "one")).unwrap();
    layout.switch("v1").unwrap();
    let v2 = layout.dir().join("versions/v2");
    let elsewhere = good.join("versions/g");
    type Spoil = Box<dyn Fn(&Path)>;
    let cases: [(&str, Spoil); 8] = [
        (
            "no program",
            Box::new(|d| fs::remove_file(d.join("hostkeeper")).unwrap()),
        ),
        (
            "a program without an execute bit",
            Box::new(|d| {
                fs::set_permissions(d.join("hostkeeper"), fs::Permissions::from_mode(0o644))
                    .unwrap()
            }),
        ),
        (
            "a program that is a link",
            Box::new(|d| {
                fs::rename(d.join("hostkeeper"), d.join("lib/real")).unwrap();
                symlink("lib/real", d.join("hostkeeper")).unwrap();
            }),
        ),
        (
            "a lib that is a link",
            Box::new(|d| {
                fs::rename(d.join("lib"), d.join("../libs-elsewhere")).unwrap();
                symlink("../libs-elsewhere", d.join("lib")).unwrap();
            }),
        ),
        (
            "no lib",
            Box::new(|d| fs::remove_dir_all(d.join("lib")).unwrap()),
        ),
        (
            "a lib holding a directory",
            Box::new(|d| fs::create_dir(d.join("lib/sub")).unwrap()),
        ),
        (
            "an entry beside the two",
            Box::new(|d| fs::write(d.join("README"), "x").unwrap()),
        ),
        (
            "a link to a runnable directory",
            Box::new(move |d| {
                fs::remove_dir_all(d).unwrap();
                symlink(&elsewhere, d).unwrap();
            }),
        ),
    ];
    for (what, spoil) in cases {
        if fs::symlink_metadata(&v2).is_ok_and(|m| m.is_dir()) {
            fs::remove_dir_all(&v2).unwrap();
        } else if fs::symlink_metadata(&v2).is_ok() {
            fs::remove_file(&v2).unwrap();
        }
        let _ = fs::remove_dir_all(layout.dir().join("versions/libs-elsewhere"));
        layout
            .stage_runnable("v2", &binary(s.path(), "two", "two"), &libs)
            .unwrap();
        layout.check_binary("v2").unwrap();
        spoil(&v2);
        let err = layout.check_binary("v2").unwrap_err();
        assert_eq!(err.kind(), io::ErrorKind::InvalidData, "{what}: {err}");
        assert!(layout.switch("v2").is_err(), "{what}");
        assert!(layout.set_next("v2").is_err(), "{what}");
        assert_eq!(links(&layout), (Some("v1".to_owned()), None), "{what}");
        assert_eq!(layout.next().unwrap(), None, "{what}");
    }
}

/// Catches a switch that treats the two kinds differently: from a file version to a runnable
/// directory and back, `previous` is what `current` was and each program runs by its own path,
/// and a second switch back to the runnable directory finds it whole.
#[test]
fn a_switch_goes_from_a_file_version_to_a_runnable_directory_and_back() {
    let s = Scratch::new("su-run-switch");
    let layout = Layout::new(&s.path().join("bin"));
    layout.stage("v1", &binary(s.path(), "one", "one")).unwrap();
    layout
        .stage_runnable("v2", &binary(s.path(), "two", "two"), &two_libs(s.path()))
        .unwrap();
    layout.switch("v1").unwrap();
    layout.switch("v2").unwrap();
    assert_eq!(
        links(&layout),
        (Some("v2".to_owned()), Some("v1".to_owned()))
    );
    let current = layout.current().unwrap().unwrap();
    assert_eq!(
        fs::read_to_string(layout.program_path(&current).unwrap()).unwrap(),
        "two"
    );
    layout.switch("v1").unwrap();
    assert_eq!(
        links(&layout),
        (Some("v1".to_owned()), Some("v2".to_owned()))
    );
    assert_eq!(fs::read_to_string(layout.current_path()).unwrap(), "one");
    layout.switch("v2").unwrap();
    assert_eq!(
        links(&layout),
        (Some("v2".to_owned()), Some("v1".to_owned()))
    );
    assert_eq!(
        fs::read_to_string(layout.current_path().join("lib/libb.dylib")).unwrap(),
        "lib b"
    );
}

/// Catches a release with libraries staged as its program alone (the program would not load from
/// `versions/<v>`), or handed over through the link: the follow-on of a release whose tree has
/// `lib/` beside the binary stages a runnable directory, links `next`, and the old binary's start
/// execs `versions/<v>/hostkeeper` by its own path; the new one's start confirms it.
#[test]
fn the_follow_on_stages_a_release_with_lib_beside_its_binary_as_a_runnable_directory() {
    let s = Scratch::new("su-run-follow");
    let layout = Layout::new(&s.path().join("bin"));
    layout.stage("v1", &binary(s.path(), "one", "one")).unwrap();
    layout.switch("v1").unwrap();
    let v2 = release_with_libs(
        s.path(),
        "v2",
        "two",
        &[("libb.dylib", "b"), ("liba.dylib", "a")],
    );
    let store = updating(&s, "v2");
    let followed = follow_on(
        &ok(),
        &store,
        &layout,
        "v1",
        "v2",
        &v2,
        Path::new(UPDATER),
        None,
    );
    assert_eq!(followed.unwrap(), FollowOn::Restart);
    assert_eq!(
        entries(&layout.dir().join("versions/v2")),
        [
            ("hostkeeper".to_owned(), 0o755, "two".to_owned()),
            ("lib".to_owned(), 0o755, String::new()),
            ("lib/liba.dylib".to_owned(), 0o755, "a".to_owned()),
            ("lib/libb.dylib".to_owned(), 0o755, "b".to_owned()),
        ]
    );
    assert_eq!(layout.next().unwrap(), Some("v2".to_owned()));
    assert_eq!(links(&layout), (Some("v1".to_owned()), None));
    let exec = AtStart::Exec {
        binary: layout.dir().join("versions/v2/hostkeeper"),
        starts: 1,
    };
    assert_eq!(at_start(&layout, &store, "v1").unwrap(), exec);
    assert_eq!(settle(&layout, &store, "v2").unwrap(), Settled::Confirmed);
    assert_eq!(
        links(&layout),
        (Some("v2".to_owned()), Some("v1".to_owned()))
    );
    assert_eq!(layout.next().unwrap(), None);
}

/// The old binary's start execs the new one, which then confirms itself: the hand-over of the
/// update to `version` that `follow_on` left waiting, from the binary `from`.
fn hand_over(layout: &Layout, store: &hostkeeper_steps::RecordStore, from: &str, version: &str) {
    let at = at_start(layout, store, from).unwrap();
    let AtStart::Exec { binary, starts: 1 } = at else {
        panic!("{from} does not exec {version}: {at:?}");
    };
    assert_eq!(binary, layout.program_path(version).unwrap());
    assert_eq!(settle(layout, store, version).unwrap(), Settled::Confirmed);
}

/// Catches a rollback that cannot cross the two kinds: from a file version to a runnable
/// directory, back to the file (the version `previous` names, not staged again and handed over
/// to because it holds the verified binary), and forward to the runnable directory again (in
/// place, whole, handed over to by its program), each a hand-over confirmed by the binary it
/// switched to.
#[test]
fn a_rollback_from_a_runnable_directory_to_a_file_and_back_hands_over_each_way() {
    let s = Scratch::new("su-run-rollback");
    let layout = Layout::new(&s.path().join("bin"));
    let one = binary(s.path(), "one", "one");
    layout.stage("v1", &one).unwrap();
    layout.switch("v1").unwrap();
    let v1 = release(s.path(), "v1", &one);
    let v2 = release_with_libs(s.path(), "v2", "two", &[("liba.dylib", "a")]);
    let updater = Path::new(UPDATER);
    let steps = [("v1", "v2", &v2), ("v2", "v1", &v1), ("v1", "v2", &v2)];
    for (from, to, rel) in steps {
        let store = updating(&s, to);
        let followed = follow_on(&ok(), &store, &layout, from, to, rel, updater, None).unwrap();
        assert_eq!(followed, FollowOn::Restart, "{from} to {to}");
        hand_over(&layout, &store, from, to);
        assert_eq!(links(&layout), (Some(to.to_owned()), Some(from.to_owned())));
    }
    assert_eq!(
        fs::read_to_string(layout.dir().join("versions/v1")).unwrap(),
        "one"
    );
    layout.check_binary("v2").unwrap();
}

/// Catches a return to a version in place that holds something else than the verified release:
/// with a runnable directory `previous`, a release of that version whose library differs, that
/// has one library more, or that has none, is refused with nothing staged or linked; with a file
/// `previous`, a release of it with libraries is refused the same way.
#[test]
fn a_version_in_place_of_another_shape_or_other_bytes_is_refused() {
    let s = Scratch::new("su-run-in-place");
    let layout = Layout::new(&s.path().join("bin"));
    let libs = [binary(s.path(), "liba.dylib", "a")];
    layout
        .stage_runnable("v2", &binary(s.path(), "two", "two"), &libs)
        .unwrap();
    layout.stage("v1", &binary(s.path(), "one", "one")).unwrap();
    layout.switch("v2").unwrap();
    layout.switch("v1").unwrap();
    let updater = Path::new(UPDATER);
    let other_lib = release_with_libs(s.path(), "v2-lib", "two", &[("liba.dylib", "other")]);
    let more = release_with_libs(
        s.path(),
        "v2-more",
        "two",
        &[("liba.dylib", "a"), ("libc.dylib", "c")],
    );
    let other_name = release_with_libs(s.path(), "v2-name", "two", &[("libz.dylib", "a")]);
    let alone = release(s.path(), "v2-alone", &binary(s.path(), "two-alone", "two"));
    let before = entries(layout.dir());
    for (what, rel) in [
        ("other bytes", &other_lib),
        ("one more", &more),
        ("other name", &other_name),
        ("none", &alone),
    ] {
        let store = updating(&s, "v2");
        let err = follow_on(&ok(), &store, &layout, "v1", "v2", rel, updater, None).unwrap_err();
        let SelfUpdateError::Io(io) = &err else {
            panic!("{what}: {err}");
        };
        assert_eq!(io.kind(), io::ErrorKind::AlreadyExists, "{what}");
        assert_eq!(entries(layout.dir()), before, "{what}");
    }
    let with_libs = release_with_libs(s.path(), "v1-libs", "one", &[("liba.dylib", "a")]);
    layout.switch("v2").unwrap();
    let store = updating(&s, "v1");
    let err = follow_on(
        &ok(),
        &store,
        &layout,
        "v2",
        "v1",
        &with_libs,
        updater,
        None,
    )
    .unwrap_err();
    assert!(matches!(&err, SelfUpdateError::Io(e) if e.kind() == io::ErrorKind::AlreadyExists));
    assert_eq!(layout.next().unwrap(), None);
    let two = s.path().join("two");
    assert!(
        layout
            .holds("v2", &two, &[s.path().join("liba.dylib")])
            .unwrap()
    );
    assert!(!layout.holds("v2", &two, &[]).unwrap());
    let twice = [s.path().join("liba.dylib"), s.path().join("liba.dylib")];
    assert!(!layout.holds("v2", &two, &twice).unwrap());
    assert!(layout.holds("v1", &s.path().join("one"), &[]).unwrap());
    assert!(!layout.holds("v1", &two, &[]).unwrap());
    assert!(layout.holds("v9", &two, &[]).is_err());
}

/// Catches a release whose `lib/` is not what a runnable directory holds being staged, or read
/// as a program of one file: a `lib` that is a file, a link, or a directory holding a directory
/// or a link, is refused by name and stages nothing; a release with no `lib` has none; the
/// libraries are given in name order.
#[test]
fn a_release_whose_lib_is_not_a_directory_of_files_is_refused_before_anything_is_staged() {
    let s = Scratch::new("su-run-lib");
    let updater = Path::new(UPDATER);
    let libs = release_with_libs(s.path(), "ok", "p", &[("libz", "z"), ("liba", "a")]);
    let tree = s.path().join("release-ok");
    assert_eq!(
        libs.check_libs(updater).unwrap(),
        [tree.join("bin/lib/liba"), tree.join("bin/lib/libz")]
    );
    let none = release(s.path(), "none", &binary(s.path(), "p", "p"));
    assert_eq!(none.check_libs(updater).unwrap(), Vec::<PathBuf>::new());

    // A release of the daemon holds its program under `tree/`, where a link may be.
    let program = Path::new("tree/bin/p");
    type Lay = Box<dyn Fn(&Path)>;
    let cases: [(&str, &str, Lay); 4] = [
        (
            "file",
            "tree/bin/lib",
            Box::new(|t| fs::write(t.join("tree/bin/lib"), "x").unwrap()),
        ),
        (
            "link",
            "tree/bin/lib",
            Box::new(|t| {
                fs::create_dir(t.join("tree/bin/real")).unwrap();
                symlink("real", t.join("tree/bin/lib")).unwrap();
            }),
        ),
        (
            "dir",
            "tree/bin/lib/sub",
            Box::new(|t| fs::create_dir_all(t.join("tree/bin/lib/sub")).unwrap()),
        ),
        (
            "inner link",
            "tree/bin/lib/liba",
            Box::new(|t| {
                fs::create_dir(t.join("tree/bin/lib")).unwrap();
                fs::write(t.join("tree/bin/target"), "x").unwrap();
                symlink("../target", t.join("tree/bin/lib/liba")).unwrap();
            }),
        ),
    ];
    for (name, refused, lay) in cases {
        let tree = s.path().join(format!("release-{name}"));
        fs::create_dir_all(tree.join("tree/bin")).unwrap();
        fs::write(tree.join(program), "p").unwrap();
        lay(&tree);
        let rel = Staged::seal(&tree).unwrap();
        let err = rel.check_libs(program).unwrap_err();
        assert!(
            matches!(&err, ArtifactError::NotLibraries(p) if *p == tree.join(refused)),
            "{name}: {err}"
        );

        let layout = Layout::new(&s.path().join(format!("bin-{name}")));
        let store = updating(&s, "v2");
        let err = follow_on(&ok(), &store, &layout, "v1", "v2", &rel, program, None).unwrap_err();
        assert!(
            matches!(
                err,
                SelfUpdateError::Artifact(ArtifactError::NotLibraries(_))
            ),
            "{name}"
        );
        assert!(!layout.dir().join("versions/v2").exists(), "{name}");
        assert_eq!(layout.next().unwrap(), None, "{name}");
    }
    let changed = release_with_libs(s.path(), "changed", "p", &[("liba", "a")]);
    fs::write(s.path().join("release-changed/bin/lib/liba"), "b").unwrap();
    assert!(matches!(
        changed.check_libs(updater),
        Err(ArtifactError::Changed { .. })
    ));
}

/// Catches a layout this build cannot read or update when a release of one file wrote it: a
/// binary directory laid down as every release before this one leaves it (`versions/<v>` one
/// executable file, `current` a relative link to it, no `previous`), is read, updated to a release
/// whose program is a runnable directory by the hand-over, and left with the old file whole as
/// `previous`.
#[test]
fn a_binary_directory_a_release_of_one_file_wrote_is_updated_to_a_runnable_directory() {
    let s = Scratch::new("su-run-old");
    let dir = s.path().join("bin");
    fs::create_dir_all(dir.join("versions")).unwrap();
    fs::write(dir.join("versions/0.1.218"), "#!released\n").unwrap();
    fs::set_permissions(
        dir.join("versions/0.1.218"),
        fs::Permissions::from_mode(0o755),
    )
    .unwrap();
    symlink("versions/0.1.218", dir.join("current")).unwrap();
    let layout = Layout::new(&dir);
    assert_eq!(links(&layout), (Some("0.1.218".to_owned()), None));
    layout.check_binary("0.1.218").unwrap();

    let next = release_with_libs(s.path(), "0.1.700", "#!this\n", &[("libKGEN.dylib", "k")]);
    let store = updating(&s, "0.1.700");
    let followed = follow_on(
        &ok(),
        &store,
        &layout,
        "0.1.218",
        "0.1.700",
        &next,
        Path::new(UPDATER),
        None,
    );
    assert_eq!(followed.unwrap(), FollowOn::Restart);
    hand_over(&layout, &store, "0.1.218", "0.1.700");
    assert_eq!(
        links(&layout),
        (Some("0.1.700".to_owned()), Some("0.1.218".to_owned()))
    );
    assert_eq!(
        fs::read_to_string(dir.join("versions/0.1.218")).unwrap(),
        "#!released\n"
    );
    assert_eq!(
        fs::read_link(dir.join("previous")).unwrap(),
        Path::new("versions/0.1.218")
    );
    assert_eq!(
        fs::read_link(dir.join("current")).unwrap(),
        Path::new("versions/0.1.700")
    );
}
