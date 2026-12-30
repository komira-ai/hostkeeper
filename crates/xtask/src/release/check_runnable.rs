//! `release check-runnable <dir> --program <name>`: refuses a Mojo program's runnable directory
//! unless the program, signed ad hoc, still runs with nothing in its environment.
//!
//! komira builds a Mojo program for macOS arm64 as a directory: the program `<dir>/<name>`, which
//! names its runtime libraries `@rpath/...` and carries the one run path `@loader_path/lib`, and
//! `<dir>/lib/`, which holds those libraries (dylibs). This is the test of that layout on a Mac
//! (release.yml's `macos-test`), where no Developer ID is held. Entitlements are never added, and
//! the hardened runtime is not asked for here: the release's own signing run proves the
//! hardened-runtime signature (artifacts.yml's `sign-code`). The verb does exactly this, and
//! nothing else, naming each refusal with the tool's or the program's own words:
//!
//! 1. the program is one of the [`MacProgram`] table (any other name is refused before anything
//!    runs); `<dir>/lib/` is a directory holding at least one file, and every file of it, and the
//!    program, is a Mach-O file (a thin or a universal one, by its magic number), each other
//!    entry named;
//! 2. each file of `lib/` in the order of its name and then the program is signed in place with
//!    `codesign --force --sign -` (ad hoc, no `--options runtime`); a refusal of `codesign` is the
//!    error, with its own text;
//! 3. each of them passes `codesign --verify --strict --verbose=2`, each failure named by path;
//! 4. `<dir>/<name> --version` is run with an empty environment, in `<dir>`, and must exit 0. A
//!    program that exits otherwise is refused with its exact stderr (a dyld refusal is printed
//!    there).

use std::path::{Path, PathBuf};

use super::Error;
use super::mac_programs::MacProgram;
use super::ports::{CodeSign, RunVersion};

/// Checks the runnable directory `dir` of the program `program`, as the module says.
pub(crate) fn check(
    tools: &dyn CodeSign,
    run: &dyn RunVersion,
    dir: &Path,
    program: &str,
) -> Result<Vec<String>, Error> {
    let Some(entry) = MacProgram::named(program) else {
        return Err(Error::Failed(format!(
            "--program {program:?} is not a program of the release's table"
        )));
    };
    let libs = machos(dir, entry.name)?;
    let exe = dir.join(entry.name);
    let files: Vec<&PathBuf> = libs.iter().chain([&exe]).collect();
    for file in &files {
        let signed = tools.sign_adhoc(file)?;
        if !signed.success {
            return Err(Error::Failed(format!(
                "{}: codesign --sign - fails: {}",
                file.display(),
                signed.text.trim()
            )));
        }
    }
    let mut problems = Vec::new();
    for file in &files {
        let verified = tools.verify(file)?;
        if !verified.success {
            problems.push(format!(
                "{}: codesign --verify fails: {}",
                file.display(),
                verified.text.trim()
            ));
        }
    }
    if !problems.is_empty() {
        return Err(Error::Refused(problems));
    }
    let said = run.version_sealed(&exe)?;
    if !said.success {
        return Err(Error::Failed(format!(
            "{} --version fails: {}",
            exe.display(),
            said.stderr.trim()
        )));
    }
    let mut lines: Vec<String> = libs
        .iter()
        .map(|lib| format!("{}: signed ad hoc and verified", lib.display()))
        .collect();
    lines.push(format!(
        "{}: signed ad hoc and verified, and runs with an empty environment: {}",
        exe.display(),
        said.stdout.trim()
    ));
    Ok(lines)
}

/// The Mach-O files of `<dir>/lib/` in the order of their names, once `<dir>/<name>` and each of
/// them is a Mach-O file; an error naming every one that is not (and `lib/` itself when it is not
/// a directory or holds nothing).
fn machos(dir: &Path, name: &str) -> Result<Vec<PathBuf>, Error> {
    let lib = dir.join("lib");
    let mut problems = Vec::new();
    let mut libs = Vec::new();
    match std::fs::read_dir(&lib) {
        Err(e) => problems.push(format!(
            "{}: cannot be read as a directory: {e}",
            lib.display()
        )),
        Ok(entries) => {
            for entry in entries {
                libs.push(entry.map_err(Error::io(lib.display()))?.path());
            }
            libs.sort();
            if libs.is_empty() {
                problems.push(format!("{}: holds no file", lib.display()));
            }
        }
    }
    for file in libs.iter().chain([&dir.join(name)]) {
        if !is_macho(file) {
            problems.push(format!("{}: is not a Mach-O file", file.display()));
        }
    }
    if problems.is_empty() {
        Ok(libs)
    } else {
        Err(Error::Refused(problems))
    }
}

/// Whether `path` is a regular file that starts with a Mach-O magic number (thin, either byte
/// order, 32 or 64 bit, or universal).
fn is_macho(path: &Path) -> bool {
    const MAGICS: [[u8; 4]; 6] = [
        [0xfe, 0xed, 0xfa, 0xce],
        [0xfe, 0xed, 0xfa, 0xcf],
        [0xce, 0xfa, 0xed, 0xfe],
        [0xcf, 0xfa, 0xed, 0xfe],
        [0xca, 0xfe, 0xba, 0xbe],
        [0xca, 0xfe, 0xba, 0xbf],
    ];
    let mut magic = [0_u8; 4];
    std::fs::File::open(path)
        .and_then(|mut f| std::io::Read::read_exact(&mut f, &mut magic))
        .is_ok()
        && path.is_file()
        && MAGICS.contains(&magic)
}

#[cfg(test)]
mod tests;
