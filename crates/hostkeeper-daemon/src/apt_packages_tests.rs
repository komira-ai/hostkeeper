//! The tests of `apt_packages`: the look and the install over scripted `dpkg-query` and `env`
//! ports and a scripted disk; the arguments, the versions and the reasons are asserted by
//! equality.

use hostkeeper_launchd::{FakeLaunchctl, LaunchctlError, LaunchctlOutput};
use hostkeeper_testkit::Scratch;

use super::*;

const PATH_ENV: &str = "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";

fn scratch(name: &str) -> Scratch {
    let exe = std::env::current_exe().expect("the test binary");
    let target = exe.ancestors().nth(3).expect("the target directory");
    Scratch::under(&target.join("tmp"), name).expect("a scratch directory")
}

fn words(words: &[&str]) -> Vec<String> {
    words.iter().map(|word| (*word).to_owned()).collect()
}

/// The arguments of the look of `package`.
fn look(package: &str) -> Vec<String> {
    words(&["-W", "-f", "${Status} ${Version}\\n", package])
}

/// The arguments of the install of `package`, the dpkg lock waited for 300 seconds.
fn install_args(package: &str) -> Vec<String> {
    words(&[
        PATH_ENV,
        "DEBIAN_FRONTEND=noninteractive",
        "NEEDRESTART_SUSPEND=1",
        "NEEDRESTART_MODE=l",
        "/usr/bin/apt-get",
        "-o",
        "DPkg::Lock::Timeout=300",
        "-o",
        "Dpkg::Options::=--force-confdef",
        "-o",
        "Dpkg::Options::=--force-confold",
        "-qq",
        "install",
        "--yes",
        "--no-install-recommends",
        package,
    ])
}

/// A disk where `dpkg-query` is a file or is not.
struct Disk(bool);

impl FileCheck for Disk {
    fn is_file(&self, path: &Path) -> bool {
        self.0 && path == Path::new(DPKG_QUERY)
    }
}

/// The steps, the fakes behind them and the scratch directory of the lock.
struct Rig {
    packages: AptPackages,
    query: FakeLaunchctl,
    install: FakeLaunchctl,
    lock: PathBuf,
    _scratch: Scratch,
}

fn rig(name: &str) -> Rig {
    rig_with(name, true)
}

fn rig_with(name: &str, apt: bool) -> Rig {
    let scratch = scratch(name);
    let lock = scratch.path().join("installer.lock");
    let query = FakeLaunchctl::new();
    let install = FakeLaunchctl::new();
    Rig {
        packages: AptPackages::new(AptPorts {
            query: Box::new(query.clone()),
            install: Box::new(install.clone()),
            files: Box::new(Disk(apt)),
            lock: lock.clone(),
            lock_wait_secs: 300,
        }),
        query,
        install,
        lock,
        _scratch: scratch,
    }
}

fn reason<T: std::fmt::Debug>(result: Result<T, AptPackageError>) -> String {
    result.expect_err("a failure").to_string()
}

/// Proves the look runs `dpkg-query -W -f '${Status} ${Version}\n' <package>` and reads an
/// installed package's version from its line.
#[test]
fn the_look_reads_the_version_of_an_installed_package() {
    let rig = rig("apt-look-installed");
    rig.query.always(
        &look("crun"),
        Ok(LaunchctlOutput::success("install ok installed 1.14.1-1\n")),
    );
    assert_eq!(rig.packages.check("crun"), Ok(Some("1.14.1-1".to_owned())));
    assert_eq!(rig.query.calls(), [look("crun")]);
}

/// Proves every status but `install ok installed` is the package absent: removed with its
/// configuration kept, half installed, unpacked, known and never installed, no line at all, and a
/// status that only starts with the installed one; and that `dpkg-query` exiting 1 (no such
/// package) is the package absent too.
///
/// Catches: a package half installed or removed taken as present, so it is never installed.
#[test]
fn every_other_status_and_an_unknown_package_are_absent() {
    let rig = rig("apt-look-absent");
    for (index, text) in [
        "deinstall ok config-files 1.14.1-1\n",
        "install ok half-configured 1.14.1-1\n",
        "install ok unpacked 1.14.1-1\n",
        "unknown ok not-installed \n",
        "",
        "install ok installedx 1.0\n",
    ]
    .into_iter()
    .enumerate()
    {
        let package = format!("p{index}");
        rig.query
            .always(&look(&package), Ok(LaunchctlOutput::success(text)));
        assert_eq!(rig.packages.check(&package), Ok(None), "{text:?}");
    }
    rig.query.always(
        &look("crun"),
        Ok(LaunchctlOutput::exit(
            1,
            "dpkg-query: no packages found matching crun\n",
        )),
    );
    assert_eq!(rig.packages.check("crun"), Ok(None));
}

/// Proves a package installed for two architectures is present with the version of its first
/// installed line, and an installed line with no version is present with an empty one.
#[test]
fn the_first_installed_line_gives_the_version() {
    let rig = rig("apt-look-multiarch");
    rig.query.always(
        &look("fuse3"),
        Ok(LaunchctlOutput::success(
            "deinstall ok config-files 3.13.0-1\ninstall ok installed 3.14.0-1\ninstall ok installed 3.14.0-2\n",
        )),
    );
    assert_eq!(rig.packages.check("fuse3"), Ok(Some("3.14.0-1".to_owned())));
    rig.query.always(
        &look("uidmap"),
        Ok(LaunchctlOutput::success("install ok installed\n")),
    );
    assert_eq!(rig.packages.check("uidmap"), Ok(Some(String::new())));
}

/// Proves a host with no `dpkg-query` fails the look with a reason that says why, and runs no
/// program.
#[test]
fn a_host_without_dpkg_query_fails_the_look_naming_why() {
    let rig = rig_with("apt-look-no-apt", false);
    assert_eq!(
        reason(rig.packages.check("nftables")),
        "this host has no /usr/bin/dpkg-query: nftables is a package of the distribution's archive, installed with apt, and this host has no apt to install it with"
    );
    assert!(rig.query.calls().is_empty());
}

/// Proves a look that exits with another code fails with the step, the code and the first line of
/// its standard error; one that cannot start, or runs past its deadline, fails saying so.
#[test]
fn a_look_that_fails_says_how() {
    let rig = rig("apt-look-fails");
    rig.query.then(
        &look("crun"),
        Ok(LaunchctlOutput::exit(2, "dpkg-query: error: bad\nmore\n")),
    );
    rig.query.then(
        &look("crun"),
        Err(LaunchctlError::Spawn {
            args: String::new(),
            why: "Permission denied (os error 13)".to_owned(),
        }),
    );
    rig.query.then(
        &look("crun"),
        Err(LaunchctlError::TimedOut {
            args: String::new(),
        }),
    );
    rig.query.then(
        &look("crun"),
        Ok(LaunchctlOutput {
            code: None,
            stdout: Vec::new(),
            stderr: Vec::new(),
        }),
    );
    let reasons: Vec<String> = (0..4).map(|_| reason(rig.packages.check("crun"))).collect();
    assert_eq!(
        reasons,
        [
            "dpkg-query -W failed with exit code 2: dpkg-query: error: bad",
            "dpkg-query -W could not be run: Permission denied (os error 13)",
            "dpkg-query -W did not finish within its deadline",
            "dpkg-query -W was ended by a signal",
        ]
    );
}

/// Proves the install runs `apt-get install --yes --no-install-recommends <package>` through `env`
/// with the maintenance install's environment, keeping the host's configuration files and waiting
/// for the dpkg lock as the daemon's flag says, then looks again and returns the version found;
/// and that the installer lock is free again after it.
#[test]
fn the_install_runs_apt_get_with_exactly_its_arguments_and_looks_again() {
    let rig = rig("apt-install");
    rig.install
        .always(&install_args("ipmitool"), Ok(LaunchctlOutput::success("")));
    rig.query.always(
        &look("ipmitool"),
        Ok(LaunchctlOutput::success("install ok installed 1.8.19-7\n")),
    );
    assert_eq!(rig.packages.install("ipmitool"), Ok("1.8.19-7".to_owned()));
    assert_eq!(rig.install.calls(), [install_args("ipmitool")]);
    assert_eq!(rig.query.calls(), [look("ipmitool")]);
    let free = InstallerLock::new(&rig.lock)
        .try_hold()
        .expect("the lock opens");
    assert!(free.is_some(), "the lock is let go after the install");
}

/// Proves the dpkg lock wait the install passes is the daemon's own: 0 seconds gives
/// `DPkg::Lock::Timeout=0`.
#[test]
fn the_install_passes_the_lock_wait_it_was_given() {
    let scratch = scratch("apt-install-wait");
    let install = FakeLaunchctl::new();
    let packages = AptPackages::new(AptPorts {
        query: Box::new(FakeLaunchctl::new()),
        install: Box::new(install.clone()),
        files: Box::new(Disk(true)),
        lock: scratch.path().join("installer.lock"),
        lock_wait_secs: 0,
    });
    let _ = packages.install("crun");
    let calls = install.calls();
    assert_eq!(calls.len(), 1);
    assert_eq!(calls[0][6], "DPkg::Lock::Timeout=0");
}

/// Proves an install whose `apt-get` cannot start, or fails, gives the step's reason and runs no
/// look after it; one that found the package manager's lock held says so first.
#[test]
fn an_install_that_fails_says_why() {
    let rig = rig("apt-install-fails");
    let args = install_args("crun");
    rig.install.then(
        &args,
        Err(LaunchctlError::TimedOut {
            args: String::new(),
        }),
    );
    rig.install.then(
        &args,
        Ok(LaunchctlOutput::exit(
            100,
            "E: Unable to locate package crun\n",
        )),
    );
    rig.install.then(
        &args,
        Ok(LaunchctlOutput::exit(
            100,
            "E: Could not get lock /var/lib/dpkg/lock-frontend. It is held by process 7 (apt)\n",
        )),
    );
    let reasons: Vec<String> = (0..3)
        .map(|_| reason(rig.packages.install("crun")))
        .collect();
    assert_eq!(
        reasons,
        [
            "apt-get install did not finish within its deadline",
            "apt-get install failed with exit code 100: E: Unable to locate package crun",
            "the package manager's lock is held: apt-get install failed with exit code 100: E: Could not get lock /var/lib/dpkg/lock-frontend. It is held by process 7 (apt)",
        ]
    );
    assert!(rig.query.calls().is_empty());
}

/// Proves an installer lock held by another install fails the install at once, with no program
/// run, and a lock file that cannot be opened fails it saying so.
#[test]
fn an_installer_lock_that_is_held_or_cannot_be_opened_installs_nothing() {
    let rig = rig("apt-install-locked");
    let held = InstallerLock::new(&rig.lock)
        .hold()
        .expect("the lock is taken");
    assert_eq!(
        reason(rig.packages.install("crun")),
        "the installer lock is held: another install runs on the host"
    );
    drop(held);
    assert!(rig.install.calls().is_empty());

    let scratch = scratch("apt-install-no-lock");
    let packages = AptPackages::new(AptPorts {
        query: Box::new(FakeLaunchctl::new()),
        install: Box::new(FakeLaunchctl::new()),
        files: Box::new(Disk(true)),
        lock: scratch.path().join("missing").join("installer.lock"),
        lock_wait_secs: 300,
    });
    let why = reason(packages.install("crun"));
    assert!(why.starts_with("the installer lock: "), "{why}");
}

/// Proves an install that exits 0 after which the look finds no package, or fails, is a failure.
#[test]
fn an_install_the_look_does_not_confirm_is_a_failure() {
    let rig = rig("apt-install-unconfirmed");
    rig.install
        .always(&install_args("crun"), Ok(LaunchctlOutput::success("")));
    rig.query.then(
        &look("crun"),
        Ok(LaunchctlOutput::exit(
            1,
            "dpkg-query: no packages found matching crun\n",
        )),
    );
    rig.query.then(
        &look("crun"),
        Ok(LaunchctlOutput::exit(2, "dpkg-query: error: broken\n")),
    );
    assert_eq!(
        reason(rig.packages.install("crun")),
        "crun is not installed after apt-get install"
    );
    assert_eq!(
        reason(rig.packages.install("crun")),
        "dpkg-query -W failed with exit code 2: dpkg-query: error: broken"
    );
}

/// Proves the host's steps are built over the host's programs without running any.
#[test]
fn the_hosts_steps_are_built_without_running_anything() {
    let scratch = scratch("apt-at-host");
    let lock = scratch.path().join("installer.lock");
    let packages = AptPackages::at_host(&lock, 300);
    assert_eq!(packages.ports.lock, lock);
    assert_eq!(packages.ports.lock_wait_secs, 300);
    assert!(!lock.exists());
}
