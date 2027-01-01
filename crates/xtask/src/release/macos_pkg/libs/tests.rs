//! The libraries of a runnable directory in the hostkeeper pkg: read from `lib/`, laid out beside
//! the binary, and read back by the check.

use std::path::{Path, PathBuf};

use super::*;
use crate::release::fakes::{FakePkgbuild, scratch};
use crate::release::macos_pkg::tests::version;
use crate::release::macos_pkg::tests::{
    BINARY, Expanded, dir_entry, good_entries, mode_of, odc_entry, request,
};
use crate::release::macos_pkg::{Sources, build, check};

/// A `lib/` of two dylibs in `dir`.
fn lib_dir(dir: &Path) -> PathBuf {
    let lib = dir.join("lib");
    std::fs::create_dir(&lib).expect("lib/");
    std::fs::write(lib.join("libB.dylib"), b"b").expect("a dylib");
    std::fs::write(lib.join("libA.dylib"), b"a").expect("a dylib");
    lib
}

#[test]
fn the_libs_are_read_in_name_order_and_laid_beside_the_program() {
    // Proves: `read` returns each file with its bytes sorted by name, and `path_beside` puts a
    // library in `lib/` of the program's directory, whatever the depth.
    // Catches: libraries in directory order (a pkg that differs between two runs), or a lib path
    // that is not where @loader_path/lib looks.
    let d = scratch("pkg-libs-read");
    assert_eq!(
        read(&lib_dir(&d)),
        Ok(vec![
            Lib {
                name: "libA.dylib".to_owned(),
                bytes: b"a".to_vec()
            },
            Lib {
                name: "libB.dylib".to_owned(),
                bytes: b"b".to_vec()
            },
        ])
    );
    assert_eq!(
        path_beside("usr/local/bin/hostkeeper", "x.dylib"),
        "usr/local/bin/lib/x.dylib"
    );
    assert_eq!(path_beside("program", "x.dylib"), "/lib/x.dylib");
}

#[test]
fn a_lib_directory_that_is_missing_empty_or_holds_a_directory_is_refused() {
    // Proves: each shape of lib/ that is not a directory of files is an error naming it.
    // Catches: a pkg of a Mojo program built with a partial or empty lib/.
    let d = scratch("pkg-libs-bad");
    assert!(matches!(read(&d.join("absent")), Err(Error::Io { .. })));
    let empty = d.join("empty");
    std::fs::create_dir(&empty).expect("dir");
    assert_eq!(
        read(&empty),
        Err(Error::Failed(format!("{}: holds no file", empty.display())))
    );
    let nested = d.join("nested");
    std::fs::create_dir_all(nested.join("sub")).expect("dirs");
    assert_eq!(
        read(&nested),
        Err(Error::Failed(format!(
            "{}: is not a regular file: the lib/ of a runnable directory holds files only",
            nested.join("sub").display()
        )))
    );
}

#[test]
fn the_pkg_installs_each_lib_beside_the_binary_with_mode_0755() {
    // Proves: with `libs` the stage holds `usr/local/bin/lib/<name>` for each dylib, mode 0755
    // under a 0755 `lib` directory, and pkgbuild is handed that tree; the other entries are as
    // without `libs`.
    // Catches: libraries missing from the pkg, or beside the wrong directory, or unreadable.
    let d = scratch("pkg-libs-build");
    let mut r = request(&d);
    r.sources.libs = Some(lib_dir(&d));
    let fake = FakePkgbuild::default();
    build(&fake, &r).expect("build");
    let tree = &fake.trees.borrow()[0];
    let lib_entries: Vec<&String> = tree.iter().filter(|p| p.contains("bin/lib")).collect();
    assert_eq!(
        lib_entries,
        [
            "usr/local/bin/lib/",
            "usr/local/bin/lib/libA.dylib",
            "usr/local/bin/lib/libB.dylib"
        ]
    );
    assert_eq!(tree.len(), 18 + 3);
    let root = r.stage.join("root");
    assert_eq!(mode_of(&root.join("usr/local/bin/lib")), 0o755);
    assert_eq!(mode_of(&root.join("usr/local/bin/lib/libA.dylib")), 0o755);
    assert_eq!(
        std::fs::read(root.join("usr/local/bin/lib/libB.dylib")).expect("a dylib"),
        b"b"
    );
}

/// The entries of the good payload and the two dylibs beside the binary, in mode `mode`.
fn entries_with_libs(mode: u32) -> Vec<Vec<u8>> {
    let mut list = good_entries(BINARY);
    list.push(dir_entry("./usr/local/bin/lib"));
    list.push(odc_entry(
        "./usr/local/bin/lib/libA.dylib",
        0o100_000 | mode,
        0,
        0,
        b"a",
    ));
    list.push(odc_entry(
        "./usr/local/bin/lib/libB.dylib",
        0o100_000 | mode,
        0,
        0,
        b"b",
    ));
    list
}

fn refused(expanded: &Expanded, sources: &Sources) -> Vec<String> {
    match check(&expanded.product(), &version(), sources) {
        Err(Error::Refused(lines)) => lines,
        other => panic!("not refused: {other:?}"),
    }
}

#[test]
fn the_check_reads_the_libs_back_by_path_mode_and_bytes() {
    // Proves: a payload with each dylib beside the binary at 0755 passes with `libs`; a mode of
    // 0644, a missing dylib, other bytes, an unlisted dylib and a payload with dylibs checked
    // without `libs` are each named.
    // Catches: a pkg of a Mojo program that lacks, adds or changes a library passing its check.
    let ok = Expanded::new("pkg-libs-check", &entries_with_libs(0o755));
    let sources = Sources {
        libs: Some(lib_dir(&ok.dir)),
        ..ok.sources()
    };
    assert!(check(&ok.product(), &version(), &sources).is_ok());
    let said = "is in the payload, which holds only the binary, the plist, the newsyslog file, \
                the log directory, gh, the trusted root and their directories, each once";
    assert_eq!(
        refused(&ok, &ok.sources()),
        [
            format!("/usr/local/bin/lib (\"./usr/local/bin/lib\") {said}"),
            format!("/usr/local/bin/lib/libA.dylib (\"./usr/local/bin/lib/libA.dylib\") {said}"),
            format!("/usr/local/bin/lib/libB.dylib (\"./usr/local/bin/lib/libB.dylib\") {said}"),
        ]
    );

    let plain = Expanded::new("pkg-libs-check-mode", &entries_with_libs(0o644));
    let sources = Sources {
        libs: Some(lib_dir(&plain.dir)),
        ..plain.sources()
    };
    assert_eq!(
        refused(&plain, &sources),
        [
            "/usr/local/bin/lib/libA.dylib: mode 644, not 755",
            "/usr/local/bin/lib/libB.dylib: mode 644, not 755",
        ]
    );

    let mut short = entries_with_libs(0o755);
    short.pop();
    let missing = Expanded::new("pkg-libs-check-missing", &short);
    let sources = Sources {
        libs: Some(lib_dir(&missing.dir)),
        ..missing.sources()
    };
    assert_eq!(
        refused(&missing, &sources),
        ["missing /usr/local/bin/lib/libB.dylib in the payload"]
    );

    let mut other = entries_with_libs(0o755);
    *other.last_mut().expect("an entry") =
        odc_entry("./usr/local/bin/lib/libB.dylib", 0o100_755, 0, 0, b"other");
    let changed = Expanded::new("pkg-libs-check-bytes", &other);
    let sources = Sources {
        libs: Some(lib_dir(&changed.dir)),
        ..changed.sources()
    };
    let lib = sources.libs.clone().expect("libs");
    assert_eq!(
        refused(&changed, &sources),
        [format!(
            "/usr/local/bin/lib/libB.dylib: not the bytes of {}",
            lib.join("libB.dylib").display()
        )]
    );
}
