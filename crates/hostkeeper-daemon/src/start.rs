//! Start-up and serving (design sections 4.1 and 6.5).
//!
//! [`startup`] does, in this order: load the daemon config (a config that fails to load stops the
//! daemon with an error naming the key, and nothing on the host changes: no directory, no lock
//! file); take the exclusive lock on `<state-dir>/lock`, held for the daemon's life (a second
//! daemon on the same state directory gets [`StartError::Locked`]); remove the registration
//! socket kbf's agent may have left ([`Settings::kbf_run_dir`]), before any unit is touched;
//! give the package directories an earlier release left otherwise the modes of the store's
//! layout ([`crate::package_dirs`]), before anything is staged; [`settle_self_update`]; the `activate` of hostkeeper's own package that its new binary owes,
//! retried every minute by a thread of its own while it defers, and the adoption of the package
//! the host was set up with ([`crate::own_package`]); [`remove_dangling_unit_links`];
//! [`before_records`], [`boot_pass`] and
//! [`delete_archive_versions`]; and [`after_boot`]. [`serve`]
//! then starts the enrollment and heartbeat loops ([`crate::links`]) and runs them until the
//! daemon is asked to exit for its own update ([`crate::selfupdate::Restart`]), or, through
//! [`serve_until`], until its SIGTERM ([`crate::terminate`]), after which the clean-shutdown marker
//! is judged ([`crate::host_health`]).
//!
//! The daemon serves nothing on the host: it binds no socket and listens on no port. What it
//! does is seen through the coordinator (`hk hosts get`), and orders reach it only in a
//! heartbeat's answer (docs/design/two-programs.md, section 1).
//!
//! [`settle_self_update`] settles the update of hostkeeper itself that waits for this start
//! (design section 6.6), before any step record is read by the boot pass: the new binary
//! confirms it, any other records it failed.
//!
//! [`before_records`], [`boot_pass`], [`delete_archive_versions`] and [`after_boot`] are the boot
//! work of design section 6.5. [`before_records`] removes what a crashed stage left, for every
//! service directory of the packages directory; a sweep that fails is an alert and does not stop
//! the start. [`boot_pass`] reads the step records against the boot id, runs each unfinished
//! update to its verdict and restarts the watchers ([`crate::boot`]).
//! [`delete_archive_versions`] deletes the archive version a native service left as `previous`
//! ([`crate::archive_versions`]), what it did being in [`BootReport::archive_versions`].
//! [`after_boot`] runs the manifest's `boot` steps, then sends the readiness notice. No loop
//! starts before [`startup`] has returned, so no order is taken while the boot work runs.

use std::fs::{File, OpenOptions};
use std::io::{self, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Weak};

use hostkeeper_config::daemon::{ConfigError, DaemonConfig};
use hostkeeper_config::manifest::{BadHostkeeperVersion, HostkeeperVersion};
use hostkeeper_install::macos_pkg::signers::SignersError;
use hostkeeper_install::repository::config::RepositoriesError;
use hostkeeper_install::version::HostFs;
use hostkeeper_observe::unlink_stale_registration_socket;
use hostkeeper_package::stores::StoresError;

use crate::boot::{ALERT_START, BootError, BootReport, Stage};
use crate::executor::{Daemon, Dirs, Ports};
use crate::files;
use crate::installed;
use crate::links::Links;
use crate::mac_config::MacConfigError;
use crate::mac_files::MacFilesError;
use crate::maintenance_run::Driven;
use crate::notify::{NoNotifier, ReadyNotifier};
use crate::own_package::{self, OwnActivate};
use crate::terminate::Terminated;

/// The lock file in the state directory.
pub const LOCK_FILE: &str = "lock";

/// The directory of kbf's agent under the run directory.
const KBF_RUN_DIR: &str = "updater";

/// The exit status of a daemon that could not start or serve for any reason but these below.
pub const EXIT_FAILED: u8 = 1;
/// The exit status of a daemon whose config failed to load (`2` is a usage error).
pub const EXIT_CONFIG: u8 = 3;
/// The exit status of a daemon that found another daemon holding the state directory.
pub const EXIT_LOCKED: u8 = 4;

/// Where the daemon reads and keeps things, from its flags.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Settings {
    /// The daemon config.
    pub config: PathBuf,
    pub state_dir: PathBuf,
    pub packages_dir: PathBuf,
    /// The host's facts file (`--facts-file`).
    pub facts_file: PathBuf,
    /// The run directory, the host platform's (`hostkeeper_launchd::Platform`'s `run_dir`):
    /// `/run` on Linux, `/var/run` on macOS.
    pub run_dir: PathBuf,
    /// The account the daemon config must be owned by: root (0) on a host.
    pub trusted_uid: u32,
    /// The seconds a step of the repository installer waits for the package manager's lock
    /// (`--package-lock-wait-secs`).
    pub package_lock_wait_secs: u64,
    /// How many versions of a service a prune keeps besides `current`, `previous`, the pin and
    /// what the records use (`--keep-versions`).
    pub keep_versions: u64,
    /// The seconds a stop of a launchd job waits at most for launchd to unload it
    /// (`--launchd-unload-secs`); a Linux host does not read it.
    pub launchd_unload_secs: u64,
}

impl Settings {
    /// The run directory kbf's agent kept its registration socket in: `updater` in the run
    /// directory (`/run/updater` on Linux), where the admin socket's directory of an older daemon
    /// put it beside `/run/hostkeeper`.
    pub fn kbf_run_dir(&self) -> PathBuf {
        self.run_dir.join(KBF_RUN_DIR)
    }
}

/// Why the daemon could not start or serve.
#[derive(Debug, thiserror::Error)]
pub enum StartError {
    /// The daemon config did not load; the error names the key or the file.
    #[error("{}: {source}", path.display())]
    Config {
        path: PathBuf,
        #[source]
        source: ConfigError,
    },
    /// A Mac's daemon config is not there and could not be written from the managed
    /// preferences ([`crate::mac_config::at_start`]).
    #[error("the daemon config is not made from the managed preferences: {0}")]
    MacConfig(#[from] MacConfigError),
    /// A Mac's stores file or macos-pkg signers file could not be written from its managed
    /// preferences ([`crate::mac_files`]); the error names the managed file and the reason.
    #[error("a file is not made from the managed preferences: {0}")]
    MacFiles(#[from] MacFilesError),
    /// The host's `stores.toml` is not sound; the error names the file and, in its text, the store
    /// and the rule it breaks (never a credential).
    #[error("{}: {source}", path.display())]
    Stores {
        path: PathBuf,
        #[source]
        source: StoresError,
    },
    /// The Mac's `macos-pkg.toml` is not sound; the error names the file and the rule it breaks.
    #[error("{}: {source}", path.display())]
    MacosPkg {
        path: PathBuf,
        #[source]
        source: SignersError,
    },
    /// The host's repository configuration directory is not sound; the error names the file and
    /// the rule it breaks.
    #[error("{}: {source}", path.display())]
    Repositories {
        path: PathBuf,
        #[source]
        source: RepositoriesError,
    },
    /// Another daemon holds the state directory, or its lock cannot be taken.
    #[error("another daemon holds {}, or its lock cannot be taken: {source}", path.display())]
    Locked {
        path: PathBuf,
        #[source]
        source: io::Error,
    },
    #[error("{}: {source}", path.display())]
    Io {
        path: PathBuf,
        #[source]
        source: io::Error,
    },
    #[error("the async runtime could not be made: {0}")]
    Runtime(io::Error),
    #[error("this daemon's own version is not major.minor.patch: {0}")]
    OwnVersion(#[from] BadHostkeeperVersion),
    /// The start pass could not list the step records.
    #[error("the start pass could not run: {0}")]
    Boot(#[from] BootError),
    /// `--notify-systemd` was given, and the service manager named no notify socket.
    #[error(
        "--notify-systemd was given, but no notify socket was set for the daemon (NOTIFY_SOCKET)"
    )]
    NoNotifySocket,
    /// The host's platform has no adapters in this build: a macOS daemon is a build for macOS.
    #[error("this build of hostkeeper has no adapters for {platform}")]
    NoAdapters { platform: &'static str },
}

impl StartError {
    /// The exit status of the daemon for this error.
    pub fn exit_code(&self) -> u8 {
        match self {
            StartError::Config { .. }
            | StartError::MacConfig(_)
            | StartError::MacFiles(_)
            | StartError::Stores { .. }
            | StartError::MacosPkg { .. }
            | StartError::Repositories { .. } => EXIT_CONFIG,
            StartError::Locked { .. } => EXIT_LOCKED,
            StartError::Io { .. }
            | StartError::Runtime(_)
            | StartError::OwnVersion(_)
            | StartError::Boot(_)
            | StartError::NoNotifySocket
            | StartError::NoAdapters { .. } => EXIT_FAILED,
        }
    }
}

fn io_at(path: &Path) -> impl Fn(io::Error) -> StartError + '_ {
    move |source| StartError::Io {
        path: path.to_path_buf(),
        source,
    }
}

/// A daemon that started: its lock is held and its boot work is over.
pub struct Started {
    daemon: Arc<Daemon>,
    report: BootReport,
    /// The thread that resumes the maintenance turn the run record holds, until it is joined.
    maintenance: Option<std::thread::JoinHandle<Option<Driven>>>,
    /// Held while the daemon lives: one daemon per state directory.
    _lock: File,
}

impl Started {
    pub fn daemon(&self) -> &Arc<Daemon> {
        &self.daemon
    }

    /// Waits for the resume of the maintenance turn the start began ([`Daemon::resume_maintenance`])
    /// to stop: the turn ended, waits for a reboot, or could not go on. `None` when there was no
    /// turn to resume, or it was joined before.
    pub fn join_maintenance(&mut self) -> Option<Driven> {
        self.maintenance
            .take()
            .and_then(|thread| thread.join().ok())
            .flatten()
    }

    /// What the boot work did.
    pub fn boot_report(&self) -> &BootReport {
        &self.report
    }
}

/// Takes the exclusive lock of the state directory, made mode 0700 when it is missing, and writes
/// this process's pid in its file, which `hostkeeper activate` names when the lock is held
/// ([`crate::local`]). The lock is the kernel's: it goes with the process that held it.
pub(crate) fn lock_state_dir(state_dir: &Path) -> Result<File, StartError> {
    files::make_private(state_dir).map_err(io_at(state_dir))?;
    let path = state_dir.join(LOCK_FILE);
    let file = OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW)
        .open(&path)
        .map_err(io_at(&path))?;
    file.try_lock().map_err(|e| StartError::Locked {
        path: path.clone(),
        source: io::Error::from(e),
    })?;
    file.set_len(0)
        .and_then(|()| (&file).write_all(format!("{}\n", std::process::id()).as_bytes()))
        .map_err(io_at(&path))?;
    Ok(file)
}

/// Loads the daemon config of `settings`: owned by `trusted_uid`, an error naming the key or the
/// file otherwise.
pub fn load_config(settings: &Settings) -> Result<DaemonConfig, StartError> {
    DaemonConfig::load(&settings.config, settings.trusted_uid).map_err(|source| {
        StartError::Config {
            path: settings.config.clone(),
            source,
        }
    })
}

/// Starts the daemon: the config, the lock, the boot work. `own_version` is
/// the daemon's own, which a manifest's `min_hostkeeper` is compared with. Nobody is told it is
/// ready ([`NoNotifier`]).
pub fn startup(
    settings: &Settings,
    ports: Ports,
    own_version: HostkeeperVersion,
) -> Result<Started, StartError> {
    startup_notifying(settings, ports, own_version, &NoNotifier)
}

/// [`startup`], telling `notifier` the daemon is ready once the boot work is over.
pub fn startup_notifying(
    settings: &Settings,
    ports: Ports,
    own_version: HostkeeperVersion,
    notifier: &dyn ReadyNotifier,
) -> Result<Started, StartError> {
    let config = load_config(settings)?;
    let lock = lock_state_dir(&settings.state_dir)?;
    let mut report = BootReport::default();
    unlink_stale_registration_socket(&settings.kbf_run_dir()).map_err(|e| StartError::Io {
        path: e.path,
        source: e.source,
    })?;
    report.stages.push(Stage::UnlinkRegistrationSocket);
    let dirs = Dirs {
        state: settings.state_dir.clone(),
        packages: settings.packages_dir.clone(),
        facts: settings.facts_file.clone(),
    };
    let daemon = Arc::new(
        Daemon::new(config, dirs, ports, own_version).keeping_versions(settings.keep_versions),
    );
    report.own_job = daemon.ctx().check_own_job();
    report.package_dirs = crate::package_dirs::set(daemon.ctx());
    daemon.clear_policy_rc_d(&mut report);
    settle_self_update(&daemon, &mut report);
    activate_own_package(&daemon, &mut report);
    adopt_own_package(&daemon, &mut report);
    remove_dangling_unit_links(&daemon, &mut report);
    before_records(&daemon, &mut report);
    boot_pass(&daemon, &mut report)?;
    delete_archive_versions(&daemon, &mut report);
    after_boot(&daemon, &mut report, notifier);
    let maintenance = Some(resume_maintenance(&daemon));
    Ok(Started {
        daemon,
        report,
        maintenance,
        _lock: lock,
    })
}

/// The maintenance turn the run record holds, resumed from where it stands on a thread of its
/// own ([`Daemon::resume_maintenance`]) when it has not ended: after a crash, a reboot or a
/// restart as a newer release. The start does not wait for it ([`Started::join_maintenance`]
/// does).
fn resume_maintenance(daemon: &Arc<Daemon>) -> std::thread::JoinHandle<Option<Driven>> {
    let daemon = Arc::clone(daemon);
    std::thread::spawn(move || daemon.resume_maintenance())
}

/// The update of hostkeeper itself that waits for the restart, settled by this binary
/// ([`Daemon::settle_self_update`]); one that cannot be settled is an alert, and the start goes
/// on: the record keeps waiting, and the boot pass leaves it alone.
fn settle_self_update(daemon: &Daemon, report: &mut BootReport) {
    let settled = daemon
        .settle_self_update()
        .map_err(|error| error.to_string());
    if let Err(error) = &settled {
        daemon
            .ctx()
            .alert(crate::selfupdate::ALERT_SELF_UPDATE, error);
    }
    report.self_update = Some(settled);
}

/// After the settlement: the `activate` of hostkeeper's own package that its new binary owes
/// ([`Daemon::activate_own_package`]); one that defers is tried again every
/// [`own_package::DEFER_SECS`] of the daemon's clock, by a thread of its own, until it ends or
/// the daemon is gone. The start goes on either way.
fn activate_own_package(daemon: &Arc<Daemon>, report: &mut BootReport) {
    report.own_activate = daemon.activate_own_package();
    if let Some(OwnActivate::Deferred { .. }) = report.own_activate {
        let weak = Arc::downgrade(daemon);
        let clock = Arc::clone(&daemon.ctx().clock);
        // Detached: it ends once the `activate` ended, or at its next try after the daemon is
        // gone.
        drop(std::thread::spawn(move || {
            retry_own_activate(&weak, &*clock)
        }));
    }
}

/// Tries the `activate` of hostkeeper's own package again every [`own_package::DEFER_SECS`] of
/// `clock` while it defers; ends once it ended, nothing waits for it, or the daemon is gone.
pub fn retry_own_activate(daemon: &Weak<Daemon>, clock: &dyn hostkeeper_steps::Clock) {
    loop {
        clock.sleep_secs(own_package::DEFER_SECS);
        let Some(daemon) = daemon.upgrade() else {
            return;
        };
        if !matches!(
            daemon.activate_own_package(),
            Some(OwnActivate::Deferred { .. })
        ) {
            return;
        }
    }
}

/// The adoption of the package of hostkeeper the host was set up with (docs/design/
/// packages-native.md, section 10.4); one that cannot be done is an alert, and the start goes
/// on.
fn adopt_own_package(daemon: &Daemon, report: &mut BootReport) {
    let adopted = own_package::adopt(daemon.ctx());
    if let Err(error) = &adopted {
        daemon.ctx().alert(
            own_package::ALERT_OWN_PACKAGE,
            &format!("the package of hostkeeper was not adopted: {error}"),
        );
    }
    report.adopted = Some(adopted);
}

/// Before the step records are read: remove what a crashed stage left under each service
/// directory of the packages directory. A sweep that fails is an alert and does not stop the
/// start.
pub fn before_records(daemon: &Daemon, report: &mut BootReport) {
    let ctx = daemon.ctx();
    report.stages.push(Stage::BeforeRecords);
    let services = installed::service_dirs(&ctx.dirs.packages).unwrap_or_else(|error| {
        ctx.alert(
            ALERT_START,
            &format!("the package directory cannot be listed, so no leftover is removed: {error}"),
        );
        Default::default()
    });
    if services.is_empty() {
        return;
    }
    let ports = &ctx.repository_ports;
    let packages = match HostFs::open(&ports.packages_dir, ports.owner) {
        Ok(packages) => packages,
        Err(error) => {
            ctx.alert(
                ALERT_START,
                &format!(
                    "the package directory cannot be opened, so no leftover is removed: {error}"
                ),
            );
            return;
        }
    };
    for service in services.into_values() {
        // The staging directories a stage left, then the `.fetch-*` files a fetch of a `.pkg`
        // (or an earlier release's fetch) left.
        let swept = hostkeeper_install::version::remove_orphans(&service, &packages)
            .map_err(|error| error.to_string())
            .and_then(|()| {
                hostkeeper_package::remove_orphan_fetches(&ports.packages_dir, &service)
                    .map_err(|error| error.to_string())
            });
        if let Err(error) = swept {
            ctx.alert(ALERT_START, &format!("service={service}: {error}"));
        }
    }
}

/// The step records against the boot id, each unfinished update run to its verdict, and the
/// watchers restarted (design section 6.5, [`Daemon::boot_pass`]).
fn boot_pass(daemon: &Daemon, report: &mut BootReport) -> Result<(), StartError> {
    Ok(daemon.boot_pass_into(report, &|_| false)?)
}

/// After the `activate` of hostkeeper's own package and its adoption, before the boot pass
/// starts any unit: the dangling unit links an earlier move left removed
/// ([`crate::unit_links::repair`]), what it removed recorded in `report`. A repair that fails
/// is an alert and the start goes on.
fn remove_dangling_unit_links(daemon: &Daemon, report: &mut BootReport) {
    report.unit_links = crate::unit_links::repair(daemon.ctx());
}

/// After the boot pass: the archive version a native service left as `previous` deleted
/// ([`crate::archive_versions::sweep`]), what it did recorded in `report`. A deletion that
/// fails is an alert and the start goes on.
fn delete_archive_versions(daemon: &Daemon, report: &mut BootReport) {
    report.archive_versions = crate::archive_versions::sweep(daemon.ctx());
}

/// After the boot pass: the manifest's `boot` step of each service, then the readiness notice
/// (design section 6.5, [`Daemon::after_boot`]).
fn after_boot(daemon: &Daemon, report: &mut BootReport, notifier: &dyn ReadyNotifier) {
    daemon.after_boot(report, notifier);
}

/// Serves a started daemon, holding its lock: starts its enrollment and heartbeat loops
/// ([`Links::start`], the enrollment loop first) and returns once the daemon is asked to exit for
/// its own update: then the loops are told to stop, and the binary exits with status 0. The
/// readiness notice was sent by [`startup_notifying`], so neither loop starts before the boot
/// work is over (design section 6.5).
pub async fn serve(started: Started, links: Links) {
    serve_until(started, links, Box::pin(std::future::pending())).await;
}

/// [`serve`], which also returns at `terminated` (the daemon's SIGTERM,
/// [`crate::terminate::sigterm`]): then, before the loops are told to stop, the clean-shutdown
/// marker is judged ([`crate::host_health::HealthKeeper::stopping`], when the links hold a
/// keeper), and the binary exits with status 0 as at its own update.
pub async fn serve_until(started: Started, links: Links, terminated: Terminated) {
    let stop = links.stop.clone();
    let health = links.health.clone();
    links.start(&started.daemon);
    // `started._lock` stays held until this returns.
    tokio::select! {
        () = started.daemon.ctx().restart().wait() => {}
        () = terminated => {
            if let Some(health) = &health {
                health.stopping();
            }
        }
    }
    stop.stop();
}
