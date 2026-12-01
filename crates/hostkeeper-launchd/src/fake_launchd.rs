//! A launchd that keeps state: [`FakeLaunchd`] answers the `launchctl` commands the daemon issues
//! (`print`, `bootstrap`, `bootout`, `kickstart`, `enable`, `disable` and `print-disabled`) from
//! the jobs it holds, in the text the real parser reads, so a test drives the real
//! [`LaunchdUnitControl`](crate::LaunchdUnitControl) and [`LaunchdServiceManager`]
//! (crate::LaunchdServiceManager) over one launchd whose jobs change between calls.
//!
//! A job is loaded or not, and a loaded job runs or does not. A job that is started (loaded with
//! `RunAtLoad`, kickstarted) is given a fate: it lives until it is booted out, or it ends after
//! the n-th `print` that reported it running, either by crashing (it stays loaded and is not
//! running, as under `KeepAlive` between two throttled runs) or by being unloaded. Fates are
//! queued per label (one per start, in order) or steady (every start after the queue); a start
//! with no fate lives. The calls are recorded in order, whatever their answer.
//!
//! [`FakeLaunchd`] is a handle: clones share one launchd, so a test keeps a clone to script and to
//! inspect after it gave the other away.

use std::collections::{BTreeMap, BTreeSet, VecDeque};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use crate::launchctl::{
    Launchctl, LaunchctlError, LaunchctlOutput, NOT_LOADED_TEXT, print_disabled_args,
};

/// The process id of the first run the fake starts; each later run takes the next.
const FIRST_PID: u32 = 4000;
/// The exit code a crashed run ends with.
const CRASH_CODE: i32 = 1;

/// How a started job ends.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Ending {
    /// The process exits: the job stays loaded and is not running.
    Crash,
    /// The job is unloaded, as if something booted it out.
    Unload,
}

/// What happens to one run of a job: after `after_prints` prints that reported it running, it
/// ends as `ending` says. With `after_prints` 0 it ends as it starts, before any print.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Fate {
    /// The number of prints that report the run as running before it ends.
    pub after_prints: u32,
    /// How it ends.
    pub ending: Ending,
}

/// What the test sees of a loaded job.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LaunchdJob {
    /// The plist the job was loaded from.
    pub plist: PathBuf,
    /// Whether the job has a process.
    pub running: bool,
    /// How many times the job was spawned since it was loaded.
    pub runs: u32,
}

#[derive(Debug)]
struct Job {
    plist: PathBuf,
    running: bool,
    runs: u32,
    pid: u32,
    prints: u32,
    fate: Option<Fate>,
    exited: bool,
}

#[derive(Debug)]
struct State {
    jobs: BTreeMap<String, Job>,
    disabled: BTreeMap<String, bool>,
    idle_on_load: BTreeSet<String>,
    failing_bootstrap: BTreeSet<String>,
    queued: BTreeMap<String, VecDeque<Fate>>,
    steady: BTreeMap<String, Fate>,
    next_pid: u32,
    calls: Vec<Vec<String>>,
}

impl Default for State {
    fn default() -> State {
        State {
            jobs: BTreeMap::new(),
            disabled: BTreeMap::new(),
            idle_on_load: BTreeSet::new(),
            failing_bootstrap: BTreeSet::new(),
            queued: BTreeMap::new(),
            steady: BTreeMap::new(),
            next_pid: FIRST_PID,
            calls: Vec::new(),
        }
    }
}

fn lock(shared: &Mutex<State>) -> MutexGuard<'_, State> {
    shared.lock().unwrap_or_else(PoisonError::into_inner)
}

fn stdout_of(text: &str) -> Result<LaunchctlOutput, LaunchctlError> {
    Ok(LaunchctlOutput::success(text))
}

fn not_loaded(label: &str) -> Result<LaunchctlOutput, LaunchctlError> {
    Ok(LaunchctlOutput::exit(
        113,
        &format!("{NOT_LOADED_TEXT}: system/{label}"),
    ))
}

impl State {
    /// Starts the run of the loaded job `label`: counts it, gives it a process and its fate, and
    /// ends it at once when its fate says so.
    fn start(&mut self, label: &str) {
        let fate = self
            .queued
            .get_mut(label)
            .and_then(VecDeque::pop_front)
            .or_else(|| self.steady.get(label).copied());
        let pid = self.next_pid;
        self.next_pid += 1;
        if let Some(job) = self.jobs.get_mut(label) {
            job.running = true;
            job.runs += 1;
            job.pid = pid;
            job.prints = 0;
            job.fate = fate;
        }
        if let Some(fate) = fate.filter(|fate| fate.after_prints == 0) {
            self.end(label, fate.ending);
        }
    }

    /// Ends the run of `label` as `ending` says.
    fn end(&mut self, label: &str, ending: Ending) {
        match ending {
            Ending::Crash => {
                if let Some(job) = self.jobs.get_mut(label) {
                    job.running = false;
                    job.exited = true;
                    job.fate = None;
                }
            }
            Ending::Unload => {
                self.jobs.remove(label);
            }
        }
    }

    fn print(&mut self, label: &str) -> Result<LaunchctlOutput, LaunchctlError> {
        let Some(job) = self.jobs.get_mut(label) else {
            return not_loaded(label);
        };
        let text = print_text(label, job);
        if job.running {
            job.prints += 1;
            let prints = job.prints;
            if let Some(fate) = job.fate.filter(|fate| fate.after_prints == prints) {
                self.end(label, fate.ending);
            }
        }
        stdout_of(&text)
    }

    fn bootstrap(&mut self, plist: &str) -> Result<LaunchctlOutput, LaunchctlError> {
        let path = Path::new(plist);
        let label = path
            .file_stem()
            .map(|stem| stem.to_string_lossy().into_owned())
            .unwrap_or_default();
        if self.failing_bootstrap.contains(&label) || self.disabled.get(&label) == Some(&true) {
            return Ok(LaunchctlOutput::exit(
                5,
                "Bootstrap failed: 5: Input/output error",
            ));
        }
        if self.jobs.contains_key(&label) {
            return Ok(LaunchctlOutput::exit(
                37,
                "Bootstrap failed: 37: Operation already in progress",
            ));
        }
        self.jobs.insert(
            label.clone(),
            Job {
                plist: path.to_path_buf(),
                running: false,
                runs: 0,
                pid: 0,
                prints: 0,
                fate: None,
                exited: false,
            },
        );
        if !self.idle_on_load.contains(&label) {
            self.start(&label);
        }
        Ok(LaunchctlOutput::success(""))
    }

    fn bootout(&mut self, label: &str) -> Result<LaunchctlOutput, LaunchctlError> {
        match self.jobs.remove(label) {
            Some(_) => Ok(LaunchctlOutput::success("")),
            None => Ok(LaunchctlOutput::exit(
                3,
                "Boot-out failed: 3: No such process",
            )),
        }
    }

    /// `kickstart`: starts a loaded job with no process; `kill` (`-k`) also restarts a running
    /// one, and without it a running job is left alone.
    fn kickstart(&mut self, label: &str, kill: bool) -> Result<LaunchctlOutput, LaunchctlError> {
        let Some(job) = self.jobs.get(label) else {
            return not_loaded(label);
        };
        if !job.running || kill {
            self.start(label);
        }
        Ok(LaunchctlOutput::success(""))
    }

    fn print_disabled(&self) -> Result<LaunchctlOutput, LaunchctlError> {
        let mut text = String::from("disabled services = {\n");
        for (label, off) in &self.disabled {
            let word = if *off { "disabled" } else { "enabled" };
            text.push_str(&format!("\t\"{label}\" => {word}\n"));
        }
        text.push_str("}\n");
        stdout_of(&text)
    }
}

/// The text `launchctl print system/<label>` writes for `job`.
fn print_text(label: &str, job: &Job) -> String {
    let state = if job.running {
        "running"
    } else {
        "not running"
    };
    let mut text = format!(
        "system/{label} = {{\n\tactive count = {}\n\tpath = {}\n\tstate = {state}\n",
        u32::from(job.running),
        job.plist.display()
    );
    if job.running {
        text.push_str(&format!("\tpid = {}\n", job.pid));
    }
    text.push_str(&format!("\truns = {}\n", job.runs));
    if job.exited {
        text.push_str(&format!("\tlast exit code = {CRASH_CODE}\n"));
    } else {
        text.push_str("\tlast exit code = (never exited)\n");
    }
    text.push_str("}\n");
    text
}

/// A launchd that holds job state and answers `launchctl` from it.
#[derive(Clone, Debug, Default)]
pub struct FakeLaunchd(Arc<Mutex<State>>);

impl FakeLaunchd {
    /// A launchd that holds no job.
    pub fn new() -> FakeLaunchd {
        FakeLaunchd::default()
    }

    /// Holds the job `label` loaded from `plist`, as if launchd loaded it at boot, running or not.
    /// The job has run once when `running`, and is given no fate.
    pub fn preload(&self, label: &str, plist: &Path, running: bool) {
        let mut state = lock(&self.0);
        let pid = state.next_pid;
        state.next_pid += 1;
        state.jobs.insert(
            label.to_owned(),
            Job {
                plist: plist.to_path_buf(),
                running,
                runs: u32::from(running),
                pid,
                prints: 0,
                fate: None,
                exited: false,
            },
        );
    }

    /// `bootstrap` of `label` loads the job without starting it (its plist has no `RunAtLoad`);
    /// a `kickstart` starts it.
    pub fn idle_on_load(&self, label: &str) {
        lock(&self.0).idle_on_load.insert(label.to_owned());
    }

    /// `bootstrap` of `label` fails, whatever its state.
    pub fn fail_bootstrap(&self, label: &str) {
        lock(&self.0).failing_bootstrap.insert(label.to_owned());
    }

    /// The next start of `label` that has no earlier queued fate ends after `after_prints` prints
    /// that report it running, as `ending` says; queued fates are given in order, one per start.
    pub fn then_ends(&self, label: &str, after_prints: u32, ending: Ending) {
        lock(&self.0)
            .queued
            .entry(label.to_owned())
            .or_default()
            .push_back(Fate {
                after_prints,
                ending,
            });
    }

    /// Every start of `label` after the queued fates ends as `then_ends` says.
    pub fn always_ends(&self, label: &str, after_prints: u32, ending: Ending) {
        lock(&self.0).steady.insert(
            label.to_owned(),
            Fate {
                after_prints,
                ending,
            },
        );
    }

    /// The process of `label` exits now; the job stays loaded. Nothing happens to a job that is
    /// not loaded.
    pub fn crash(&self, label: &str) {
        let mut state = lock(&self.0);
        if let Some(job) = state.jobs.get_mut(label) {
            job.running = false;
            job.exited = true;
        }
    }

    /// The job `label` is unloaded now, as if something booted it out.
    pub fn unload(&self, label: &str) {
        lock(&self.0).jobs.remove(label);
    }

    /// The job `label`, when it is loaded.
    pub fn job(&self, label: &str) -> Option<LaunchdJob> {
        lock(&self.0).jobs.get(label).map(|job| LaunchdJob {
            plist: job.plist.clone(),
            running: job.running,
            runs: job.runs,
        })
    }

    /// The arguments of every call, in order, whatever its answer.
    pub fn calls(&self) -> Vec<Vec<String>> {
        lock(&self.0).calls.clone()
    }
}

impl Launchctl for FakeLaunchd {
    /// The commands listed in the module's documentation; any other is a command that cannot
    /// start. A target `system/<label>` is read as its label.
    fn run(&self, args: &[String]) -> Result<LaunchctlOutput, LaunchctlError> {
        let mut state = lock(&self.0);
        state.calls.push(args.to_vec());
        let words: Vec<&str> = args
            .iter()
            .map(|arg| arg.strip_prefix("system/").unwrap_or(arg))
            .collect();
        match words.as_slice() {
            ["print", label] => state.print(label),
            ["bootstrap", "system", plist] => state.bootstrap(plist),
            ["bootout", label] => state.bootout(label),
            ["kickstart", label] => state.kickstart(label, false),
            ["kickstart", "-k", label] => state.kickstart(label, true),
            [verb @ ("enable" | "disable"), label] => {
                state
                    .disabled
                    .insert((*label).to_owned(), *verb == "disable");
                stdout_of("")
            }
            _ if args == print_disabled_args() => state.print_disabled(),
            _ => Err(LaunchctlError::Spawn {
                args: args.join(" "),
                why: "the fake launchd does not know this command".to_owned(),
            }),
        }
    }
}
