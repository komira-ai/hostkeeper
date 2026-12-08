//! When the hosts' services became unhealthy, over files ([`crate::service_health::UnhealthyStore`]):
//! one file beside the state file, `<state-file>.unhealthy`, holding
//! `{"hosts": {"<host>": {"<service>": <unix second>}}}`, replaced whole by each write (a temporary
//! file beside it, synced, renamed over it). A file that does not exist holds no second.
//!
//! The file is read once, at the first call, and kept in memory; a write puts the file first and
//! the memory after it, so a write that fails leaves both as they were. A file that cannot be read
//! or is not such a document fails the call, naming the file, until it is fixed. A key a later
//! release adds beside `hosts` is ignored, so the release before and this one read each other's
//! files.

use std::collections::BTreeMap;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, PoisonError};

use serde::Deserialize;

use crate::desired::write_whole;
use crate::service_health::{Since, UnhealthyStore};

/// The file of the seconds beside the state file at `state`: `<state>.unhealthy`.
pub(crate) fn unhealthy_path(state: &Path) -> PathBuf {
    let mut path = state.as_os_str().to_owned();
    path.push(".unhealthy");
    PathBuf::from(path)
}

/// What the file holds.
#[derive(Deserialize)]
struct Document {
    #[serde(default)]
    hosts: Since,
}

/// The seconds in one file, and what it holds once read.
#[derive(Debug)]
pub(crate) struct FileUnhealthy {
    path: PathBuf,
    held: Mutex<Option<Since>>,
}

impl FileUnhealthy {
    /// The seconds kept in the file at `path`.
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
    fn read(&self) -> Result<Since, String> {
        let text = match std::fs::read(&self.path) {
            Ok(text) => text,
            Err(why) if why.kind() == io::ErrorKind::NotFound => return Ok(Since::new()),
            Err(why) => return Err(self.at(why)),
        };
        let document: Document = serde_json::from_slice(&text).map_err(|why| self.at(why))?;
        Ok(document.hosts)
    }

    /// `act` on what the file holds, read first when this is the first call (or the last read
    /// failed).
    fn with_hosts<R>(
        &self,
        act: impl FnOnce(&mut Since) -> Result<R, String>,
    ) -> Result<R, String> {
        let mut held = self.held.lock().unwrap_or_else(PoisonError::into_inner);
        if held.is_none() {
            *held = Some(self.read()?);
        }
        act(held.get_or_insert_with(Since::new))
    }

    /// Writes `next` to the file, then keeps it as what is held.
    fn put(&self, hosts: &mut Since, next: Since) -> Result<(), String> {
        let text = serde_json::json!({ "hosts": next }).to_string();
        write_whole(&self.path, text.as_bytes()).map_err(|why| why.to_string())?;
        *hosts = next;
        Ok(())
    }
}

impl UnhealthyStore for FileUnhealthy {
    fn of_host(&self, host: &str) -> Result<BTreeMap<String, u64>, String> {
        self.with_hosts(|hosts| Ok(hosts.get(host).cloned().unwrap_or_default()))
    }

    fn all(&self) -> Result<Since, String> {
        self.with_hosts(|hosts| Ok(hosts.clone()))
    }

    fn begin(&self, host: &str, service: &str, since: u64) -> Result<(), String> {
        self.with_hosts(|hosts| {
            if hosts
                .get(host)
                .is_some_and(|services| services.contains_key(service))
            {
                return Ok(());
            }
            let mut next = hosts.clone();
            next.entry(host.to_owned())
                .or_default()
                .insert(service.to_owned(), since);
            self.put(hosts, next)
        })
    }

    fn end(&self, host: &str, service: &str) -> Result<(), String> {
        self.with_hosts(|hosts| {
            let mut next = hosts.clone();
            let Some(services) = next
                .get_mut(host)
                .filter(|services| services.contains_key(service))
            else {
                return Ok(());
            };
            services.remove(service);
            if services.is_empty() {
                next.remove(host);
            }
            self.put(hosts, next)
        })
    }
}

#[cfg(test)]
#[path = "service_health_files_tests.rs"]
mod tests;
