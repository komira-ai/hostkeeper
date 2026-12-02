//! The host's adapters, chosen by its platform (design section 5.9: a Mac runs the same daemon;
//! only what is behind these ports differs). [`Adapters::for_platform`] is the one place the
//! choice is made:
//!
//! - Linux: steps as transient systemd units ([`SystemdLauncher::system`]), the unit control
//!   over `systemctl` ([`Systemctl`], each command a child process through [`RunnerLauncher`]),
//!   the observer over `systemctl` and `/proc`, and the units under `/etc/systemd/system`;
//! - OpenRC (an Alpine host): steps as child process groups of the daemon ([`OpenrcLauncher`]),
//!   the unit control over `rc-service` ([`RcService`], each command a child process through
//!   [`RunnerLauncher`]), the observer over `rc-service <service> status`, supervise-daemon's
//!   child pid ([`OpenrcServiceManager`]) and `/proc`, and the unit directory `/etc/init.d`;
//! - macOS: steps as launchd jobs ([`LaunchdLauncher`]), the service manager, the unit control
//!   and the observer over `launchctl` ([`LaunchdServiceManager`], [`LaunchdUnitControl`]), the
//!   process probe over `proc_pidpath` and the image's device and inode
//!   ([`LaunchdProcessProbe`]), and the plists under `/Library/LaunchDaemons`.
//!
//! Each set also names the unit the daemon itself runs as (`hostkeeper.service`, the OpenRC
//! service `hostkeeper`, or the launchd job `dev.hostkeeper.hostkeeper`), which the observer
//! watches as the service `hostkeeper`. The macOS set alone also gives the check that the
//! daemon's own launchd job is not marked disabled ([`OwnJob`]); the other two give none.
//!
//! The host's clock is chosen here too ([`host_clock`]): the kernel's monotonic clock under the
//! boot id of the system the daemon was built for.
//!
//! [`Adapters::linux`] takes the launcher its unit control runs `systemctl` through, and
//! [`Adapters::openrc`] the launcher of its `rc-service` and the runner of its observer's, so
//! their commands are measured against fakes; [`Adapters::for_platform`] gives it the host's
//! ([`host_systemctl`]). [`Adapters::macos`] assembles the macOS set from the ports it is given,
//! so it is measured on Linux against fakes; only the host's own `launchctl` clock and
//! `proc_pidpath` are compiled for macOS alone (`host_macos`). A Linux build asked for the macOS set refuses to start.
//! The macOS unit control's stop waits for launchd to unload the job on the host's clock, for at
//! most the seconds of `--launchd-unload-secs`: [`unload_wait`] makes that wait from the
//! daemon's settings, and [`Adapters::for_platform`] hands it to the macOS set.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use hostkeeper_enroll::{
    ClaimsSource, Ioreg, Ipmi, LinuxClaims, MacClaims, ManagedFile, ManagedPreferences,
};
use hostkeeper_launchd::{
    Label, Launchctl, LaunchdProcessProbe, LaunchdServiceManager, LaunchdUnitControl, PidInfo,
    Platform, PlatformKind, StdFileIdentity, UnloadWait,
};
use hostkeeper_observe::{CommandRunner, ProcessProbe, ProcessRunner, ServiceManager};
use hostkeeper_openrc::manager::OPENRC_RUN_DIR;
use hostkeeper_openrc::{OpenrcLauncher, OpenrcServiceManager, RcService};
use hostkeeper_placed::{CommandLauncher, LaunchError, Systemctl, UnitControl};
use hostkeeper_steps::{BootIdSource, Clock, StepLauncher, SystemClock, SystemdLauncher};

use crate::hook_log::log_hook_output;
use crate::observer::{SHOW_DEADLINE, SHOW_OUTPUT_CAP, proc_probe, systemd_manager};
use crate::own_job::OwnJob;
use crate::start::{Settings, StartError};

/// The daemon's own unit on Linux.
pub const MAIN_UNIT: &str = "hostkeeper.service";

/// How long one `launchctl` command of the unit control may run: `bootout` may wait for the job
/// to end, up to launchd's exit timeout. It can also exit while launchd still holds the job, which
/// the unit control's stop then waits out on its own ([`UnloadWait`], `--launchd-unload-secs`).
pub const LAUNCHCTL_DEADLINE: Duration = Duration::from_secs(60);
/// How long one `launchctl print` of the observer may run, as `systemctl show` on Linux.
pub const PRINT_DEADLINE: Duration = Duration::from_secs(5);

/// How long one `systemctl` command of the Linux unit control may run: `stop` and `start` wait
/// for their job, which systemd ends by default within 90 s (`DefaultTimeoutStartSec=`,
/// `DefaultTimeoutStopSec=`) and a unit may set longer. A command still running then is killed;
/// the job it queued goes on in systemd.
pub const SYSTEMCTL_DEADLINE: Duration = Duration::from_secs(300);
/// How much of a `systemctl` command's standard output the Linux unit control reads: it judges
/// the exit alone.
pub const SYSTEMCTL_OUTPUT_CAP: usize = 4 * 1024;

/// How long one `rc-service` command of the OpenRC unit control may run: `stop` waits for
/// supervise-daemon, whose stop sends `SIGTERM` and, five seconds later, `SIGKILL`, and `start`
/// for whatever the service's script waits for after its start (a `start_post`, or
/// supervise-daemon's wait for a readiness notice). A command still running then is killed;
/// what it asked of OpenRC goes on.
pub const RC_SERVICE_DEADLINE: Duration = Duration::from_secs(300);
/// The OpenRC service the daemon runs as: the init script `/etc/init.d/hostkeeper` of its Alpine
/// package.
pub const OPENRC_SERVICE: &str = "hostkeeper";

/// What differs between the platforms, as ports.
pub struct Adapters {
    /// The platform these are for.
    pub kind: PlatformKind,
    /// Runs each hook step.
    pub launcher: Arc<dyn StepLauncher>,
    /// Stops, starts and asks after a service's units.
    pub units: Arc<dyn UnitControl + Send + Sync>,
    /// Where the units of a service are linked.
    pub unit_dir: PathBuf,
    /// The observer's service manager.
    pub manager: Box<dyn ServiceManager>,
    /// The observer's process probe.
    pub process: Box<dyn ProcessProbe>,
    /// The unit the daemon itself runs as, which the observer watches as the service
    /// `hostkeeper` ([`crate::observer::OwnService`]): [`MAIN_UNIT`] on Linux, the launchd job
    /// [`Label::daemon`] on macOS.
    pub own_unit: String,
    /// The check that the daemon's own launchd job is enabled ([`crate::own_job`]): the Mac's
    /// alone, none on Linux or under OpenRC.
    pub own_job: Option<OwnJob>,
}

impl Adapters {
    /// The adapters of `platform` on this host; a stop of the macOS unit control waits for
    /// launchd to unload the job as `unload` says ([`unload_wait`]), and the other platforms do
    /// not read it. `Err` when this build has none for it (a Linux build asked for macOS), or when
    /// the macOS unit directory cannot be read.
    pub fn for_platform(platform: &Platform, unload: UnloadWait) -> Result<Adapters, StartError> {
        match platform.kind {
            PlatformKind::Linux => Ok(Adapters::linux(platform, host_systemctl())),
            PlatformKind::Openrc => Ok(Adapters::openrc(
                platform,
                Arc::new(OpenrcLauncher::system().with_log(Arc::new(log_hook_output))),
                host_rc_service(),
                ProcessRunner::new(SHOW_OUTPUT_CAP),
                Path::new(OPENRC_RUN_DIR),
            )),
            PlatformKind::Macos => host_macos(platform, unload),
        }
    }

    /// The Linux set, the units under `platform`'s unit directory, the unit control running each
    /// of its `systemctl` commands through `systemctl`.
    pub fn linux<L>(platform: &Platform, systemctl: L) -> Adapters
    where
        L: CommandLauncher + Send + Sync + 'static,
    {
        Adapters {
            kind: PlatformKind::Linux,
            launcher: Arc::new(SystemdLauncher::system().with_log(Arc::new(log_hook_output))),
            units: Arc::new(Systemctl::new(systemctl)),
            unit_dir: platform.unit_dir.clone(),
            manager: Box::new(systemd_manager()),
            process: Box::new(proc_probe()),
            own_unit: MAIN_UNIT.to_owned(),
            own_job: None,
        }
    }

    /// The OpenRC set over the ports given: `launcher` runs the steps, `rc_service` the unit
    /// control's commands (with [`RC_SERVICE_DEADLINE`] on a host), `status` the observer's
    /// `rc-service <service> status` (each for at most the observer's deadline), whose init
    /// scripts are in the unit directory of `platform` and whose child pids are under `run_dir`
    /// ([`OPENRC_RUN_DIR`] on a host). The process probe is the Linux one, over `/proc`.
    pub fn openrc<L, R>(
        platform: &Platform,
        launcher: Arc<dyn StepLauncher>,
        rc_service: L,
        status: R,
        run_dir: &Path,
    ) -> Adapters
    where
        L: CommandLauncher + Send + Sync + 'static,
        R: CommandRunner + 'static,
    {
        Adapters {
            kind: PlatformKind::Openrc,
            launcher,
            units: Arc::new(RcService::new(rc_service)),
            unit_dir: platform.unit_dir.clone(),
            manager: Box::new(OpenrcServiceManager::new(
                status,
                SHOW_DEADLINE,
                &platform.unit_dir,
                run_dir,
            )),
            process: Box::new(proc_probe()),
            own_unit: OPENRC_SERVICE.to_owned(),
            own_job: None,
        }
    }

    /// The macOS set over the ports given: `launcher` runs the steps, `launchctl` is what the
    /// unit control (with [`LAUNCHCTL_DEADLINE`]) asks, `unload` how its stop waits for launchd to
    /// unload a job, `print` what the observer's service manager asks, `own_job` what the check
    /// of the daemon's own job asks (`print-disabled` and `enable`, with [`PRINT_DEADLINE`] on a
    /// host), and `pids` what the process probe asks. `Err` when the unit directory of `platform`
    /// cannot be read.
    pub fn macos<L, P>(
        platform: &Platform,
        launcher: Arc<dyn StepLauncher>,
        launchctl: L,
        unload: UnloadWait,
        print: L,
        own_job: L,
        pids: P,
    ) -> Result<Adapters, StartError>
    where
        L: Launchctl + 'static,
        P: PidInfo + 'static,
    {
        let units =
            LaunchdUnitControl::new(launchctl, &platform.unit_dir, unload).map_err(|source| {
                StartError::Io {
                    path: platform.unit_dir.clone(),
                    source,
                }
            })?;
        Ok(Adapters {
            kind: PlatformKind::Macos,
            launcher,
            units: Arc::new(units),
            unit_dir: platform.unit_dir.clone(),
            manager: Box::new(LaunchdServiceManager::new(print)),
            process: Box::new(LaunchdProcessProbe::new(pids, StdFileIdentity)),
            own_unit: Label::daemon().to_string(),
            own_job: Some(OwnJob::new(Arc::new(own_job))),
        })
    }
}

/// A [`CommandLauncher`] over a [`CommandRunner`]: each command a child process the runner
/// waits for at most its deadline. Exit 0 is success; another exit code is
/// [`LaunchError::Exit`] with that code, and an end by a signal or a run that failed (the program
/// not started, the deadline passed) is [`LaunchError::Failed`] saying which.
/// The child runs as the daemon does, as root, with its environment less the variables systemd
/// set for the daemon's own process (`hostkeeper_observe::command`).
#[derive(Clone, Debug)]
pub struct RunnerLauncher<R> {
    runner: R,
    deadline: Duration,
}

impl<R: CommandRunner> RunnerLauncher<R> {
    /// Runs each command through `runner`, waiting at most `deadline` for it.
    pub fn new(runner: R, deadline: Duration) -> RunnerLauncher<R> {
        RunnerLauncher { runner, deadline }
    }

    /// How long each command may run.
    pub fn deadline(&self) -> Duration {
        self.deadline
    }
}

impl<R: CommandRunner> CommandLauncher for RunnerLauncher<R> {
    fn run(&self, argv: &[&str]) -> Result<(), LaunchError> {
        let argv: Vec<String> = argv.iter().map(|arg| (*arg).to_owned()).collect();
        let output = self
            .runner
            .run(&argv, self.deadline)
            .map_err(|error| LaunchError::Failed(error.to_string()))?;
        match output.exit_code {
            Some(0) => Ok(()),
            Some(code) => Err(LaunchError::Exit(code)),
            None => Err(LaunchError::Failed("ended by a signal".to_owned())),
        }
    }
}

/// The host's launcher of the Linux unit control: `systemctl` as a child process, its output
/// read to [`SYSTEMCTL_OUTPUT_CAP`], each command bounded by [`SYSTEMCTL_DEADLINE`].
pub fn host_systemctl() -> RunnerLauncher<ProcessRunner> {
    RunnerLauncher::new(ProcessRunner::new(SYSTEMCTL_OUTPUT_CAP), SYSTEMCTL_DEADLINE)
}

/// The host's launcher of the OpenRC unit control: `rc-service` as a child process, its output
/// read to [`SYSTEMCTL_OUTPUT_CAP`], each command bounded by [`RC_SERVICE_DEADLINE`].
pub fn host_rc_service() -> RunnerLauncher<ProcessRunner> {
    RunnerLauncher::new(
        ProcessRunner::new(SYSTEMCTL_OUTPUT_CAP),
        RC_SERVICE_DEADLINE,
    )
}

/// The host's macOS set: `/bin/launchctl`, the host's step launcher and `proc_pidpath`; a stop
/// waits for launchd to unload the job as `unload` says.
#[cfg(target_os = "macos")]
fn host_macos(platform: &Platform, unload: UnloadWait) -> Result<Adapters, StartError> {
    use hostkeeper_launchd::procid::darwin::DarwinPidInfo;
    use hostkeeper_launchd::{LaunchctlProcess, LaunchdLauncher};

    Adapters::macos(
        platform,
        Arc::new(LaunchdLauncher::system().with_log(Arc::new(log_hook_output))),
        LaunchctlProcess::system(LAUNCHCTL_DEADLINE),
        unload,
        LaunchctlProcess::system(PRINT_DEADLINE),
        LaunchctlProcess::system(PRINT_DEADLINE),
        DarwinPidInfo,
    )
}

/// A build for another system has no macOS adapters to give.
#[cfg(not(target_os = "macos"))]
fn host_macos(_platform: &Platform, _unload: UnloadWait) -> Result<Adapters, StartError> {
    Err(StartError::NoAdapters { platform: "macOS" })
}

/// The wait of the macOS unit control's stop for launchd to unload a job: on `clock`, for at
/// most the seconds of `--launchd-unload-secs` in `settings`. The daemon's start makes it on the
/// host's clock ([`host_clock`]).
pub fn unload_wait(settings: &Settings, clock: Arc<dyn Clock>) -> UnloadWait {
    UnloadWait {
        clock,
        bound_secs: settings.launchd_unload_secs,
    }
}

/// The host's clock: the kernel's monotonic clock, under the boot id of the system the daemon
/// was built for ([`host_boot_id`]).
pub fn host_clock() -> SystemClock {
    SystemClock::new(host_boot_id())
}

/// The boot id of a Mac: `kern.bootsessionuuid`.
#[cfg(target_os = "macos")]
pub fn host_boot_id() -> Box<dyn BootIdSource> {
    Box::new(hostkeeper_launchd::SysctlBootId)
}

/// The boot id of Linux: the kernel's `boot_id` file.
#[cfg(not(target_os = "macos"))]
pub fn host_boot_id() -> Box<dyn BootIdSource> {
    Box::new(hostkeeper_steps::ProcBootId::host())
}

/// The enrollment claims of a host of `kind`. On Linux (under systemd or OpenRC), the files of `linux` (the host's own:
/// [`LinuxClaims::host`]) and the BMC's MAC asked of `bmc` (the host's: [`DevIpmi::host`]), so a
/// host with a BMC claims its MAC and a host with none claims the rest; on macOS the serial and
/// the platform UUID that `ioreg` gives ([`MacClaims`]), and nothing of Linux's.
///
/// [`DevIpmi::host`]: crate::ipmi::DevIpmi::host
pub fn host_claims(
    kind: PlatformKind,
    linux: LinuxClaims,
    ioreg: Box<dyn Ioreg>,
    bmc: Arc<dyn Ipmi>,
) -> Box<dyn ClaimsSource> {
    match kind {
        PlatformKind::Linux | PlatformKind::Openrc => Box::new(linux.with_ipmi(bmc)),
        PlatformKind::Macos => Box::new(MacClaims::new(ioreg)),
    }
}

/// The managed preferences the enroller of a host of `kind` reads a nonce an earlier release's MDM
/// gave it from: `mac` on macOS (the host's: [`ManagedFile::host`]), and none on Linux, under systemd or
/// OpenRC, which has no managed preferences.
pub fn host_managed(kind: PlatformKind, mac: ManagedFile) -> Option<Box<dyn ManagedPreferences>> {
    match kind {
        PlatformKind::Linux | PlatformKind::Openrc => None,
        PlatformKind::Macos => Some(Box::new(mac)),
    }
}
