//! The Linux host prerequisites of [`crate::prerequisites`] (`crun`, `fuse3`, `ipmitool`,
//! `nftables`, `uidmap`, `xfsprogs`): each a package of the distribution's own archive, named by its
//! package, looked for with `dpkg-query` and installed with `apt-get`, as root, through a port for
//! each program and one for the file it looks at ([`FileCheck`]).
//!
//! **Look** ([`AptPackages::check`]): a host with no [`DPKG_QUERY`] has no apt to install from, and
//! the look fails saying so (an OpenRC host on Alpine Linux, a host of another distribution); the
//! group that names the package expects it. Otherwise `dpkg-query -W -f '${Status} ${Version}\n'
//! <package>`: exit 0 and a line whose status is `install ok installed` is the package present,
//! the rest of that line its version; exit 0 with no such line (a package removed with its
//! configuration kept, one half installed, one the archive knows but the host never installed) and
//! exit 1 (`dpkg-query` knows no such package) are the package absent; anything else is an error.
//!
//! **Install** ([`AptPackages::install`]): under the daemon's installer lock
//! ([`InstallerLock`], `installer.lock` beside the packages directory), taken without waiting, so
//! that it never runs beside a service's install: a lock held is a failure, and the next try comes
//! after the normal wait. Then `apt-get install --yes --no-install-recommends <package>` from the
//! host's own sources, from the package index the host has (no `apt-get update` is run here: the
//! maintenance look refreshes the index, and a package the index cannot give fails and is tried
//! again after the wait), run as a child of the daemon (so with the daemon's network: it fetches from
//! the distribution's archive) through `/usr/bin/env` with the environment of the maintenance
//! install ([`SCRIPTS_ENV`]), keeping the host's configuration files, its dpkg lock waited for by
//! `apt-get` itself for the daemon's `--package-lock-wait-secs`, and bounded by
//! [`INSTALL_DEADLINE`] plus that wait. A run that found the package manager's lock held
//! ([`lock_held`]) fails saying so, as any other failure, with the normal wait. Then the look, still under the lock, must find the package.
//! The package is not held: it is one more package the host's maintenance updates.
//!
//! An error names the step, its exit code and the first line of the program's standard error.

use std::path::{Path, PathBuf};
use std::time::Duration;

use hostkeeper_install::repository::InstallerLock;
use hostkeeper_launchd::{Launchctl, LaunchctlProcess};

use crate::login_account::{exit_failure, run};
use crate::maintenance_apt::{APT_GET, lock_held};
use crate::maintenance_linux::INSTALL_DEADLINE;
use crate::maintenance_linux::apt::{ENV, SCRIPTS_ENV};
use crate::xcode_clt::{FileCheck, HostFiles};

/// The tool that reads the installed packages.
pub const DPKG_QUERY: &str = "/usr/bin/dpkg-query";

/// The format of the look: one line for each installed instance of the package.
const QUERY_FORMAT: &str = "${Status} ${Version}\\n";

/// The status of a package that is installed whole.
const INSTALLED: &str = "install ok installed";

/// The longest `dpkg-query` runs.
pub const LOOK_DEADLINE: Duration = Duration::from_secs(60);

/// Why a package could not be looked for or installed: the step, and why it failed.
#[derive(Clone, Debug, PartialEq, Eq, thiserror::Error)]
#[error("{0}")]
pub struct AptPackageError(String);

fn fail<T>(reason: String) -> Result<T, AptPackageError> {
    Err(AptPackageError(reason))
}

/// What the packages are looked for and installed through.
pub struct AptPorts {
    /// `dpkg-query`, for the look.
    pub query: Box<dyn Launchctl>,
    /// `env`, which runs `apt-get install` with [`SCRIPTS_ENV`].
    pub install: Box<dyn Launchctl>,
    /// The files the look asks about ([`DPKG_QUERY`]).
    pub files: Box<dyn FileCheck>,
    /// The installer lock's file.
    pub lock: PathBuf,
    /// The seconds `apt-get` waits at most for the dpkg lock.
    pub lock_wait_secs: u64,
}

/// The distribution's packages of a Linux host, over a port for each program.
pub struct AptPackages {
    ports: AptPorts,
}

impl AptPackages {
    /// The steps over `ports`.
    #[must_use]
    pub fn new(ports: AptPorts) -> AptPackages {
        AptPackages { ports }
    }

    /// The steps over the host's own programs and files: [`DPKG_QUERY`] bounded by
    /// [`LOOK_DEADLINE`], and [`ENV`] running [`APT_GET`] bounded by [`INSTALL_DEADLINE`] plus
    /// `lock_wait_secs`, under the installer lock `lock`.
    #[must_use]
    pub fn at_host(lock: &Path, lock_wait_secs: u64) -> AptPackages {
        let install = INSTALL_DEADLINE.saturating_add(Duration::from_secs(lock_wait_secs));
        AptPackages::new(AptPorts {
            query: Box::new(LaunchctlProcess::new(Path::new(DPKG_QUERY), LOOK_DEADLINE)),
            install: Box::new(LaunchctlProcess::new(Path::new(ENV), install)),
            files: Box::new(HostFiles),
            lock: lock.to_path_buf(),
            lock_wait_secs,
        })
    }

    /// The version of `package` when it is installed, or `None` when it is not, as the module
    /// says.
    ///
    /// # Errors
    /// [`AptPackageError`] when the host has no `dpkg-query`, or it does not run or fails.
    pub fn check(&self, package: &str) -> Result<Option<String>, AptPackageError> {
        if !self.ports.files.is_file(Path::new(DPKG_QUERY)) {
            return fail(format!(
                "this host has no {DPKG_QUERY}: {package} is a package of the distribution's archive, installed with apt, and this host has no apt to install it with"
            ));
        }
        let output = run(
            &*self.ports.query,
            "dpkg-query -W",
            &["-W", "-f", QUERY_FORMAT, package],
        )
        .or_else(fail)?;
        match output.code {
            Some(0) => Ok(installed_version(&String::from_utf8_lossy(&output.stdout))),
            Some(1) => Ok(None),
            _ => fail(exit_failure("dpkg-query -W", &output, true)),
        }
    }

    /// Installs `package`, as the module says, and returns its version.
    ///
    /// # Errors
    /// [`AptPackageError`] when the installer lock is held or cannot be taken, `apt-get` does not
    /// run or fails, or the look after the install does not find the package.
    pub fn install(&self, package: &str) -> Result<String, AptPackageError> {
        let held = match InstallerLock::new(&self.ports.lock).try_hold() {
            Ok(Some(held)) => held,
            Ok(None) => {
                return fail(
                    "the installer lock is held: another install runs on the host".to_owned(),
                );
            }
            Err(error) => return fail(format!("the installer lock: {error}")),
        };
        let lock = format!("DPkg::Lock::Timeout={}", self.ports.lock_wait_secs);
        let mut args: Vec<&str> = SCRIPTS_ENV.to_vec();
        args.extend([
            APT_GET,
            "-o",
            lock.as_str(),
            "-o",
            "Dpkg::Options::=--force-confdef",
            "-o",
            "Dpkg::Options::=--force-confold",
            "-qq",
            "install",
            "--yes",
            "--no-install-recommends",
            package,
        ]);
        let output = run(&*self.ports.install, "apt-get install", &args).or_else(fail)?;
        if output.code != Some(0) {
            let failure = exit_failure("apt-get install", &output, true);
            if lock_held(output.code, &output.stderr_text()) {
                return fail(format!("the package manager's lock is held: {failure}"));
            }
            return fail(failure);
        }
        let found = self.check(package)?;
        drop(held);
        match found {
            Some(version) => Ok(version),
            None => fail(format!("{package} is not installed after apt-get install")),
        }
    }
}

/// The version of the first line of the look whose status is [`INSTALLED`], trimmed; `None` when
/// no line is.
fn installed_version(text: &str) -> Option<String> {
    text.lines().find_map(|line| {
        line.strip_prefix(INSTALLED)
            .filter(|rest| rest.is_empty() || rest.starts_with(' '))
            .map(|rest| rest.trim().to_owned())
    })
}

#[cfg(test)]
#[path = "apt_packages_tests.rs"]
mod tests;
