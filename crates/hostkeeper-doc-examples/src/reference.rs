//! The check of the operator API's reference pages: the directory `protodoc pages` writes from the
//! operator API's descriptor set (the docs site's `:docs_api`, which the site puts under
//! `/reference/api/`), held to the protos and to pages written by hand.
//!
//! ```text
//! hostkeeper-doc-reference --docs FILE --api DIR [--golden PAGE=FILE]...
//! ```
//!
//! - Every method of `hostkeeper.operator.v1`, as [`hostkeeper_proto::FILE_DESCRIPTOR_SET`]
//!   declares it, has its page `DIR/<Service>/<Method>.md`, or docs.toml's `[api.excluded]` gives
//!   it, as `"<Service>/<Method>"`, a reason (`--docs FILE`, docs/docs.toml).
//! - No page is of a service of another package: every directory of `DIR`, and every page directly
//!   in it, whose name has no `.` is a service of the package (a package's page, `<package>.md`,
//!   and its directory of type pages, `<package>/`, have one).
//! - Each `--golden PAGE=FILE`: the page `DIR/PAGE` is the bytes of FILE, a page written by hand
//!   (docs/reference/releases_converge.md.golden, the page of `Releases/Converge` that buildrules'
//!   protodoc holds itself to).
//!
//! It prints one line on stderr for each refusal and exits 1 when there is one, 0 when there is
//! none, and 2 on bad usage or an input it cannot read. It reads no environment variable.

use std::collections::{BTreeMap, BTreeSet};
use std::ffi::OsString;
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::process::ExitCode;

use hostkeeper_proto::FILE_DESCRIPTOR_SET;
use hostkeeper_proto::api_set::OPERATOR_PACKAGE;
use prost_reflect::DescriptorPool;

/// The usage line.
const USAGE: &str = "usage: hostkeeper-doc-reference --docs FILE --api DIR [--golden PAGE=FILE]...";

/// Why the check could not run: exit 2.
#[derive(Debug, thiserror::Error)]
pub enum ReferenceError {
    /// The command line is not the usage line's.
    #[error("{USAGE}")]
    Usage,
    /// An input could not be read.
    #[error("cannot read {path}: {source}")]
    Read {
        /// The file or directory.
        path: String,
        /// What reading it said.
        #[source]
        source: io::Error,
    },
    /// docs.toml is not TOML, or its `[api.excluded]` is not a table of texts.
    #[error("{path}: {why}")]
    Docs {
        /// The file.
        path: String,
        /// What is wrong.
        why: String,
    },
    /// The descriptor set does not decode.
    #[error("the descriptor set does not decode: {0}")]
    Set(#[from] prost_reflect::DescriptorError),
}

/// What the reference pages break: exit 1.
#[derive(Debug, PartialEq, Eq, thiserror::Error)]
pub enum Refusal {
    /// A method with no page and no reason.
    #[error(
        "{method}: no page {page} and no reason in docs.toml's [api.excluded]; a method has its \
         page or a reason"
    )]
    NoPage {
        /// `<Service>/<Method>`.
        method: String,
        /// The page it would have.
        page: String,
    },
    /// A page of a service of another package.
    #[error("{page}: a page of {name}, which is no service of {OPERATOR_PACKAGE}")]
    Foreign {
        /// The page or directory, under the directory of the pages.
        page: String,
        /// The service it is of.
        name: String,
    },
    /// A page that is not its golden.
    #[error("{page}: differs from {golden} at line {line}")]
    Golden {
        /// The page.
        page: String,
        /// The golden file.
        golden: String,
        /// The first line that differs, from 1.
        line: usize,
    },
    /// A page a golden is given for that the directory does not hold.
    #[error("{page}: no such page, though {golden} is its golden")]
    GoldenMissing {
        /// The page.
        page: String,
        /// The golden file.
        golden: String,
    },
}

/// The command line: docs.toml, the directory of the pages, and each golden.
#[derive(Debug, PartialEq, Eq)]
pub struct Args {
    /// `--docs`.
    pub docs: PathBuf,
    /// `--api`.
    pub api: PathBuf,
    /// Each `--golden PAGE=FILE`, in order.
    pub goldens: Vec<(String, PathBuf)>,
}

/// The command line `args`, after the program's name.
///
/// # Errors
/// [`ReferenceError::Usage`] for anything but the usage line.
pub fn parse<I: IntoIterator<Item = OsString>>(args: I) -> Result<Args, ReferenceError> {
    let (mut docs, mut api, mut goldens) = (None, None, Vec::new());
    let mut args = args.into_iter();
    while let Some(flag) = args.next() {
        let value = args
            .next()
            .filter(|v| !v.is_empty())
            .ok_or(ReferenceError::Usage)?;
        match flag.to_str() {
            Some("--docs") if docs.is_none() => docs = Some(PathBuf::from(value)),
            Some("--api") if api.is_none() => api = Some(PathBuf::from(value)),
            Some("--golden") => {
                let text = value.into_string().map_err(|_| ReferenceError::Usage)?;
                let (page, file) = text
                    .split_once('=')
                    .filter(|(p, f)| !p.is_empty() && !f.is_empty())
                    .ok_or(ReferenceError::Usage)?;
                goldens.push((page.to_owned(), PathBuf::from(file)));
            }
            _ => return Err(ReferenceError::Usage),
        }
    }
    match (docs, api) {
        (Some(docs), Some(api)) => Ok(Args { docs, api, goldens }),
        _ => Err(ReferenceError::Usage),
    }
}

/// `[api.excluded]` of the docs.toml `text` at `path`: each `"<Service>/<Method>"` and its reason.
fn excluded(path: &str, text: &str) -> Result<BTreeMap<String, String>, ReferenceError> {
    let docs = |why: String| ReferenceError::Docs {
        path: path.to_owned(),
        why,
    };
    let table: toml::Table = text
        .parse()
        .map_err(|e: toml::de::Error| docs(e.to_string()))?;
    let Some(entries) = table.get("api").and_then(|api| api.get("excluded")) else {
        return Ok(BTreeMap::new());
    };
    let entries = entries
        .as_table()
        .ok_or_else(|| docs("[api.excluded] is not a table".to_owned()))?;
    entries
        .iter()
        .map(|(key, value)| {
            value
                .as_str()
                .map(|reason| (key.clone(), reason.to_owned()))
                .ok_or_else(|| docs(format!("[api.excluded] {key:?} is not a text")))
        })
        .collect()
}

/// The names in `dir`: each directory's, and each file's.
fn listing(dir: &Path) -> io::Result<(BTreeSet<String>, BTreeSet<String>)> {
    let (mut dirs, mut files) = (BTreeSet::new(), BTreeSet::new());
    for entry in std::fs::read_dir(dir)? {
        let entry = entry?;
        let name = entry.file_name().to_string_lossy().into_owned();
        if entry.file_type()?.is_dir() {
            dirs.insert(name);
        } else {
            files.insert(name);
        }
    }
    Ok((dirs, files))
}

/// Checks the pages of `args.api` against the methods of the operator package of `set` (module
/// doc); every refusal, in order.
///
/// # Errors
/// [`ReferenceError`]: an input that cannot be read, a docs.toml that is not TOML or whose
/// `[api.excluded]` is not a table of texts, or a set that does not decode.
pub fn check(set: &[u8], args: &Args) -> Result<Vec<Refusal>, ReferenceError> {
    let read_error = |path: &Path| {
        let path = path.display().to_string();
        move |source| ReferenceError::Read { path, source }
    };
    let docs_path = args.docs.display().to_string();
    let text = std::fs::read_to_string(&args.docs).map_err(read_error(&args.docs))?;
    let excluded = excluded(&docs_path, &text)?;
    let pool = DescriptorPool::decode(set)?;
    let services: BTreeSet<String> = pool
        .services()
        .filter(|s| s.package_name() == OPERATOR_PACKAGE)
        .map(|s| s.name().to_owned())
        .collect();
    let mut refusals = Vec::new();
    for service in pool
        .services()
        .filter(|s| s.package_name() == OPERATOR_PACKAGE)
    {
        for method in service.methods() {
            let key = format!("{}/{}", service.name(), method.name());
            let page = format!("{key}.md");
            let reason = excluded.get(&key).is_some_and(|r| !r.trim().is_empty());
            if !reason && !args.api.join(&page).is_file() {
                refusals.push(Refusal::NoPage { method: key, page });
            }
        }
    }
    let (dirs, files) = listing(&args.api).map_err(read_error(&args.api))?;
    let pages = dirs
        .iter()
        .map(|d| (d.clone(), d.clone()))
        .chain(files.iter().filter_map(|f| {
            f.strip_suffix(".md")
                .map(|name| (f.clone(), name.to_owned()))
        }))
        .filter(|(_, name)| !name.contains('.'));
    for (page, name) in pages {
        if !services.contains(&name) {
            refusals.push(Refusal::Foreign { page, name });
        }
    }
    for (page, golden) in &args.goldens {
        let expected = std::fs::read(golden).map_err(read_error(golden))?;
        let golden = golden.display().to_string();
        let Ok(actual) = std::fs::read(args.api.join(page)) else {
            refusals.push(Refusal::GoldenMissing {
                page: page.clone(),
                golden,
            });
            continue;
        };
        if actual != expected {
            let line = actual
                .split_inclusive(|b| *b == b'\n')
                .zip(expected.split_inclusive(|b| *b == b'\n'))
                .take_while(|(a, e)| a == e)
                .count()
                + 1;
            refusals.push(Refusal::Golden {
                page: page.clone(),
                golden,
                line,
            });
        }
    }
    Ok(refusals)
}

/// The program on `args` against `set`: its refusals or error on `err`, and its exit status.
pub fn run<I: IntoIterator<Item = OsString>>(set: &[u8], args: I, err: &mut impl Write) -> u8 {
    let outcome = parse(args).and_then(|args| check(set, &args));
    match outcome {
        Ok(refusals) => {
            for refusal in &refusals {
                let _ = writeln!(err, "hostkeeper-doc-reference: {refusal}");
            }
            u8::from(!refusals.is_empty())
        }
        Err(error) => {
            let _ = writeln!(err, "hostkeeper-doc-reference: {error}");
            2
        }
    }
}

/// The program `hostkeeper-doc-reference`: [`run`] on the process's arguments and the operator
/// API's protos as `hostkeeper-proto` compiles them.
#[must_use]
pub fn main() -> ExitCode {
    ExitCode::from(run(
        FILE_DESCRIPTOR_SET,
        std::env::args_os().skip(1),
        &mut io::stderr(),
    ))
}
