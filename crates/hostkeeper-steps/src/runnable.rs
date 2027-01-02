//! A version of the binary directory that is a runnable directory
//! (docs/design/mojo-hostkeeper.md, step H33).
//!
//! A program built as a runnable directory (the program, and `lib/` beside it holding the shared
//! libraries it loads through its one run path, `@loader_path/lib` on macOS and `$ORIGIN/lib` on
//! Linux) cannot run from a copy of its file alone. So the binary directory ([`Layout::new`])
//! holds a version either as one executable file, as every release before this one staged it, or
//! as a directory:
//!
//! ```text
//! <dir>/versions/<version>                 one executable (a program of one file)
//! <dir>/versions/<version>/                a runnable directory, mode 0755, holding only:
//! <dir>/versions/<version>/hostkeeper      the program (PROGRAM), mode 0755
//! <dir>/versions/<version>/lib/<name>      its libraries (LIBS), regular files, mode 0755
//! ```
//!
//! The links `current`, `previous` and `next` name `versions/<version>` either way, and a switch
//! between the two kinds is a switch like any other. What runs of a version is its program
//! ([`Layout::program_path`]): the file itself, or `versions/<version>/hostkeeper`. The daemon
//! runs it by that path, never through a link, so the loader finds `lib/` beside the file it
//! maps whatever it makes of a link.
//!
//! A release holds a runnable directory when its tree has `lib/` beside the binary
//! ([`Staged::check_libs`](crate::Staged::check_libs)); the follow-on of the updater's own update
//! then stages it with [`Layout::stage_runnable`], and stages a file with [`Layout::stage`]
//! otherwise. A release before this one knows only files: it refuses a directory version as not
//! an executable file, and never stages one, so a release whose program is a runnable directory
//! declares this one as its floor.

use std::collections::BTreeSet;
use std::fs::{self, File, OpenOptions, Permissions};
use std::io;
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};

use crate::selfupdate::{Layout, remove_tree};

/// The program's name in a runnable directory version.
pub const PROGRAM: &str = "hostkeeper";
/// The directory of a runnable directory that holds the program's libraries.
pub const LIBS: &str = "lib";

/// The mode of the program, of each library and of the directories of a runnable directory.
const MODE: u32 = 0o755;

impl Layout {
    /// Puts the runnable directory of `program` and its libraries `libs` beside the others as
    /// version `version`, durably: `versions/<version>/hostkeeper` and
    /// `versions/<version>/lib/<name>` for each library under its own file name, every file and
    /// directory mode 0755. Changes no link. For the binary directory only
    /// ([`io::ErrorKind::InvalidInput`] otherwise).
    ///
    /// The refusals of [`Layout::stage`] hold: the version `current` or `previous` points at is
    /// refused ([`io::ErrorKind::AlreadyExists`]) and left as it is. The directory is made under
    /// a name no version can have (`.<version>.stage`), afresh, and renamed in; whatever was at
    /// `versions/<version>` before (a file or a directory staged before and never switched to)
    /// is removed first. No library (`libs` empty), or two of one name, or a name that is not a
    /// plain file name, is [`io::ErrorKind::InvalidInput`], before anything is written: a
    /// program alone is staged as a file.
    pub fn stage_runnable(
        &self,
        version: &str,
        program: &Path,
        libs: &[PathBuf],
    ) -> io::Result<()> {
        self.expect_binary()?;
        self.check_stageable(version)?;
        let names = lib_names(libs)?;
        let versions = self.dir().join("versions");
        fs::create_dir_all(&versions)?;
        let tmp = versions.join(format!(".{version}.stage"));
        remove_tree(&tmp)?;
        make_dir(&tmp)?;
        copy_new(program, &tmp.join(PROGRAM))?;
        let lib = tmp.join(LIBS);
        make_dir(&lib)?;
        for (from, name) in libs.iter().zip(&names) {
            copy_new(from, &lib.join(name))?;
        }
        File::open(&lib)?.sync_all()?;
        File::open(&tmp)?.sync_all()?;
        self.rename_in(version, &tmp)
    }

    /// Renames the staged `tmp` in as `versions/<version>`, removing first what is there when
    /// either is a directory (a rename replaces a file by a file only), then syncs `versions/`.
    pub(crate) fn rename_in(&self, version: &str, tmp: &Path) -> io::Result<()> {
        let at = self.version_path(version);
        let is_dir = |path: &Path| fs::symlink_metadata(path).is_ok_and(|meta| meta.is_dir());
        if is_dir(tmp) | is_dir(&at) {
            remove_tree(&at)?;
        }
        fs::rename(tmp, &at)?;
        File::open(self.dir().join("versions"))?.sync_all()
    }

    /// What runs of version `version` of the binary directory: `versions/<version>` when it is a
    /// file, `versions/<version>/hostkeeper` when it is a directory. Read without following a
    /// link; whether the program starts is [`Layout::check_binary`]'s. An error when nothing is
    /// there ([`io::ErrorKind::NotFound`]) or it cannot be read.
    pub fn program_path(&self, version: &str) -> io::Result<PathBuf> {
        let at = self.version_path(version);
        match fs::symlink_metadata(&at)?.is_dir() {
            true => Ok(at.join(PROGRAM)),
            false => Ok(at),
        }
    }

    /// Whether version `version` of the binary directory holds exactly `program` and `libs`: a
    /// file with the bytes of `program` when `libs` is empty, and a runnable directory whose
    /// program has the bytes of `program` and whose `lib/` holds the libraries of `libs`, by name
    /// and bytes, and no other, when it is not. An I/O error as it came.
    pub fn holds(&self, version: &str, program: &Path, libs: &[PathBuf]) -> io::Result<bool> {
        let at = self.version_path(version);
        let is_dir = fs::symlink_metadata(&at)?.is_dir();
        if is_dir != !libs.is_empty() {
            return Ok(false);
        }
        if fs::read(self.program_path(version)?)? != fs::read(program)? {
            return Ok(false);
        }
        if !is_dir {
            return Ok(true);
        }
        let Ok(names) = lib_names(libs) else {
            return Ok(false);
        };
        let lib = at.join(LIBS);
        let mut there = BTreeSet::new();
        for entry in fs::read_dir(&lib)? {
            there.insert(entry?.file_name().to_string_lossy().into_owned());
        }
        if there != names.iter().cloned().collect() {
            return Ok(false);
        }
        for (from, name) in libs.iter().zip(&names) {
            if fs::read(lib.join(name))? != fs::read(from)? {
                return Ok(false);
            }
        }
        Ok(true)
    }
}

/// A runnable directory version `dir` (`versions/<version>`) starts: it holds the program, an
/// executable regular file, and `lib/`, a real directory of regular files, and nothing else.
/// [`io::ErrorKind::InvalidData`] otherwise; an I/O error as it came.
pub(crate) fn check_runnable(dir: &Path, version: &str) -> io::Result<()> {
    let bad = || {
        io::Error::new(
            io::ErrorKind::InvalidData,
            format!(
                "versions/{version} is a directory but not a runnable directory: it holds the \
                 executable file {PROGRAM} and the directory {LIBS}/ of regular files, and nothing else"
            ),
        )
    };
    let mut names = BTreeSet::new();
    for entry in fs::read_dir(dir)? {
        names.insert(entry?.file_name());
    }
    if names != BTreeSet::from([PROGRAM.into(), LIBS.into()]) {
        return Err(bad());
    }
    let program = fs::symlink_metadata(dir.join(PROGRAM))?;
    let lib = fs::symlink_metadata(dir.join(LIBS))?;
    if !program.is_file() || program.permissions().mode() & 0o111 == 0 || !lib.is_dir() {
        return Err(bad());
    }
    for entry in fs::read_dir(dir.join(LIBS))? {
        if !entry?.file_type()?.is_file() {
            return Err(bad());
        }
    }
    Ok(())
}

/// The file names of `libs`, in their order: at least one, each a plain file name, none twice.
fn lib_names(libs: &[PathBuf]) -> io::Result<Vec<String>> {
    let invalid = |why: &str| io::Error::new(io::ErrorKind::InvalidInput, why.to_owned());
    if libs.is_empty() {
        return Err(invalid("a runnable directory holds at least one library"));
    }
    let mut names = Vec::new();
    for lib in libs {
        let name = lib
            .file_name()
            .and_then(|name| name.to_str())
            .filter(|name| !name.starts_with('.'))
            .ok_or_else(|| invalid("a library is named by a plain file name"))?;
        if names.iter().any(|n| n == name) {
            return Err(invalid(
                "two libraries of a runnable directory have one name",
            ));
        }
        names.push(name.to_owned());
    }
    Ok(names)
}

/// Makes the directory `path`, mode 0755.
fn make_dir(path: &Path) -> io::Result<()> {
    fs::create_dir(path)?;
    fs::set_permissions(path, Permissions::from_mode(MODE))
}

/// Copies `from` to the new file `to`, mode 0755, synced.
fn copy_new(from: &Path, to: &Path) -> io::Result<()> {
    let mut out = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(MODE)
        .open(to)?;
    io::copy(&mut File::open(from)?, &mut out)?;
    out.set_permissions(Permissions::from_mode(MODE))?;
    out.sync_all()
}
