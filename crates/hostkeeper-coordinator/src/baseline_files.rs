//! The hosts' capacity baselines over files ([`crate::baseline::BaselineStore`]): one file beside
//! the state file, `<state-file>.baselines`, holding `{"hosts": {"<host>": {...}}}`, each host's
//! [`HostBaseline`] as one JSON object, replaced whole by each write (a temporary file beside it,
//! synced, renamed over it). A file that does not exist holds no baseline.
//!
//! The file is read once, at the first call, and kept in memory; a write puts the file first and
//! the memory after it, so a write that fails leaves both as they were. A file that cannot be read
//! or is not a document of baselines fails the call, naming the file, until it is fixed: the
//! coordinator does not guess what a baseline held. A key a later release adds to a baseline is
//! read as the field's default, so the release before and this one read each other's files.

use std::collections::BTreeMap;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, PoisonError};

use serde::Deserialize;

use crate::baseline::{BaselineStore, HostBaseline};
use crate::desired::write_whole;

/// The file of the baselines beside the state file at `state`: `<state>.baselines`.
pub(crate) fn baselines_path(state: &Path) -> PathBuf {
    let mut path = state.as_os_str().to_owned();
    path.push(".baselines");
    PathBuf::from(path)
}

/// The baselines of every host, by host id.
type Hosts = BTreeMap<String, HostBaseline>;

/// What the file holds.
#[derive(Deserialize)]
struct Document {
    #[serde(default)]
    hosts: Hosts,
}

/// The baselines in one file, and what it holds once read.
#[derive(Debug)]
pub(crate) struct FileBaselines {
    path: PathBuf,
    held: Mutex<Option<Hosts>>,
}

impl FileBaselines {
    /// The baselines kept in the file at `path`.
    pub(crate) fn new(path: PathBuf) -> Self {
        Self {
            path,
            held: Mutex::new(None),
        }
    }

    /// `why`, naming the file.
    fn at(&self, why: impl std::fmt::Display) -> String {
        format!("{}: {why}", self.path.display())
    }

    /// What the file holds; nothing when there is no file.
    fn read(&self) -> Result<Hosts, String> {
        let text = match std::fs::read(&self.path) {
            Ok(text) => text,
            Err(why) if why.kind() == io::ErrorKind::NotFound => return Ok(Hosts::new()),
            Err(why) => return Err(self.at(why)),
        };
        let document: Document = serde_json::from_slice(&text).map_err(|why| self.at(why))?;
        Ok(document.hosts)
    }

    /// `act` on what the file holds, read first when this is the first call (or the last read
    /// failed).
    fn with_hosts<R>(
        &self,
        act: impl FnOnce(&mut Hosts) -> Result<R, String>,
    ) -> Result<R, String> {
        let mut held = self.held.lock().unwrap_or_else(PoisonError::into_inner);
        if held.is_none() {
            *held = Some(self.read()?);
        }
        act(held.get_or_insert_with(Hosts::new))
    }
}

impl BaselineStore for FileBaselines {
    fn get(&self, host: &str) -> Result<Option<HostBaseline>, String> {
        self.with_hosts(|hosts| Ok(hosts.get(host).cloned()))
    }

    fn all(&self) -> Result<Hosts, String> {
        self.with_hosts(|hosts| Ok(hosts.clone()))
    }

    fn put(&self, host: &str, baseline: &HostBaseline) -> Result<(), String> {
        self.with_hosts(|hosts| {
            let mut next = hosts.clone();
            next.insert(host.to_owned(), baseline.clone());
            let text = serde_json::json!({ "hosts": next }).to_string();
            write_whole(&self.path, text.as_bytes()).map_err(|why| why.to_string())?;
            *hosts = next;
            Ok(())
        })
    }
}

#[cfg(test)]
#[path = "baseline_files_tests.rs"]
mod tests;
