//! The `lib/` of a Mojo program's runnable directory, laid out in an installer pkg.
//!
//! komira builds a Mojo program for macOS arm64 as a runnable directory: the program names its
//! runtime libraries `@rpath/...` and carries the one run path `@loader_path/lib`, so its
//! libraries must lie in `lib/` beside it at run time. A pkg that installs such a program
//! installs each file of that `lib/` at `<the program's directory>/lib/<name>`, mode 0755 and
//! owned by root and wheel as every entry of the pkg is (the program, which the dynamic loader
//! maps and `codesign` seals, is 0755 too), and the directory `lib` with the program's other
//! directories (0755).
//!
//! `macos-pkg` (hostkeeper's pkg, and hello's with `--service hello`), `macos-bootstrap-pkg` and
//! their checks take the runnable directory's `lib/` as `--libs <dir>`; without it the pkg holds
//! the program alone, as the Rust programs' pkgs do.
//! No workflow passes `--libs` yet: the published pkgs keep the Rust programs until the Mojo
//! programs replace them (step H30 of docs/design/mojo-hostkeeper.md).

use std::path::Path;

use crate::release::Error;

/// The mode of each library: the dynamic loader maps it, `codesign` seals it, nobody writes it.
pub(crate) const LIB_MODE: u32 = 0o755;

/// The directory beside the program that holds the libraries.
const LIB_DIR: &str = "lib";

/// One file of a runnable directory's `lib/`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Lib {
    pub(crate) name: String,
    pub(crate) bytes: Vec<u8>,
}

/// The files of the directory `dir` (the `lib/` of a runnable directory), sorted by name; an
/// error naming a directory that cannot be read or holds no file, and any entry that is not a
/// regular file.
pub(crate) fn read(dir: &Path) -> Result<Vec<Lib>, Error> {
    let what = format!("read {}", dir.display());
    let mut entries = std::fs::read_dir(dir)
        .and_then(|read| read.collect::<Result<Vec<_>, _>>())
        .map_err(Error::io(&what))?;
    entries.sort_by_key(std::fs::DirEntry::file_name);
    if entries.is_empty() {
        return Err(Error::Failed(format!("{}: holds no file", dir.display())));
    }
    let mut libs = Vec::new();
    for entry in entries {
        let path = entry.path();
        let regular = entry.file_type().map_err(Error::io(&what))?.is_file();
        if !regular {
            return Err(Error::Failed(format!(
                "{}: is not a regular file: the lib/ of a runnable directory holds files only",
                path.display()
            )));
        }
        libs.push(Lib {
            name: entry.file_name().to_string_lossy().into_owned(),
            bytes: std::fs::read(&path).map_err(Error::io(format!("read {}", path.display())))?,
        });
    }
    Ok(libs)
}

/// The payload path of the library `name` of the program at the payload path `program`:
/// `<the program's directory>/lib/<name>`.
pub(crate) fn path_beside(program: &str, name: &str) -> String {
    let dir = program.rsplit_once('/').map_or("", |(dir, _)| dir);
    format!("{dir}/{LIB_DIR}/{name}")
}

#[cfg(test)]
mod tests;
