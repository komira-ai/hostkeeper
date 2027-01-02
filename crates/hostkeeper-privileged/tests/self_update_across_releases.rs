#![cfg(feature = "privileged")]
//! hostkeeper's update of itself across releases, as root, from the published release that
//! `previous-release.toml` pins to this build, under the real systemd of a hosted runner
//! (`.github/workflows/privileged.yml`'s job `privileged`, and pr-device.yml's copy of it on a pull
//! request).
//!
//! The rig (`across`, on the end-to-end rig of `e2e`) runs the released daemon as the host's
//! daemon and the real coordinator in process ordering hostkeeper.
//!
//! **hostkeeper is a native package**, as a release from A24 on is ordered
//! (docs/design/packages-native.md, sections 10.5 and 10.6; item A24): the host holds hostkeeper's
//! `.deb` of the released version (`across::Rig::installed`: installed with `dpkg -i`, which runs
//! the shipped `postinst`, the daemon's start adopting it: held, and recorded as installed by
//! `apt`), this build's `.deb`s are in a signed apt repository on loopback, and the coordinator
//! orders each version by targets alone (`across::Rig::order`): the one `apt` entry of
//! `release targets`, no release index, no index digest. The released daemon stages the version
//! from the repository, hands over to the binary of its tree and exits; this build's start
//! confirms itself and installs the `.deb` (`apt-get install hostkeeper=<V>`), holds it and
//! records it. The evidence of the native path is the host's: dpkg's version and hold, the unit
//! the `.deb` installs, the version directory's sealed `target.json` and `tree/`, and
//! `placed.json` (`across::Rig::assert_native`).
//!
//! Each test starts from the released daemon converged on its own version's package
//! (`across::Rig::installed`). The released daemon updates by the hand-over, so it leaves no
//! fallback unit, drop-in or job and no start log.
//! What each proves:
//! - the released daemon updates to this build by the hand-over (it stages the new binary, links
//!   `next` and exits; the unit or job starts it again, and it execs `next`); this build's own
//!   start finishes the switch, settles the update `Succeeded`, reports it, and the coordinator
//!   reads the host converged on it, through the native path (`.deb` installed and held,
//!   `/usr/bin/hostkeeper` replaced only after the new binary confirmed);
//! - this build made to fail its start is fallen back from by the released binary's hand-over:
//!   the released binary execs it three times, then settles the update `Failed`,
//!   `self_update_fallback`, lists the version bad, removes `next` and keeps `current` and
//!   `previous` as they were, and its heartbeat reports that verdict; the package is still the
//!   released `.deb`, held and recorded, with `/usr/bin/hostkeeper` the released binary;
//! - this build, once the released daemon updated to it, updates to itself under a newer version
//!   name by the hand-over: it stages the new binary and links `next`, `current` is moved only by
//!   the new binary's own start; both updates take the native path, the second by this build;
//! - the released binary, put back by an operator on a host this build updated twice (stopped,
//!   `current` pointed at the released binary, started), starts on the packages this build staged
//!   through an entry, hostkeeper's own sealed version with its binary (`tree/usr/bin/hostkeeper`
//!   of the `.deb`), the package the host holds (dpkg's version and hold, the `.deb`'s unit,
//!   `placed.json`'s record of `apt`) and the record that says that update `Succeeded`: it
//!   reports itself, leaves them as they are, and updates the host again;
//! - the released binary started on a host that also holds versions of another installer than
//!   `hostkeeper-archive` (a `target.json`, an `artifact` and a `tree/`, as a later daemon stages
//!   them), sealed and not sealed, runs on, reports itself and hostkeeper, updates the host to
//!   this build, which starts on them too, and leaves those versions byte for byte as they were;
//! - the released binary started on a binary directory whose `previous` is a runnable directory
//!   version (a program and its `lib/`, as a rollback from a release built so leaves it) runs
//!   on, reports itself and updates the host to this build, and neither touches that version;
//! - a service an earlier release installed from hostkeeper's archive, whose unit runs its program
//!   from its version in the packages directory as its own user (`DynamicUser=yes`, as
//!   `hello@.service` did), and which cannot start while a release before this build keeps that
//!   version closed to root (`status=203/EXEC`), runs again once this build starts: the start
//!   gives the packages and service directories 0711 and the archive version 0555 and starts the
//!   unit the archive enabled, which runs as a user that is not root; another user runs the program
//!   too; and nothing below hostkeeper's own versions, which hold the `.deb` they were installed
//!   from, can be read by another user.
//!
//! The mixed cases of the design stop at hostkeeper's own release: the rig's coordinator manages
//! one service, so rolling back to and uninstalling a second service's archive version with the
//! released binary is not run here (a service the rig cannot order is only laid down, in the last
//! test).
//!
//! A pinned tarball that is missing or differs from the pin fails every test by name before the
//! host is touched (`across::released_binary`). Every wait is a bounded count of tries of an
//! explicit state; nothing is asserted about time.

mod across;
mod e2e;
#[path = "shared/other_user.rs"]
mod other_user;

use std::fs;
use std::os::unix::fs::{PermissionsExt, symlink};
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

use across::{Build, Built, FALLBACK_REASON, HK, NAMED, Rig, newer};
use hostkeeper_hook::{Class, Phase, Verdict};
use hostkeeper_steps::record::{Record, State};
use hostkeeper_steps::{Layout, Seal, tree_digest};

/// The record of an update to `version` that ended with `verdict` and `reason`, and waits for
/// nothing.
fn assert_finished(rec: &Record, version: &str, verdict: Verdict, reason: Option<&str>) {
    assert_eq!(rec.target_version, version, "{rec:?}");
    assert_eq!(
        rec.state,
        State::Finished {
            verdict,
            reason: reason.map(str::to_owned),
        },
        "{rec:?}"
    );
    assert_eq!(rec.progress.awaiting_restart, None, "{rec:?}");
}

fn succeeded() -> Verdict {
    Verdict::Succeeded {
        promotion_pending: false,
    }
}

/// The binary of a version of hostkeeper in its version directory of the packages directory,
/// relative to it: the `.deb`'s `/usr/bin/hostkeeper` in the tree the installer extracted.
const STAGED_BINARY: &str = hostkeeper_daemon::selfupdate::APT_RELEASE_BINARY;

/// Checks that the released daemon took the order for `built` the way it takes an order of its
/// installer: the native path, the `.deb` of `built` installed, held, staged and recorded through
/// its `apt` entry ([`Rig::assert_native`]).
fn assert_released_took(rig: &Rig, built: &Built) {
    rig.assert_native(built, Build::This);
}

/// Checks that this build took the order for `built` through its entry: the native path, as for
/// [`assert_released_took`]: the entry's `.deb` is installed, held, staged and recorded by this
/// build.
fn assert_this_build_took(rig: &Rig, built: &Built) {
    rig.assert_native(built, Build::This);
}

/// Updates the rig's host to this build at `version` and checks that the update went through as
/// a self-update does: the coordinator reads the host converged on it, the daemon's process runs
/// the binary directory's file of `version`, `current` names it, `previous` names `from` and
/// `next` is gone, the step record says `Succeeded`, and the host reported the update `Succeeded`
/// with its order. Gives the package it published.
fn update_to_this_build(rig: &Rig, from: &str, version: &str) -> Built {
    let built = rig.publish(version, Build::This);
    rig.order(&built);
    rig.wait_converged(version);
    rig.wait_running(version);
    assert_eq!(
        rig.links(),
        (Some(version.to_owned()), Some(from.to_owned())),
        "{}",
        rig.host.logs()
    );
    assert_eq!(rig.layout().next().expect("next"), None);
    let rec = rig.settled(version);
    assert_finished(&rec, version, succeeded(), None);
    let update = rig.wait_reported(version, "OUTCOME_SUCCEEDED");
    assert!(update["orderId"].is_string(), "{update}");
    built
}

/// Catches a release of this build that a daemon of the pinned release cannot update to: a hook
/// it cannot run, a package it refuses, a new binary that does not start under
/// the old daemon's hand-over, or a settlement or report the coordinator does not read as
/// converged. The released daemon, converged on its own version, is ordered this build's next
/// version; the host converges on it, the unit or job runs it, the binary directory names it
/// `current` and the release `previous`, and the update is `Succeeded`.
/// The set is by targets alone, the one `apt` entry of this build's `.deb` and no index: the
/// released daemon stages the `.deb` from the repository, and the host ends holding it at the new
/// version with `/usr/bin/hostkeeper` this build's.
#[test]
fn the_released_daemon_updates_to_this_build_and_this_build_settles_it_succeeded() {
    let rig = Rig::installed("x1upd");
    let released = rig.released.clone();
    rig.wait_running(&released);
    assert_eq!(rig.links(), (Some(released.clone()), None));
    let built = update_to_this_build(&rig, &released, &newer(&released, 1));
    assert_released_took(&rig, &built);
}

/// Catches a release of this build that cannot start leaving the host without a daemon, or
/// fallen back from by anything but the released binary's hand-over: the released daemon is
/// ordered a version of this build that exits 1 at its start; the released binary execs it as many
/// times as the hand-over tries and runs again, `current` still names it and `previous` is as it
/// was (nothing was switched), `next` is gone, the step record says `Failed` after the commit, of
/// class release, `self_update_fallback`, the version is on the local bad list, and the host's
/// heartbeat reports that verdict to the coordinator. The order is the `.deb`'s `apt` entry,
/// staged from the repository; the failing binary never reaches `/usr/bin/hostkeeper`: dpkg still
/// has the released `.deb`, held, `placed.json` still records it, and the failing version's `.deb`
/// is not installed.
#[test]
fn this_build_made_to_fail_its_start_is_fallen_back_from_to_the_released_binary() {
    let rig = Rig::installed("x1fbk");
    let released = rig.released.clone();
    let failing = newer(&released, 1);
    let built = rig.publish(&failing, Build::Failing);
    rig.order(&built);

    let update = rig.wait_reported(&failing, "OUTCOME_FAILED");
    assert_eq!(update["reason"], FALLBACK_REASON, "{update}");
    assert_eq!(update["class"], "FAILURE_CLASS_RELEASE", "{update}");
    rig.wait_running(&released);
    assert_eq!(
        rig.links(),
        (Some(released.clone()), None),
        "{}",
        rig.host.logs()
    );
    assert_eq!(rig.layout().next().expect("next"), None);
    let rec = rig.settled(&failing);
    assert_finished(
        &rec,
        &failing,
        Verdict::Failed {
            phase: Phase::AfterCommit,
            class: Class::Release,
        },
        Some(FALLBACK_REASON),
    );
    assert!(rig.is_bad(&failing), "{failing} is on the bad list");
    rig.assert_package_is(&released, Build::Released);

    rig.wait_running(&released);
}

/// Catches a release of this build that installs over the release but cannot update itself
/// again: the released daemon updates to this build's next version, and that version, ordered
/// the version after it, hands over to it (this build staged under a newer name, `next` linked,
/// execed by the unit's start of `current`); the host converges on each, `previous` names the
/// version it came from, `next` is gone, and each update is `Succeeded`.
/// Both updates are by the `.deb`'s entry alone, and the host says which daemon did what: after
/// the first, installed by the released daemon's order and this build's start, dpkg has this
/// build's `.deb` of the first version, held, with its sealed version directory and
/// `placed.json`'s record; after the second, ordered of this build, dpkg has the `.deb` of the
/// second version and `current` of the packages directory names it. Catches: this build ignoring
/// the entry it is ordered (not installing the `.deb` it is ordered after it confirmed itself),
/// or not announcing `target-v1` so that the coordinator orders it as it orders the released
/// one.
#[test]
fn this_build_updates_to_itself_under_a_newer_version_name() {
    let rig = Rig::installed("x1self");
    let released = rig.released.clone();
    let next = newer(&released, 1);
    let after = newer(&released, 2);
    let first = update_to_this_build(&rig, &released, &next);
    assert_released_took(&rig, &first);
    let second = update_to_this_build(&rig, &next, &after);
    assert_this_build_took(&rig, &second);
}

/// Checks that `version` of hostkeeper is on the host as this build stages a release it was
/// ordered: the package directory's `current` names it, its seal is beside it, its binary
/// ([`STAGED_BINARY`]: `tree/usr/bin/hostkeeper` of the `.deb`) and the binary directory's file of
/// the version are this build's bytes, and the host holds the `.deb` of `version` (dpkg's version
/// and hold, `/usr/bin/hostkeeper`, `placed.json` recording `apt`, the `.deb`'s unit the only unit
/// of the host and no archive unit linked). Gives the tree's digest.
fn assert_staged_by_this_build(rig: &Rig, version: &str) -> String {
    let packages = rig.host.root().packages().join(HK);
    let layout = Layout::package(&packages);
    assert_eq!(
        layout.current().expect("read current").as_deref(),
        Some(version),
        "{}",
        rig.host.logs()
    );
    assert!(
        layout.seal_path(version).is_file(),
        "{version} is sealed in {}",
        packages.display()
    );
    let this_build = fs::read(NAMED).expect("this build's binary");
    assert!(
        fs::read(layout.version_path(version).join(STAGED_BINARY)).expect("the staged binary")
            == this_build,
        "the sealed tree of {version} holds this build's {STAGED_BINARY}"
    );
    assert!(
        fs::read(rig.layout().version_path(version)).expect("the staged binary") == this_build,
        "the binary directory holds this build's file as {version}"
    );
    rig.assert_package_is(version, Build::This);
    assert!(
        fs::symlink_metadata(across::linux::LINKED_UNIT).is_err(),
        "the host links no archive unit: the .deb's is the host's"
    );
    assert!(
        fs::symlink_metadata(across::linux::DEB_UNIT).is_ok_and(|meta| meta.is_file()),
        "the .deb's unit is on the host"
    );
    tree_digest(&layout.version_path(version)).expect("the tree digest")
}

/// Catches a version this build staged and sealed through an entry that the released binary
/// cannot read when an operator puts it back on the host (a seal or a tree it reads as
/// unreadable, a manifest it refuses, a link it removes, a record it rewrites), and a released
/// binary that, started on them, reports nothing or cannot update again. The released daemon
/// updates to this build, this build (ordered the entry) installs the version after it, and the
/// operator goes back to the released binary: the binary directory's `current` names it and
/// `previous` names the version this build staged; its heartbeat reports itself, and hostkeeper
/// at its own version (the service `hostkeeper` runs the binary `current` names); the sealed
/// tree, its seal, its staged binary and the record that says that update `Succeeded` are as
/// this build left them; and ordered the version after, by the same kind of entry, it updates to
/// it and this build runs again.
/// This is the previous release run on a host holding native versions
/// (docs/design/packages-native.md, section 10.9, rule B8): the host holds this build's `.deb` at
/// the version it staged, held by apt, with the sealed `target.json` of its entry, `current` of
/// the packages directory and `placed.json`'s record of `apt` at that version; the released
/// binary started on them leaves dpkg's version and hold, the `.deb`'s unit, the record and the
/// version directory as they were (the full native evidence of the version is checked again after
/// it started), reports itself, and takes the next `apt` entry to this build, which installs that
/// `.deb` over the one the released daemon left alone.
#[test]
fn the_released_binary_put_back_on_the_packages_this_build_staged_reports_them_and_updates_again() {
    let rig = Rig::installed("x1back");
    let released = rig.released.clone();
    let (first, staged, last) = (
        newer(&released, 1),
        newer(&released, 2),
        newer(&released, 3),
    );
    update_to_this_build(&rig, &released, &first);
    let by_entry = update_to_this_build(&rig, &first, &staged);
    assert_this_build_took(&rig, &by_entry);
    let digest = assert_staged_by_this_build(&rig, &staged);

    rig.go_back_to_released();
    rig.wait_running(&released);
    assert_eq!(
        rig.links(),
        (Some(released.clone()), Some(staged.clone())),
        "{}",
        rig.host.logs()
    );
    rig.wait_host_reports(&released, &released);
    assert_eq!(assert_staged_by_this_build(&rig, &staged), digest);
    rig.assert_native(&by_entry, Build::This);
    let rec = rig.settled(&staged);
    assert_finished(&rec, &staged, succeeded(), None);

    let again = update_to_this_build(&rig, &released, &last);
    assert_released_took(&rig, &again);
    assert_staged_by_this_build(&rig, &last);
}

/// The entries below `root`, each as a line of its path, its kind and mode, and its bytes or its
/// link, in path order: what "byte for byte" compares. A directory that is not there gives no
/// entries.
fn snapshot(root: &Path) -> Vec<(String, Vec<u8>)> {
    fn walk(dir: &Path, rel: &str, out: &mut Vec<(String, Vec<u8>)>) {
        let mut names: Vec<_> = fs::read_dir(dir)
            .unwrap_or_else(|e| panic!("read {}: {e}", dir.display()))
            .map(|entry| entry.expect("an entry").file_name())
            .collect();
        names.sort();
        for name in names {
            let path = dir.join(&name);
            let rel = format!("{rel}/{}", name.to_string_lossy());
            let meta = fs::symlink_metadata(&path).expect("an entry's metadata");
            let mode = meta.permissions().mode() & 0o7777;
            if meta.file_type().is_symlink() {
                let target = fs::read_link(&path).expect("a link");
                out.push((
                    format!("{rel} link"),
                    target.as_os_str().as_encoded_bytes().to_vec(),
                ));
            } else if meta.is_dir() {
                out.push((format!("{rel} dir {mode:o}"), Vec::new()));
                walk(&path, &rel, out);
            } else {
                out.push((
                    format!("{rel} file {mode:o}"),
                    fs::read(&path).expect("a file"),
                ));
            }
        }
    }
    let mut out = Vec::new();
    walk(root, "", &mut out);
    out
}

/// A file of `bytes`, mode `mode`.
fn put(path: &Path, bytes: &[u8], mode: u32) {
    fs::write(path, bytes).unwrap_or_else(|e| panic!("write {}: {e}", path.display()));
    fs::set_permissions(path, fs::Permissions::from_mode(mode)).expect("its mode");
}

/// A directory, mode `mode`.
fn directory(path: &Path, mode: u32) {
    fs::create_dir_all(path).unwrap_or_else(|e| panic!("make {}: {e}", path.display()));
    fs::set_permissions(path, fs::Permissions::from_mode(mode)).expect("its mode");
}

/// The package directory of the service `service` under `packages` as a daemon that runs a
/// tarball installer leaves it: version `1.0.0` holding a `target.json`, the `artifact` it was
/// made from and a `tree/` with a file, and `current` naming it; with `sealed`, a seal beside the
/// version (of this build's format: the digest of the version directory) too. The released
/// binary knows none of these files.
fn lay_down_other_installer_version(packages: &Path, service: &str, sealed: bool) {
    let dir = packages.join(service);
    let version = dir.join("1.0.0");
    directory(&dir, 0o755);
    directory(&version.join("tree"), 0o755);
    put(
        &version.join("target.json"),
        br#"{"installer":"tarball","service":"hostkeeper-ci-other","version":"1.0.0"}"#,
        0o444,
    );
    put(
        &version.join("artifact"),
        b"an artifact of another installer",
        0o444,
    );
    put(
        &version.join("tree/hello.txt"),
        b"hello from the tree\n",
        0o444,
    );
    if sealed {
        let digest = tree_digest(&version).expect("the version's digest");
        let seal = Seal::new(&digest, &"ab".repeat(32)).expect("a seal");
        put(&dir.join("1.0.0.seal"), seal.to_json().as_bytes(), 0o644);
    }
    std::os::unix::fs::symlink("1.0.0", dir.join("current")).expect("link current");
}

/// Catches an earlier binary that, started on a host holding a version of another installer than
/// `hostkeeper-archive` (a `target.json`, an `artifact` and a `tree/` where it expects a
/// `manifest.toml`), refuses to start, stops reporting, uninstalls or prunes the version it does
/// not know, or rewrites a file of it. Two services' versions are laid down in the packages
/// directory while the daemon is stopped, one sealed and one not, each `current`; the released
/// binary starts on them, runs, reports itself and hostkeeper at the released version, takes the
/// update to this build and reports that; every entry of both directories (kind, mode, bytes,
/// links) is as it was laid down after the released binary's start, and after the update but for
/// the version directories and the seal, which this build's start closes (0700, 0600), and their
/// service directories, which it makes 0711 (passed through by every user, listed by root alone).
#[test]
fn the_released_binary_started_on_versions_of_another_installer_runs_on_and_leaves_them_untouched()
{
    let rig = Rig::installed("x1other");
    let released = rig.released.clone();
    rig.wait_running(&released);
    let packages = rig.host.root().packages();
    let others = ["other-sealed", "other-bare"];

    rig.host.stop();
    lay_down_other_installer_version(&packages, others[0], true);
    lay_down_other_installer_version(&packages, others[1], false);
    let before = others.map(|service| snapshot(&packages.join(service)));
    assert_eq!(before[0].len(), 7, "{:?}", before[0]);
    assert_eq!(before[1].len(), 6, "{:?}", before[1]);
    rig.host.start_again();

    rig.wait_running(&released);
    rig.wait_host_reports(&released, &released);
    assert_eq!(rig.links(), (Some(released.clone()), None));
    assert_eq!(
        others.map(|service| snapshot(&packages.join(service))),
        before
    );

    let next = newer(&released, 1);
    update_to_this_build(&rig, &released, &next);
    rig.wait_host_reports(&next, &next);
    // This build's start closes each version directory and the seal to every user but root and
    // makes each service directory 0711; what is in the versions and `current` are as they were
    // laid down.
    assert_eq!(
        others.map(|service| snapshot(&packages.join(service))),
        before.map(|entries| closed_versions(&entries)),
        "the versions of the other installer are as they were laid down, their directories \
         closed\n{}",
        rig.host.logs()
    );
    for service in others {
        let mode = fs::metadata(packages.join(service))
            .expect("the service directory")
            .permissions()
            .mode();
        assert_eq!(mode & 0o7777, 0o711, "{service}");
    }
}

/// Catches a binary directory the pinned release cannot start on once a later daemon left a
/// runnable directory version in it (docs/design/mojo-hostkeeper.md, step H33: a program and the
/// `lib/` it loads, `versions/<v>/hostkeeper` and `versions/<v>/lib/<name>`), as a rollback from
/// such a version to a release of one file leaves it: the released binary, started on a binary
/// directory whose `previous` names one, runs on, reports itself, leaves the directory version
/// byte for byte as it was laid down, and updates the host to this build by the hand-over; this
/// build starts on it and leaves it too.
#[test]
fn the_released_binary_started_beside_a_runnable_directory_version_runs_on_and_updates() {
    let rig = Rig::installed("x1runnable");
    let released = rig.released.clone();
    rig.wait_running(&released);
    let laid = newer(&released, 9);
    let layout = rig.layout();
    let dir = layout.version_path(&laid);

    rig.host.stop();
    directory(&dir.join("lib"), 0o755);
    fs::set_permissions(&dir, fs::Permissions::from_mode(0o755)).expect("its mode");
    put(&dir.join("hostkeeper"), b"#!/bin/sh\nexit 70\n", 0o755);
    put(
        &dir.join("lib/libKGENCompilerRTShared.so"),
        b"a library",
        0o755,
    );
    symlink(format!("versions/{laid}"), layout.previous_path()).expect("previous");
    let before = snapshot(&dir);
    assert_eq!(before.len(), 3, "{before:?}");
    rig.host.start_again();

    rig.wait_running(&released);
    rig.wait_host_reports(&released, &released);
    assert_eq!(rig.links(), (Some(released.clone()), Some(laid.clone())));
    assert_eq!(snapshot(&dir), before, "{}", rig.host.logs());

    let next = newer(&released, 1);
    update_to_this_build(&rig, &released, &next);
    rig.wait_host_reports(&next, &next);
    assert_eq!(snapshot(&dir), before, "{}", rig.host.logs());
}

/// `entries` of a service directory ([`snapshot`]) with each version directory in it mode 0700
/// and each file in it (the seal, laid down 0644) closed to its owner (0600), as this build's
/// start leaves them; nothing below a version changes.
fn closed_versions(entries: &[(String, Vec<u8>)]) -> Vec<(String, Vec<u8>)> {
    entries
        .iter()
        .map(|(name, bytes)| {
            let top = name.matches('/').count() == 1;
            let closed = name
                .strip_suffix(" dir 755")
                .map(|dir| format!("{dir} dir 700"))
                .or_else(|| {
                    name.strip_suffix(" file 644")
                        .map(|f| format!("{f} file 600"))
                });
            match closed.filter(|_| top) {
                Some(closed) => (closed, bytes.clone()),
                None => (name.clone(), bytes.clone()),
            }
        })
        .collect()
}

/// The service an earlier release installed from hostkeeper's archive, in the test below.
const ARCHIVE_SERVICE: &str = "hostkeeper-ci-archive";
/// Its run unit, which the archive's placement linked into the unit directory and enabled.
const ARCHIVE_UNIT: &str = "hostkeeper-ci-archive.service";
/// Its version, as the archive unpacked it.
const ARCHIVE_VERSION: &str = "0.1.92";
/// Where systemd looks for the units an administrator (and that release) placed.
const UNIT_DIR: &str = "/etc/systemd/system";
/// The directory of the unit's `WantedBy=multi-user.target` link.
const WANTS_DIR: &str = "/etc/systemd/system/multi-user.target.wants";
/// The daemon's record of what it placed (a fixed path; the rig moves what was there aside).
const PLACED_FILE: &str = "/var/lib/hostkeeper/placed.json";
/// The program the archive's version holds: a copy of the host's `sleep`, which the unit runs
/// with `infinity`, so that it runs until it is stopped.
const ARCHIVE_PROGRAM_SOURCE: &str = "/usr/bin/sleep";

/// The unit and the `WantedBy=` link that [`lay_down_archive_service`] placed; dropping it stops
/// the unit and removes them, failed or not.
struct ArchiveUnit;

impl Drop for ArchiveUnit {
    fn drop(&mut self) {
        let _ = e2e::host_root::systemctl(&["stop", ARCHIVE_UNIT]);
        let _ = e2e::host_root::systemctl(&["reset-failed", ARCHIVE_UNIT]);
        let _ = fs::remove_file(Path::new(WANTS_DIR).join(ARCHIVE_UNIT));
        let _ = fs::remove_file(Path::new(UNIT_DIR).join(ARCHIVE_UNIT));
        let _ = e2e::host_root::systemctl(&["daemon-reload"]);
    }
}

/// The path of the archive service's program below `packages`, through `current`.
fn archive_program(packages: &Path) -> PathBuf {
    packages
        .join(ARCHIVE_SERVICE)
        .join("current/bin")
        .join(ARCHIVE_SERVICE)
}

/// Lays down [`ARCHIVE_SERVICE`] under `packages` as hostkeeper's archive release unpacked and
/// placed it, as the release that closed the store to root then left it: the version holds its
/// `manifest.toml`, `bin/` with the program and `units/` with its unit (every directory and the
/// program 0555, every other file 0444), `current` names it; the unit (`DynamicUser=yes`, its
/// `ExecStart=` the program through `current`) is linked into the unit directory and enabled,
/// and `placed.json` lists both paths for the service; the packages directory, the service
/// directory and the version are 0700.
fn lay_down_archive_service(packages: &Path) -> ArchiveUnit {
    let dir = packages.join(ARCHIVE_SERVICE);
    let version = dir.join(ARCHIVE_VERSION);
    directory(&version.join("bin"), 0o755);
    directory(&version.join("units"), 0o755);
    let program = version.join("bin").join(ARCHIVE_SERVICE);
    fs::copy(ARCHIVE_PROGRAM_SOURCE, &program).expect("the program");
    fs::set_permissions(&program, fs::Permissions::from_mode(0o555)).expect("its mode");
    put(&version.join("manifest.toml"), b"schema = 1\n", 0o444);
    let unit = format!(
        "[Unit]\nDescription=a service of hostkeeper's archive, run as its own user\n\n\
         [Service]\nType=exec\nExecStart={} infinity\nDynamicUser=yes\n\n\
         [Install]\nWantedBy=multi-user.target\n",
        archive_program(packages).display()
    );
    put(
        &version.join("units").join(ARCHIVE_UNIT),
        unit.as_bytes(),
        0o444,
    );
    for sub in ["bin", "units"] {
        directory(&version.join(sub), 0o555);
    }
    symlink(ARCHIVE_VERSION, dir.join("current")).expect("link current");
    for closed in [&version, &dir, packages] {
        fs::set_permissions(closed, fs::Permissions::from_mode(0o700)).expect("closed");
    }

    let unit_path = Path::new(UNIT_DIR).join(ARCHIVE_UNIT);
    let wants = Path::new(WANTS_DIR).join(ARCHIVE_UNIT);
    // A run killed before its drop left these: the guard takes them away first.
    drop(ArchiveUnit);
    let placed = ArchiveUnit;
    let target = dir.join("current/units").join(ARCHIVE_UNIT);
    symlink(&target, &unit_path).expect("link the unit");
    fs::create_dir_all(WANTS_DIR).expect("the wants directory");
    symlink(&unit_path, &wants).expect("enable the unit");
    let mut record: serde_json::Value = match fs::read(PLACED_FILE) {
        Ok(bytes) => serde_json::from_slice(&bytes).expect("placed.json is JSON"),
        Err(_) => serde_json::json!({"schema": 1}),
    };
    let entry = |kind: &str, link_target: &Path| {
        serde_json::json!({
            "service": ARCHIVE_SERVICE,
            "version": ARCHIVE_VERSION,
            "kind": kind,
            "state": "placed",
            "link_target": link_target.display().to_string(),
        })
    };
    record["paths"][unit_path.display().to_string()] = entry("unit", &target);
    record["paths"][wants.display().to_string()] = entry("wants_link", &unit_path);
    let bytes = serde_json::to_vec_pretty(&record).expect("json");
    fs::write(PLACED_FILE, bytes).expect("write placed.json");
    placed
}

/// `systemctl show --value -p <property> <unit>`, trimmed.
fn unit_property(unit: &str, property: &str) -> String {
    let out = e2e::host_root::systemctl(&["show", "--value", "-p", property, unit]);
    String::from_utf8_lossy(&out.stdout).trim().to_owned()
}

/// The real user id of the process `pid` (`Uid:` of `/proc/<pid>/status`).
fn process_uid(pid: &str) -> u32 {
    let status = fs::read_to_string(format!("/proc/{pid}/status"))
        .unwrap_or_else(|e| panic!("the status of process {pid}: {e}"));
    status
        .lines()
        .find_map(|line| line.strip_prefix("Uid:"))
        .and_then(|ids| ids.split_whitespace().next())
        .and_then(|uid| uid.parse().ok())
        .unwrap_or_else(|| panic!("no Uid: line in the status of process {pid}:\n{status}"))
}

/// The permission bits of `path`, not followed.
fn mode_of(path: &Path) -> u32 {
    fs::symlink_metadata(path)
        .unwrap_or_else(|e| panic!("{}: {e}", path.display()))
        .permissions()
        .mode()
        & 0o7777
}

/// Catches a service that runs as its own user from its archive version in the packages
/// directory (`DynamicUser=yes`, as `hello@.service` of hostkeeper's archive release does) staying
/// unable to start once this build runs, as it is while a release keeps the store closed to root
/// (`Failed to execute ...: Permission denied`, `status=203/EXEC`, and systemd gives up): with the
/// daemon stopped on this build, the service is laid down as that release left it and its unit
/// fails to start with status 203; this build's start then gives the packages directory and the
/// service directory 0711 and the version 0555, and starts the unit the archive enabled, which is
/// active and runs as a user that is not root; the runner's user runs the program through
/// `current` too; and the `.deb` hostkeeper's own versions keep, and every other file below them,
/// cannot be read by that user.
#[test]
fn a_service_run_as_its_own_user_from_its_archive_version_runs_again_once_this_build_starts() {
    let rig = Rig::installed("x1arch");
    let released = rig.released.clone();
    rig.wait_running(&released);
    let next = newer(&released, 1);
    update_to_this_build(&rig, &released, &next);
    rig.wait_host_reports(&next, &next);
    let packages = rig.host.root().packages();

    rig.host.stop();
    let _placed = lay_down_archive_service(&packages);
    let reloaded = e2e::host_root::systemctl(&["daemon-reload"]);
    assert!(reloaded.status.success(), "{reloaded:?}");
    let refused = e2e::host_root::systemctl(&["start", ARCHIVE_UNIT]);
    assert!(
        !refused.status.success(),
        "the unit started from a version closed to root"
    );
    assert_eq!(unit_property(ARCHIVE_UNIT, "ExecMainStatus"), "203");

    rig.host.start_again();
    rig.wait_running(&next);

    e2e::wait_for(
        &format!("{ARCHIVE_UNIT} is active"),
        e2e::scenario::LOCAL,
        || e2e::host_root::is_active(ARCHIVE_UNIT),
    );
    let pid = unit_property(ARCHIVE_UNIT, "MainPID");
    assert_ne!(process_uid(&pid), 0, "the unit runs as root");
    let dir = packages.join(ARCHIVE_SERVICE);
    for (path, want) in [
        (packages.clone(), 0o711),
        (dir.clone(), 0o711),
        (dir.join(ARCHIVE_VERSION), 0o555),
    ] {
        assert_eq!(
            mode_of(&path),
            want,
            "{}\n{}",
            path.display(),
            rig.host.logs()
        );
    }

    let (uid, gid) = other_user::other_user();
    let ran = Command::new(archive_program(&packages))
        .arg("--version")
        .uid(uid)
        .gid(gid)
        .stdin(Stdio::null())
        .output()
        .unwrap_or_else(|e| panic!("run the archive's program as {uid}: {e}"));
    assert!(ran.status.success(), "{ran:?}");

    let own = packages.join(HK);
    let kept: Vec<PathBuf> = other_user::files_below(&own)
        .into_iter()
        .filter(|file| file.extension().is_some_and(|ext| ext == "deb"))
        .collect();
    assert!(!kept.is_empty(), "hostkeeper's versions keep their .deb");
    for deb in &kept {
        assert!(!other_user::other_user_reads(deb), "{}", deb.display());
    }
    let tried = other_user::assert_root_only(rig.host.root().base(), &[&own]);
    assert!(tried > kept.len(), "{tried}");
}
