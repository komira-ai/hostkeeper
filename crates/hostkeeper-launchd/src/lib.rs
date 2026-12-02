//! The macOS side of the host daemon (design sections 4.2 and 5.9). A Mac runs the same daemon,
//! the same flow, the same config and package paths as a Linux host; what differs is behind
//! ports that already exist, and this crate implements them over launchd:
//!
//! - [`bootid`]: [`parse_boot_session_uuid`], the reading of the Mac's boot id
//!   (`kern.bootsessionuuid`), and `SysctlBootId`, the step runner's
//!   [`BootIdSource`](hostkeeper_steps::BootIdSource) on a Mac.
//! - [`label`]: the reverse-DNS prefix and the labels of the daemon and of each step job.
//! - [`plist`]: the XML property lists of the daemon, of a step job and of a service package's
//!   job.
//! - [`launchctl`]: the [`Launchctl`] port (one `launchctl` command), its real adapter
//!   [`LaunchctlProcess`], the reading of `launchctl print system/<label>`, and the reading of
//!   the override database `launchctl print-disabled system` ([`parse_disabled`]).
//! - [`stdin_process`]: the [`StdinRun`] port (one run of a program with bytes on its standard
//!   input, which is a pipe), its real adapter [`StdinProcess`], and [`stdin_process::run_ok`]:
//!   the runner of a program that reads a password on its standard input, whose errors name the
//!   step and the exit code alone.
//! - [`manager`]: [`LaunchdServiceManager`], the observer's
//!   [`ServiceManager`](hostkeeper_observe::ServiceManager) over `launchctl print`.
//! - [`procid`]: [`LaunchdProcessProbe`], the observer's
//!   [`ProcessProbe`](hostkeeper_observe::ProcessProbe) over `proc_pidpath` and a device and
//!   inode check.
//! - [`unit_control`]: [`LaunchdUnitControl`], the linking side's
//!   [`UnitControl`](hostkeeper_placed::unit_control::UnitControl) over `launchctl`, whose stop
//!   returns once launchd has unloaded the job, within the bound of its [`UnloadWait`].
//! - [`launcher`]: [`LaunchdLauncher`], the step runner's
//!   [`StepLauncher`](hostkeeper_steps::StepLauncher): each step of a hook as a transient launchd
//!   job, under the same contract as `hostkeeper_steps::SystemdLauncher`.
//! - [`postinstall`]: the `postinstall` script of the macOS installer pkg, which loads the
//!   daemon's job once any copy loaded before is booted out.
//! - [`platform`]: [`Platform`], the paths and unit directory that differ between Linux under
//!   systemd, Linux under OpenRC and macOS, and which of them the host runs ([`Platform::host`]).
//! - [`fake_launchd`]: [`FakeLaunchd`], a launchd that keeps job state (loaded, running, runs)
//!   and answers `launchctl` from it, with jobs that crash or are unloaded after a count of prints.
//! - [`fake`]: [`FakeLaunchctl`], the scripted `launchctl` every test drives, and
//!   [`FakeStdinRun`], the scripted [`StdinRun`].
//!
//! Nothing here is compiled for macOS only except the real `PidInfo` of [`procid`], the host's
//! launcher (`LaunchdLauncher::system` and its clock, in [`launcher`]) and the sysctl read of
//! [`bootid`]; the rest is built and
//! measured on Linux, against the fakes.

pub mod bootid;
pub mod fake;
pub mod fake_launchd;
pub mod label;
pub mod launchctl;
pub mod launcher;
pub mod manager;
pub mod platform;
pub mod plist;
pub mod postinstall;
pub mod procid;
pub mod stdin_process;
pub mod unit_control;

#[cfg(target_os = "macos")]
pub use bootid::SysctlBootId;
pub use bootid::{BOOT_SESSION_UUID, parse_boot_session_uuid};
pub use fake::{FakeLaunchctl, FakeStdinRun, StdinCall};
pub use fake_launchd::{Ending, FakeLaunchd, Fate, LaunchdJob};
pub use label::{Label, LabelError, REVERSE_DNS_PREFIX};
pub use launchctl::{
    JobInfo, JobState, JobStatus, LAUNCHCTL, Launchctl, LaunchctlError, LaunchctlOutput,
    LaunchctlProcess, ParseError, PrintError, parse_disabled, parse_print, print_disabled_args,
};
pub use launcher::{LaunchdLauncher, Pace};
pub use manager::LaunchdServiceManager;
pub use platform::{OPENRC_MARKER, Platform, PlatformKind, SYSTEMD_MARKER};
pub use plist::{
    DaemonJob, PlistError, ServiceJob, StepJob, daemon_plist, service_plist, step_plist,
};
pub use procid::{FileIdentity, LaunchdProcessProbe, PidInfo, PidInfoError, StdFileIdentity};
pub use stdin_process::{StdinError, StdinProcess, StdinRun};
pub use unit_control::{LaunchdUnitControl, UnloadWait};
