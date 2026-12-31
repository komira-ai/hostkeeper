use std::fs;
use std::io::Read;
use std::os::unix::fs::{PermissionsExt, symlink};
use std::path::{Path, PathBuf};

use super::{Error, Flags, run};
use crate::release::fakes::scratch;

/// What `data.tar.gz` of the `.deb` at `path` holds: each entry's path, mode and bytes, in order.
fn data(path: &Path) -> Vec<(String, u32, Vec<u8>)> {
    let deb = fs::read(path).expect("the deb");
    assert!(deb.starts_with(b"!<arch>\n"));
    let mut at = 8;
    let mut found = None;
    while at < deb.len() {
        let header = &deb[at..at + 60];
        let name = String::from_utf8_lossy(&header[..16]).trim().to_owned();
        let size: usize = String::from_utf8_lossy(&header[48..58])
            .trim()
            .parse()
            .expect("a size");
        let body = &deb[at + 60..at + 60 + size];
        if name == "data.tar.gz" {
            found = Some(body.to_vec());
        }
        at += 60 + size + size % 2;
    }
    let mut tar = Vec::new();
    flate2::read::GzDecoder::new(&found.expect("a data member")[..])
        .read_to_end(&mut tar)
        .expect("gunzip");
    let mut archive = tar::Archive::new(&tar[..]);
    let mut out = Vec::new();
    for entry in archive.entries().expect("entries") {
        let mut entry = entry.expect("an entry");
        let path = entry.path().expect("a path").display().to_string();
        let mode = entry.header().mode().expect("a mode");
        let mut bytes = Vec::new();
        entry.read_to_end(&mut bytes).expect("its bytes");
        out.push((path, mode, bytes));
    }
    out
}

fn put(path: &Path, bytes: &str, mode: u32) {
    fs::create_dir_all(path.parent().expect("a parent")).expect("mkdir");
    fs::write(path, bytes).expect("write");
    fs::set_permissions(path, fs::Permissions::from_mode(mode)).expect("chmod");
}

fn flags(out: PathBuf, files: &[String], trees: &[String]) -> Flags {
    Flags {
        out,
        package: "hello-vm-payload".to_owned(),
        version: "1.0.0".to_owned(),
        arch: "amd64".to_owned(),
        files: files.to_vec(),
        trees: trees.to_vec(),
    }
}

#[test]
fn files_and_trees_are_packed_at_their_paths_with_modes_by_their_execute_bits() {
    // Catches: a tree whose files lose their place below the destination, a link packed as a link
    // (or skipped) instead of the file it leads to, an executable packed 0644, and directories
    // missing above the files.
    let d = scratch("pack-deb-shape");
    put(&d.join("hostkeeper"), "daemon", 0o755);
    put(&d.join("mojo/hello_e2e"), "hello", 0o700);
    put(&d.join("mojo/lib/libone.so.1"), "one", 0o644);
    symlink("libone.so.1", d.join("mojo/lib/libone.so")).expect("a link");
    let out = d.join("payload.deb");
    let lines = run(&flags(
        out.clone(),
        &[format!(
            "/usr/lib/vm/hostkeeper={}",
            d.join("hostkeeper").display()
        )],
        &[format!("/usr/lib/vm/hello={}", d.join("mojo").display())],
    ))
    .expect("packed");
    assert_eq!(lines, [format!("packed 4 files into {}", out.display())]);
    let got: Vec<(String, u32, String)> = data(&out)
        .into_iter()
        .map(|(p, m, b)| (p, m, String::from_utf8(b).expect("text")))
        .collect();
    let want = [
        ("./", 0o755, ""),
        ("usr/", 0o755, ""),
        ("usr/lib/", 0o755, ""),
        ("usr/lib/vm/", 0o755, ""),
        ("usr/lib/vm/hello/", 0o755, ""),
        ("usr/lib/vm/hello/lib/", 0o755, ""),
        ("usr/lib/vm/hello/hello_e2e", 0o755, "hello"),
        ("usr/lib/vm/hello/lib/libone.so", 0o644, "one"),
        ("usr/lib/vm/hello/lib/libone.so.1", 0o644, "one"),
        ("usr/lib/vm/hostkeeper", 0o755, "daemon"),
    ];
    let want: Vec<(String, u32, String)> = want
        .iter()
        .map(|(p, m, b)| ((*p).to_owned(), *m, (*b).to_owned()))
        .collect();
    assert_eq!(got, want);
}

#[test]
fn the_package_is_the_same_bytes_for_the_same_inputs() {
    // Catches: a time or an order that is not fixed (a directory listing in the order the file
    // system gives), so two builds of one payload differ and the test's inputs never hit the cache.
    let d = scratch("pack-deb-same");
    for name in ["b", "a", "c"] {
        put(&d.join("tree").join(name), name, 0o644);
    }
    let one = d.join("one.deb");
    let two = d.join("two.deb");
    let tree = [format!("/opt/t={}", d.join("tree").display())];
    run(&flags(one.clone(), &[], &tree)).expect("packed");
    run(&flags(two.clone(), &[], &tree)).expect("packed again");
    assert_eq!(fs::read(&one).expect("one"), fs::read(&two).expect("two"));
    let names: Vec<String> = data(&one).into_iter().map(|(p, _, _)| p).collect();
    assert_eq!(
        names,
        ["./", "opt/", "opt/t/", "opt/t/a", "opt/t/b", "opt/t/c"]
    );
}

fn refusal(files: &[String], trees: &[String]) -> String {
    let d = scratch("pack-deb-refused");
    let out = d.join("refused.deb");
    let e = run(&flags(out.clone(), files, trees)).expect_err("refused");
    assert!(!out.exists(), "a refused package is not written");
    e.to_string()
}

#[test]
fn a_destination_that_is_not_an_absolute_file_path_is_refused_by_name() {
    // Catches: a spec without `=`, or a destination the guest's root would not hold where the test
    // looks for it (relative, climbing out with `..`, a `.` or empty part, a directory), packed anyway.
    let why = "the destination is an absolute path of a file, with no empty, `.` or `..` part";
    assert_eq!(
        refusal(&["usr/lib/x=/dev/null".to_owned()], &[]),
        format!("--file \"usr/lib/x=/dev/null\": {why}")
    );
    assert_eq!(
        refusal(&["/usr/../etc/x=/dev/null".to_owned()], &[]),
        format!("--file \"/usr/../etc/x=/dev/null\": {why}")
    );
    assert_eq!(
        refusal(&["/usr/./x=/dev/null".to_owned()], &[]),
        format!("--file \"/usr/./x=/dev/null\": {why}")
    );
    assert_eq!(
        refusal(&["/usr//x=/dev/null".to_owned()], &[]),
        format!("--file \"/usr//x=/dev/null\": {why}")
    );
    assert_eq!(
        refusal(&["/usr/lib/=/dev/null".to_owned()], &[]),
        format!("--file \"/usr/lib/=/dev/null\": {why}")
    );
    assert_eq!(
        refusal(&[], &["/=/dev".to_owned()]),
        format!("--tree \"/=/dev\": {why}")
    );
    assert_eq!(
        refusal(&["/usr/lib/x".to_owned()], &[]),
        "--file \"/usr/lib/x\": expected <dest>=<src>"
    );
}

#[test]
fn a_path_given_twice_or_an_empty_tree_is_refused() {
    // Catches: a second source for one path silently winning, and a tree whose build output is
    // empty (a Mojo program with no libraries where the test needs them) packed as nothing.
    let d = scratch("pack-deb-twice");
    put(&d.join("t/x"), "x", 0o644);
    fs::create_dir_all(d.join("empty/sub")).expect("mkdir");
    let file = format!("/o/x={}", d.join("t/x").display());
    assert_eq!(
        refusal(&[file.clone(), file.clone()], &[]),
        "--file \"/o/x\": this path of the package is given twice"
    );
    assert_eq!(
        refusal(&[file], &[format!("/o={}", d.join("t").display())]),
        "--tree \"/o/x\": this path of the package is given twice"
    );
    let empty = format!("/o={}", d.join("empty").display());
    assert_eq!(
        refusal(&[], std::slice::from_ref(&empty)),
        format!("--tree {empty:?}: the directory holds no file")
    );
}

#[test]
fn a_file_where_another_path_needs_its_directory_is_refused_in_either_order() {
    // Catches: one name packed as a file and as a directory, which dpkg refuses only in the guest,
    // and a check that takes a path that merely begins with another's name for a directory of it.
    let d = scratch("pack-deb-file-dir");
    put(&d.join("t/x"), "x", 0o644);
    let src = d.join("t/x").display().to_string();
    let (file, inner) = (format!("/o={src}"), format!("/o/y={src}"));
    assert_eq!(
        refusal(&[file.clone(), inner.clone()], &[]),
        "--file \"/o/y\": this path of the package is both a file and the directory of another"
    );
    assert_eq!(
        refusal(&[inner, file.clone()], &[]),
        "--file \"/o\": this path of the package is both a file and the directory of another"
    );
    assert_eq!(
        refusal(
            std::slice::from_ref(&file),
            &[format!("/o={}", d.join("t").display())]
        ),
        "--tree \"/o/x\": this path of the package is both a file and the directory of another"
    );
    let out = d.join("ok.deb");
    let near = [
        file,
        format!("/ox={src}"),
        format!("/o-x/y={src}"),
        format!("/p={src}"),
    ];
    run(&flags(out.clone(), &near, &[])).expect("paths that only begin with another's name");
    let files: Vec<String> = data(&out)
        .into_iter()
        .filter(|(_, mode, _)| *mode == 0o644)
        .map(|(path, _, _)| path)
        .collect();
    assert_eq!(files, ["o", "o-x/y", "ox", "p"]);
}

#[test]
fn a_link_back_to_a_directory_above_it_is_refused_and_a_shared_directory_is_packed_twice() {
    // Catches: a tree whose link leads back up (a library directory that links to its parent)
    // walked for ever, and a guard that refuses every directory met twice, so that two ways to one
    // directory, which is no cycle, would be refused too.
    let d = scratch("pack-deb-cycle");
    put(&d.join("t/a/x"), "x", 0o644);
    symlink("..", d.join("t/a/up")).expect("a link");
    assert_eq!(
        refusal(&[], &[format!("/o={}", d.join("t").display())]),
        format!(
            "--tree {:?}: this link leads back to a directory above it",
            d.join("t/a/up").display().to_string()
        )
    );
    put(&d.join("s/shared/y"), "y", 0o644);
    fs::create_dir_all(d.join("s/one")).expect("mkdir");
    symlink("../shared", d.join("s/one/link")).expect("a link");
    let out = d.join("shared.deb");
    run(&flags(
        out.clone(),
        &[],
        &[format!("/o={}", d.join("s").display())],
    ))
    .expect("packed");
    let files: Vec<String> = data(&out)
        .into_iter()
        .filter(|(_, mode, _)| *mode == 0o644)
        .map(|(path, _, _)| path)
        .collect();
    assert_eq!(files, ["o/one/link/y", "o/shared/y"]);
}

#[test]
fn a_source_that_cannot_be_read_is_refused_naming_it() {
    // Catches: a missing build output packed as an empty file, or a directory given as a file.
    let d = scratch("pack-deb-unread");
    let missing = d.join("missing");
    let said = refusal(&[format!("/o/x={}", missing.display())], &[]);
    assert!(
        said.starts_with(&format!("read {}: ", missing.display())),
        "{said}"
    );
    let said = refusal(&[format!("/o/x={}", d.display())], &[]);
    assert!(
        said.starts_with(&format!("read {}: ", d.display())),
        "{said}"
    );
    let said = refusal(&[], &[format!("/o={}", missing.display())]);
    assert!(
        said.starts_with(&format!("read {}: ", missing.display())),
        "{said}"
    );
    fs::create_dir_all(d.join("dangling")).expect("mkdir");
    symlink(d.join("gone"), d.join("dangling/link")).expect("a link");
    let said = refusal(&[], &[format!("/o={}", d.join("dangling").display())]);
    assert!(
        said.starts_with(&format!("read {}: ", d.join("dangling/link").display())),
        "{said}"
    );
}

#[test]
fn a_package_needs_a_name_a_version_and_amd64_or_arm64() {
    // Catches: a control with an empty field, which dpkg-deb refuses only in the guest, and an
    // architecture that is not Debian's word for a farm's machine.
    let d = scratch("pack-deb-control");
    let mut f = flags(d.join("p.deb"), &[], &[]);
    f.package = String::new();
    assert_eq!(
        run(&f).expect_err("no name"),
        Error::Refused {
            flag: "--package",
            value: String::new(),
            why: "a package needs a name"
        }
    );
    let mut f = flags(d.join("p.deb"), &[], &[]);
    f.version = String::new();
    assert_eq!(
        run(&f).expect_err("no version").to_string(),
        "--version \"\": a package needs a version"
    );
    let mut f = flags(d.join("p.deb"), &[], &[]);
    f.arch = "x86_64".to_owned();
    assert_eq!(
        run(&f).expect_err("not Debian's").to_string(),
        "--arch \"x86_64\": not amd64 or arm64"
    );
    let mut f = flags(d.join("p.deb"), &[], &[]);
    f.arch = "arm64".to_owned();
    run(&f).expect("an empty arm64 package is a package");
}

#[test]
fn a_package_that_cannot_be_written_is_refused_naming_the_file() {
    // Catches: a write error swallowed, so the build's output is missing and buck2 reports
    // something else.
    let d = scratch("pack-deb-unwritable");
    let out = d.join("no-such-dir/p.deb");
    let e = run(&flags(out.clone(), &[], &[])).expect_err("unwritable");
    assert!(
        e.to_string()
            .starts_with(&format!("write {}: ", out.display())),
        "{e}"
    );
}
