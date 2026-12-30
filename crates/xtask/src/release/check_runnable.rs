//! `release check-runnable <dir> --program <name> --signature adhoc|developer-id`: refuses a Mojo
//! program's runnable directory unless the program, signed as the release signs it, still runs.
//!
//! komira builds a Mojo program for macOS arm64 as a directory: the program `<dir>/<name>`, which
//! names its runtime libraries `@rpath/...` and carries the one run path `@loader_path/lib`, and
//! `<dir>/lib/`, which holds those libraries (dylibs). The release signs every Mach-O of it
//! (`artifacts.yml`, job `sign-code`); the hardened runtime then loads only libraries of the
//! program's own team (library validation), so a dylib signed by another team, or ad hoc beside a
//! Developer ID program, makes the program refuse to start. This verb reads that, and runs the
//! program, so the refusal is seen where it would happen, with the tool's or the program's own
//! words:
//!
//! 1. the program is one of the [`MacProgram`] table (any other name is refused before anything
//!    runs); `<dir>/lib/` is a directory holding at least one file, and every file of it, and the
//!    program, is a Mach-O file (a thin or a universal one, by its magic number), each other
//!    entry named;
//! 2. for `adhoc` only, each file of `lib/` in the order of its name and then the program is
//!    signed in place with `codesign --force --sign - --options runtime` (a CI machine without
//!    the release's identity, `release.yml`'s `macos-test`); a refusal of `codesign` is the error,
//!    with its own text;
//! 3. each file of `lib/` passes `codesign --verify --strict --verbose=2` and shows the `runtime`
//!    flag in its `CodeDirectory` flags; with `developer-id`, it also is not ad hoc and its
//!    `TeamIdentifier=` is [`TEAM_ID`]. The program passes the same for `adhoc`; with
//!    `developer-id` it passes everything `check-code-signature` holds it to
//!    ([`code_signature::check`]);
//! 4. `<dir>/<name> --version` is run with an empty environment, in `<dir>`, and must exit 0 and
//!    print a text that names the program. A program that exits otherwise is refused with its
//!    exact stderr (a dyld library-validation refusal is printed there).
//!
//! Every problem of steps 1 and 3 is named, one line each, prefixed by the file's path.

use std::path::{Path, PathBuf};

use super::Error;
use super::code_signature::{self, has_runtime, values};
use super::mac_programs::{MacProgram, TEAM_ID};
use super::ports::{CodeSign, RunVersion};

/// Which signature the files carry (or are given): the release's or an ad hoc one.
#[derive(Clone, Copy, Debug, PartialEq, Eq, clap::ValueEnum)]
pub(crate) enum Signature {
    /// Sign every Mach-O ad hoc with the hardened runtime first, then check.
    Adhoc,
    /// Check what the signing run made: the Developer ID signature of the release's team.
    DeveloperId,
}

/// Checks the runnable directory `dir` of the program `program`, as the module says.
pub(crate) fn check(
    tools: &dyn CodeSign,
    run: &dyn RunVersion,
    dir: &Path,
    program: &str,
    signature: Signature,
) -> Result<Vec<String>, Error> {
    let Some(entry) = MacProgram::named(program) else {
        return Err(Error::Failed(format!(
            "--program {program:?} is not a program of the release's table"
        )));
    };
    let libs = machos(dir, entry.name)?;
    let exe = dir.join(entry.name);
    if signature == Signature::Adhoc {
        for file in libs.iter().chain([&exe]) {
            let signed = tools.sign_adhoc(file)?;
            if !signed.success {
                return Err(Error::Failed(format!(
                    "{}: codesign --sign - fails: {}",
                    file.display(),
                    signed.text.trim()
                )));
            }
        }
    }
    let mut problems = Vec::new();
    for lib in &libs {
        problems.extend(file_problems(
            tools,
            lib,
            signature == Signature::DeveloperId,
        )?);
    }
    match signature {
        Signature::Adhoc => problems.extend(file_problems(tools, &exe, false)?),
        Signature::DeveloperId => match code_signature::check(tools, &exe, entry.name) {
            Ok(_) => {}
            Err(Error::Refused(lines)) => problems.extend(lines),
            Err(other) => return Err(other),
        },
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
    if !said.stdout.contains(entry.name) {
        return Err(Error::Failed(format!(
            "{} --version printed {:?}, which does not name {:?}",
            exe.display(),
            said.stdout,
            entry.name
        )));
    }
    let how = match signature {
        Signature::Adhoc => "signed ad hoc",
        Signature::DeveloperId => "signed by the release",
    };
    let mut lines: Vec<String> = libs
        .iter()
        .map(|lib| format!("{}: {how}, with the hardened runtime", lib.display()))
        .collect();
    lines.push(format!(
        "{}: {how}, with the hardened runtime, and runs: {}",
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

/// One line per way `file` fails to be a library (or, with `team` false, a program) signed with
/// the hardened runtime: `codesign --verify --strict` fails, the runtime flag is not on, and, with
/// `team`, an ad hoc signature or another team than [`TEAM_ID`].
fn file_problems(tools: &dyn CodeSign, file: &Path, team: bool) -> Result<Vec<String>, Error> {
    let mut problems = Vec::new();
    let verified = tools.verify(file)?;
    if !verified.success {
        problems.push(format!("codesign --verify fails: {}", verified.text.trim()));
    }
    let displayed = tools.display(file)?;
    if displayed.success {
        if !has_runtime(&displayed.text) {
            problems.push(
                "the hardened runtime is not on (no runtime flag in the CodeDirectory flags)"
                    .to_owned(),
            );
        }
        if team {
            if values(&displayed.text, "Signature=") == ["adhoc"] {
                problems.push("the signature is ad hoc, not a Developer ID signature".to_owned());
            }
            let teams = values(&displayed.text, "TeamIdentifier=");
            if teams != [TEAM_ID] {
                problems.push(format!("the team is {teams:?}, not {TEAM_ID:?}"));
            }
        }
    } else {
        problems.push(format!(
            "codesign --display fails: {}",
            displayed.text.trim()
        ));
    }
    Ok(problems
        .into_iter()
        .map(|p| format!("{}: {p}", file.display()))
        .collect())
}

#[cfg(test)]
mod tests;
