//! `pack-deb`: a Debian package of the files and directories a build hands it, for the guest of a
//! black-box test, which buildrules' `blackbox_test` unpacks over the guest's root (its
//! `packages`, a target whose output is a `.deb`). The package of the VM test of hello under the
//! real daemon (`examples/hello/mojo/BUCK`, `hello_vm_payload`) is one: the daemon, the test
//! binary that drives it and the Mojo test build of hello with its libraries.
//!
//! `--file <dest>=<src>` puts the file `src` at the absolute path `dest`; `--tree <dest>=<dir>`
//! puts every file below the directory `dir` at its path below `dest`, links followed (a link is
//! packed as the file it leads to). A file's mode is 0755 when its source has any execute bit, else
//! 0644. The package is written by the release's own writer (`release::native::deb`): every entry
//! owned by root, dated 0, the directories above the files listed first; the result is the same
//! bytes for the same inputs. Refused, naming the argument: a spec with no `=`, a `dest` that is
//! not absolute or holds an empty, `.` or `..` part (so `/` alone and a trailing `/` too), a `dest`
//! given twice (by a file and a tree too), a `dest` that is a file where another `dest` needs a
//! directory, a source that cannot be read, a tree that holds no file, a link in a tree that leads
//! back to a directory above it (which would be walked for ever), an empty package name or version,
//! and an architecture other than `amd64` and `arm64`.

use std::collections::BTreeMap;
use std::fs;
use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::path::{Path, PathBuf};

use crate::release::native::deb;
use crate::release::native::hello::File;

/// The description of every package this verb writes.
const DESCRIPTION: &str = "files of a black-box test\n Programs and files a black-box test puts in its guest, packed by cargo xtask pack-deb.";

/// The mode of a packed file whose source has an execute bit.
const EXEC_MODE: u32 = 0o755;
/// The mode of every other packed file.
const FILE_MODE: u32 = 0o644;

/// The flags of `pack-deb`.
#[derive(clap::Args, Debug)]
pub(crate) struct Flags {
    /// The `.deb` to write.
    #[arg(long)]
    pub(crate) out: PathBuf,
    /// The package's name (`Package` of its `control`).
    #[arg(long)]
    pub(crate) package: String,
    /// The package's version (`Version` of its `control`).
    #[arg(long)]
    pub(crate) version: String,
    /// The package's Debian architecture: `amd64` or `arm64`.
    #[arg(long)]
    pub(crate) arch: String,
    /// `<dest>=<src>`: the file `src` at the absolute path `dest` of the package.
    #[arg(long = "file")]
    pub(crate) files: Vec<String>,
    /// `<dest>=<dir>`: every file below the directory `dir` at its path below `dest`.
    #[arg(long = "tree")]
    pub(crate) trees: Vec<String>,
}

/// Why `pack-deb` wrote no package.
#[derive(Debug, PartialEq, Eq, thiserror::Error)]
pub(crate) enum Error {
    /// A flag's value is not what the verb takes.
    #[error("{flag} {value:?}: {why}")]
    Refused {
        flag: &'static str,
        value: String,
        why: &'static str,
    },
    /// A source could not be read, or the package not written.
    #[error("{what}: {why}")]
    Io { what: String, why: String },
    /// The release's writer refused the package.
    #[error(transparent)]
    Deb(#[from] crate::release::Error),
}

fn refused(flag: &'static str, value: &str, why: &'static str) -> Error {
    Error::Refused {
        flag,
        value: value.to_owned(),
        why,
    }
}

fn io(what: impl std::fmt::Display) -> impl FnOnce(std::io::Error) -> Error {
    let what = what.to_string();
    move |e| Error::Io {
        what,
        why: e.to_string(),
    }
}

/// Writes the package `flags` describe; the line it prints says where.
pub(crate) fn run(flags: &Flags) -> Result<Vec<String>, Error> {
    if flags.package.is_empty() {
        return Err(refused("--package", "", "a package needs a name"));
    }
    if flags.version.is_empty() {
        return Err(refused("--version", "", "a package needs a version"));
    }
    if !matches!(flags.arch.as_str(), "amd64" | "arm64") {
        return Err(refused("--arch", &flags.arch, "not amd64 or arm64"));
    }
    let files = files(flags)?;
    let bytes = deb::build(
        &flags.package,
        &flags.version,
        &flags.arch,
        DESCRIPTION,
        &files,
        0,
    )?;
    fs::write(&flags.out, bytes).map_err(io(format!("write {}", flags.out.display())))?;
    Ok(vec![format!(
        "packed {} files into {}",
        files.len(),
        flags.out.display()
    )])
}

/// The files of the package, in path order.
fn files(flags: &Flags) -> Result<Vec<File>, Error> {
    let mut packed: BTreeMap<String, File> = BTreeMap::new();
    let mut put = |flag: &'static str, dest: String, src: &Path| -> Result<(), Error> {
        let file = read(&dest, src)?;
        // One name both a file and a directory would be written as two entries, which dpkg refuses
        // only once it installs the package in the guest.
        let under = format!("{dest}/");
        let file_above = dest
            .match_indices('/')
            .skip(1)
            .any(|(at, _)| packed.contains_key(&dest[..at]));
        let file_below = packed
            .range(under.clone()..)
            .next()
            .is_some_and(|(path, _)| path.starts_with(&under));
        if file_above || file_below {
            return Err(refused(
                flag,
                &dest,
                "this path of the package is both a file and the directory of another",
            ));
        }
        if packed.insert(dest.clone(), file).is_some() {
            return Err(refused(
                flag,
                &dest,
                "this path of the package is given twice",
            ));
        }
        Ok(())
    };
    for spec in &flags.files {
        let (dest, src) = split("--file", spec)?;
        put("--file", dest, &src)?;
    }
    for spec in &flags.trees {
        let (dest, dir) = split("--tree", spec)?;
        let mut found = Vec::new();
        walk(&dir, Path::new(""), &mut Vec::new(), &mut found)?;
        if found.is_empty() {
            return Err(refused("--tree", spec, "the directory holds no file"));
        }
        for rel in found {
            put(
                "--tree",
                format!("{dest}/{}", rel.display()),
                &dir.join(&rel),
            )?;
        }
    }
    Ok(packed.into_values().collect())
}

/// `<dest>=<src>`, the destination held to an absolute path of normal parts.
fn split(flag: &'static str, spec: &str) -> Result<(String, PathBuf), Error> {
    let (dest, src) = spec
        .split_once('=')
        .ok_or_else(|| refused(flag, spec, "expected <dest>=<src>"))?;
    // Each part read from the text itself: `Path::components` drops a `.` part and an empty one.
    let normal = dest
        .strip_prefix('/')
        .is_some_and(|rest| rest.split('/').all(|p| !matches!(p, "" | "." | "..")));
    if !normal {
        return Err(refused(
            flag,
            spec,
            "the destination is an absolute path of a file, with no empty, `.` or `..` part",
        ));
    }
    Ok((dest.to_owned(), PathBuf::from(src)))
}

/// The paths, relative to `root`, of every file below `root.join(rel)`, links followed, sorted.
/// `above` holds the device and inode of each directory from `root` down to `rel`'s parent.
fn walk(
    root: &Path,
    rel: &Path,
    above: &mut Vec<(u64, u64)>,
    found: &mut Vec<PathBuf>,
) -> Result<(), Error> {
    // `root.join("")` would end in `/`, and a refusal would name a path that was never given.
    let dir = if rel.as_os_str().is_empty() {
        root.to_path_buf()
    } else {
        root.join(rel)
    };
    // Links are followed, so a link to a directory above it would walk for ever: the directories
    // from the tree's root down to this one are held by device and inode, and one met again is
    // refused. Two links to one directory elsewhere are no cycle, and each is packed.
    let meta = fs::metadata(&dir).map_err(io(format!("read {}", dir.display())))?;
    let id = (meta.dev(), meta.ino());
    if above.contains(&id) {
        return Err(refused(
            "--tree",
            &dir.display().to_string(),
            "this link leads back to a directory above it",
        ));
    }
    above.push(id);
    let mut names = Vec::new();
    for entry in fs::read_dir(&dir).map_err(io(format!("read {}", dir.display())))? {
        let entry = entry.map_err(io(format!("read {}", dir.display())))?;
        names.push(entry.file_name());
    }
    names.sort();
    for name in names {
        let rel = rel.join(name);
        let path = root.join(&rel);
        let meta = fs::metadata(&path).map_err(io(format!("read {}", path.display())))?;
        if meta.is_dir() {
            walk(root, &rel, above, found)?;
        } else {
            found.push(rel);
        }
    }
    above.pop();
    Ok(())
}

/// The file `src` as the package's `dest`, its mode by its execute bits.
fn read(dest: &str, src: &Path) -> Result<File, Error> {
    let what = || format!("read {}", src.display());
    let meta = fs::metadata(src).map_err(io(what()))?;
    let data = fs::read(src).map_err(io(what()))?;
    let mode = if meta.permissions().mode() & 0o111 != 0 {
        EXEC_MODE
    } else {
        FILE_MODE
    };
    Ok(File {
        path: dest.to_owned(),
        mode,
        data,
    })
}

#[cfg(test)]
mod tests;
