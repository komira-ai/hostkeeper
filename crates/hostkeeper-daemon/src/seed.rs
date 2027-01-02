//! The first binary of the binary directory of hostkeeper's own update (design section 6.6),
//! which the unit starts through `current` (`<state-dir>/hostkeeper/bin/current`,
//! [`binary_dir`]): a host that has never updated hostkeeper has no `current` yet, and its first
//! start needs one. The packaged start of `hostkeeper daemon` seeds it with the binary the
//! package installed before it execs `current` ([`crate::packaged`]).
//!
//! When `current` starts a binary (an executable file, or a runnable directory whose program is
//! one: [`hostkeeper_steps::runnable`]), the seed writes nothing and takes no lock:
//! after the first start, and after every self-update, `current` is the update's, and the seed
//! never moves it. Otherwise, under the state directory's lock (a running daemon holds it, and
//! the seed then writes nothing and fails with [`crate::start::EXIT_LOCKED`]):
//!
//! 1. the state directory of the service `hostkeeper` and the binary directory are made, mode
//!    0700 ([`Layout`]'s rule: root's and closed to group and others);
//! 2. a `current` that is there and starts nothing (a link to a version that is gone, or to what
//!    is not an executable file) is removed;
//! 3. `binary` is staged as the version of this binary, `versions/<version>`, unless a binary
//!    that starts is there already: as a file ([`Layout::stage`]), or, when the image has a
//!    directory `lib/` beside it (a program built as a runnable directory, which loads its
//!    libraries from there: docs/design/mojo-hostkeeper.md, step H33), as a runnable directory
//!    of the image and the files of that `lib/` ([`Layout::stage_runnable`]);
//! 4. `current` is pointed at it ([`Layout::switch`]).
//!
//! Each step can run again, so a seed a crash cut short is finished by the next start. It is an
//! error, with the status [`SeedError::exit_code`] gives ([`EXIT_FAILED`] unless the lock is
//! held), when it could not make `current` start a binary (the binary cannot be read, which is checked before anything is
//! changed; the version is the one `previous` names but its file is gone).

use std::fs;
use std::io;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};

use hostkeeper_steps::Layout;
use hostkeeper_steps::runnable::{LIBS, PROGRAM};

use crate::files;
use crate::selfupdate::binary_dir;
use crate::start::{EXIT_FAILED, StartError, lock_state_dir};
use crate::verbs::force::SELF_SERVICE;

/// What the seed did.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Seeded {
    /// `current` started an executable file already: nothing was written.
    InPlace,
    /// The binary was put in as the version of this binary, and `current` points at it.
    Seeded,
}

/// Why the seed could not give `current` a binary to start.
#[derive(Debug, thiserror::Error)]
pub enum SeedError {
    /// The state directory's lock is held by a daemon, or cannot be taken.
    #[error(transparent)]
    Lock(#[from] StartError),
    /// A directory or the binary could not be read or written.
    #[error("{}: {source}", path.display())]
    Io {
        path: PathBuf,
        #[source]
        source: io::Error,
    },
}

impl SeedError {
    /// The exit status of the start for this error.
    pub fn exit_code(&self) -> u8 {
        match self {
            SeedError::Lock(error) => error.exit_code(),
            SeedError::Io { .. } => EXIT_FAILED,
        }
    }
}

/// Whether `path`, followed through its links, starts a binary: it is a file with an execute
/// bit, or a directory whose program ([`PROGRAM`]) is one.
fn starts(path: &Path) -> bool {
    let file = |path: &Path| {
        fs::metadata(path)
            .is_ok_and(|meta| meta.is_file() & (meta.permissions().mode() & 0o111 != 0))
    };
    file(path) | file(&path.join(PROGRAM))
}

/// The libraries of the image `binary` when it is a runnable directory: the entries of `lib/`
/// beside it, in name order; none when it has no `lib/` (a program of one file). An entry that is
/// not a regular file is [`io::ErrorKind::InvalidData`].
fn image_libs(binary: &Path) -> io::Result<Vec<PathBuf>> {
    let lib = binary.with_file_name(LIBS);
    if !fs::metadata(&lib).is_ok_and(|meta| meta.is_dir()) {
        return Ok(Vec::new());
    }
    let mut libs = Vec::new();
    for entry in fs::read_dir(&lib)? {
        let path = entry?.path();
        if !fs::metadata(&path)?.is_file() {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "the lib/ beside the image holds what is not a file",
            ));
        }
        libs.push(path);
    }
    libs.sort();
    Ok(libs)
}

/// Seeds the binary directory under `state_dir` with `binary` as version `version` (the module's
/// steps), when its `current` starts nothing.
pub fn seed(state_dir: &Path, binary: &Path, version: &str) -> Result<Seeded, SeedError> {
    let layout = Layout::new(&binary_dir(state_dir));
    if starts(&layout.current_path()) {
        return Ok(Seeded::InPlace);
    }
    let _lock = lock_state_dir(state_dir)?;
    let at = |path: &Path| {
        let path = path.to_path_buf();
        move |source| SeedError::Io { path, source }
    };
    // The binary is read before anything is changed, so that one that is not there is named.
    fs::File::open(binary).map_err(at(binary))?;
    let service = state_dir.join(SELF_SERVICE);
    files::make_private(&service).map_err(at(&service))?;
    files::make_private(layout.dir()).map_err(at(layout.dir()))?;
    let current = layout.current_path();
    if fs::symlink_metadata(&current).is_ok() {
        fs::remove_file(&current).map_err(at(&current))?;
    }
    let staged = layout.version_path(version);
    if !starts(&staged) {
        let libs = image_libs(binary).map_err(at(&binary.with_file_name(LIBS)))?;
        match libs.is_empty() {
            true => layout.stage(version, binary),
            false => layout.stage_runnable(version, binary, &libs),
        }
        .map_err(at(&staged))?;
    }
    layout.switch(version).map_err(at(&current))?;
    Ok(Seeded::Seeded)
}
