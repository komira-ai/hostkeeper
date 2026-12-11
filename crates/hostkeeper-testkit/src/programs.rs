//! The programs a gate suite judges, each taken by path.
//!
//! A suite has a table of roles (`coordinator`, `daemon`, ...), each with a default path: the
//! program cargo built for the test (`env!("CARGO_BIN_EXE_<name>")`). A programs file, a TOML
//! table of `role = "path"` at a place the suite names, gives another path for any of its roles:
//! that is how the same suite judges another build of the program, the Rust one or the Mojo one.
//! A relative path in the file is read beside the file. With no file, every role is its default.
//!
//! Whichever path a role takes is checked before the suite starts it: a path where there is no
//! file, a directory, or a file that is not executable is refused, naming the role and the
//! path, as is a file that names a role the suite does not have.

use std::fs;
use std::io;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};

/// Why a suite has no program for a role.
#[derive(Debug, PartialEq, Eq, thiserror::Error)]
pub enum ProgramError {
    /// The programs file is there and cannot be read.
    #[error("cannot read {}: {why}", file.display())]
    Unreadable {
        /// The programs file.
        file: PathBuf,
        /// The system's words.
        why: String,
    },
    /// The programs file is not a TOML table.
    #[error("{} is not a table of programs: {why}", file.display())]
    NotToml {
        /// The programs file.
        file: PathBuf,
        /// The parser's words.
        why: String,
    },
    /// A role's value in the programs file is not a string.
    #[error("{}: `{role}` is not a path (a string)", file.display())]
    NotAPath {
        /// The programs file.
        file: PathBuf,
        /// The role.
        role: String,
    },
    /// The programs file names a role the suite does not have.
    #[error(
        "{} names `{role}`, which is no program under test of this suite (its programs: {roles})",
        file.display()
    )]
    UnknownInFile {
        /// The programs file.
        file: PathBuf,
        /// The role it names.
        role: String,
        /// The suite's roles, comma-separated.
        roles: String,
    },
    /// The suite asked for a role its own table does not have.
    #[error("`{role}` is no program under test of this suite (its programs: {roles})")]
    NotARole {
        /// The role asked for.
        role: String,
        /// The suite's roles, comma-separated.
        roles: String,
    },
    /// There is nothing at the role's path.
    #[error("the program under test `{role}` is not at {}: {why}", path.display())]
    Missing {
        /// The role.
        role: String,
        /// Its path.
        path: PathBuf,
        /// The system's words.
        why: String,
    },
    /// The role's path is not a file (a directory, say).
    #[error("the program under test `{role}` at {} is not a file", path.display())]
    NotAFile {
        /// The role.
        role: String,
        /// Its path.
        path: PathBuf,
    },
    /// The role's file has no execute bit.
    #[error("the program under test `{role}` at {} is not executable", path.display())]
    NotExecutable {
        /// The role.
        role: String,
        /// Its path.
        path: PathBuf,
    },
}

/// The path of the program under test `role`: the path `file` names for it, or its default in
/// `roles` (`(role, default path)` pairs) when there is no `file` or it names none, checked to be
/// an executable file.
///
/// # Errors
/// [`ProgramError`]: `file` is there and cannot be read or is not a table of strings, it names a
/// role `roles` does not have, `role` is not one of `roles`, or the path is no executable file.
pub fn program(file: &Path, roles: &[(&str, &str)], role: &str) -> Result<PathBuf, ProgramError> {
    let names = || {
        roles
            .iter()
            .map(|(name, _)| *name)
            .collect::<Vec<_>>()
            .join(", ")
    };
    let default = roles
        .iter()
        .find(|(name, _)| *name == role)
        .map(|(_, path)| PathBuf::from(path))
        .ok_or_else(|| ProgramError::NotARole {
            role: role.to_owned(),
            roles: names(),
        })?;
    let mut chosen = default;
    if let Some(table) = read(file)? {
        for (name, value) in table {
            if !roles.iter().any(|(known, _)| *known == name) {
                return Err(ProgramError::UnknownInFile {
                    file: file.to_owned(),
                    role: name,
                    roles: names(),
                });
            }
            let Some(path) = value.as_str() else {
                return Err(ProgramError::NotAPath {
                    file: file.to_owned(),
                    role: name,
                });
            };
            if name == role {
                chosen = file.with_file_name(path);
            }
        }
    }
    check(role, chosen)
}

/// The table of `file`, or none when there is no file.
fn read(file: &Path) -> Result<Option<toml::Table>, ProgramError> {
    let text = match fs::read_to_string(file) {
        Ok(text) => text,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(e) => {
            return Err(ProgramError::Unreadable {
                file: file.to_owned(),
                why: e.to_string(),
            });
        }
    };
    text.parse::<toml::Table>()
        .map(Some)
        .map_err(|e| ProgramError::NotToml {
            file: file.to_owned(),
            why: e.message().to_owned(),
        })
}

/// `path`, when it is an executable file.
fn check(role: &str, path: PathBuf) -> Result<PathBuf, ProgramError> {
    let meta = match fs::metadata(&path) {
        Ok(meta) => meta,
        Err(e) => {
            return Err(ProgramError::Missing {
                role: role.to_owned(),
                path,
                why: e.to_string(),
            });
        }
    };
    if !meta.is_file() {
        return Err(ProgramError::NotAFile {
            role: role.to_owned(),
            path,
        });
    }
    if meta.permissions().mode() & 0o111 == 0 {
        return Err(ProgramError::NotExecutable {
            role: role.to_owned(),
            path,
        });
    }
    Ok(path)
}

#[cfg(test)]
mod tests;
