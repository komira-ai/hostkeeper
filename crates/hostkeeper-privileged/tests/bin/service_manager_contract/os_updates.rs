//! `os-updates` (I47): an OS upgrade never restarts a managed service.
//!
//! The VM's own apt, needrestart and unattended-upgrades, as Ubuntu ships them, with the two files
//! hostkeeper's `.deb` installs to hand OS updates to hostkeeper's maintenance
//! (`packaging/linux/os-updates/`, placed where `packaging/linux/nfpm.yaml` puts them; the case
//! checks that the package still maps them there). A fixture service, `hkosfix.service` (`sleep`
//! with a fixture library preloaded), maps the library `libhkosfix.so.1` of the package
//! `hkosfix-lib`, built at run time from the VM's own zlib, in a signed apt repository on the VM's
//! disk.
//!
//! Holds when:
//!
//! - apt installs a newer `hkosfix-lib` while the service runs, and the service runs the same
//!   process from the same start (its main pid and its `ActiveEnterTimestampMonotonic`), though it
//!   maps the replaced library (`(deleted)` in its maps) and needrestart lists it as a service to
//!   restart: needrestart was asked and restarted nothing;
//! - unattended-upgrades would install the next `hkosfix-lib` (its dry run names it), and the
//!   daily upgrade job (`apt-daily-upgrade.service`) run to its end installs nothing and the
//!   service runs the same process.

use std::fs;
use std::path::Path;
use std::process::Command;

use crate::Programs;
use crate::apt::{self, File, ORIGIN, Repo, SUITE};
use crate::rig::{SYSTEMCTL, dir, dpkg_version, file, property, run_ok};

/// The package of the library, and the library as the package installs it.
const LIB_PACKAGE: &str = "hkosfix-lib";
const LIB: &str = "/usr/lib/hkosfix/libhkosfix.so.1";
/// The fixture service.
const UNIT: &str = "hkosfix.service";
/// The case's directory.
const BASE: &str = "/var/lib/hostkeeper-contract/os-updates";
/// hostkeeper's two files and the paths its package installs them at.
const APT_FILE: (&str, &str) = (
    include_str!("../../../../../packaging/linux/os-updates/99hostkeeper-maintenance"),
    "/etc/apt/apt.conf.d/99hostkeeper-maintenance",
);
const NEEDRESTART_FILE: (&str, &str) = (
    include_str!("../../../../../packaging/linux/os-updates/hostkeeper-maintenance.conf"),
    "/etc/needrestart/conf.d/hostkeeper-maintenance.conf",
);
const NFPM: &str = include_str!("../../../../../packaging/linux/nfpm.yaml");
/// The tools the case needs in the VM's image: it fails naming the one that is missing.
const TOOLS: [&str; 6] = [
    "/usr/bin/apt-get",
    "/usr/bin/dpkg-deb",
    "/usr/bin/gpg",
    "/usr/bin/unattended-upgrade",
    "/usr/lib/apt/apt.systemd.daily",
    "/usr/sbin/needrestart",
];

/// The VM's zlib, by the dpkg architecture.
fn zlib() -> &'static str {
    match apt::architecture().as_str() {
        "amd64" => "/usr/lib/x86_64-linux-gnu/libz.so.1",
        "arm64" => "/usr/lib/aarch64-linux-gnu/libz.so.1",
        other => panic!("the case knows no zlib path for the architecture {other}"),
    }
}

/// The files of the library package at `version`: the VM's zlib, with bytes of its own after its
/// end so that each version's file is another.
fn lib_files(version: &str) -> Vec<File> {
    let mut bytes = fs::read(zlib()).unwrap_or_else(|e| panic!("read {}: {e}", zlib()));
    bytes.extend_from_slice(format!("\0hkosfix {version}\0").as_bytes());
    vec![File::new(LIB.trim_start_matches('/'), bytes, 0o644)]
}

/// `apt-get` with `args`, non-interactive as an automated run is, which must exit 0.
fn apt_get(args: &[&str]) -> String {
    let out = Command::new("/usr/bin/apt-get")
        .args(args)
        .env("DEBIAN_FRONTEND", "noninteractive")
        .output()
        .unwrap_or_else(|e| panic!("run apt-get {args:?}: {e}"));
    assert!(
        out.status.success(),
        "apt-get {args:?} ended with {}: {}{}",
        out.status,
        String::from_utf8_lossy(&out.stdout),
        String::from_utf8_lossy(&out.stderr)
    );
    String::from_utf8_lossy(&out.stdout).into_owned()
}

/// What identifies the run of the service: its main pid and the moment it last became active.
fn run_of_service() -> (String, String) {
    (
        property(UNIT, "MainPID"),
        property(UNIT, "ActiveEnterTimestampMonotonic"),
    )
}

/// The lines of the service's maps that name the library.
fn mapped() -> Vec<String> {
    let pid = property(UNIT, "MainPID");
    fs::read_to_string(format!("/proc/{pid}/maps"))
        .unwrap_or_else(|e| panic!("the maps of {pid}: {e}"))
        .lines()
        .filter(|line| line.contains("libhkosfix.so.1"))
        .map(str::to_owned)
        .collect()
}

/// Places hostkeeper's file `(text, path)`, checking that its package installs it at `path`.
fn place((text, path): (&str, &str)) {
    let name = Path::new(path)
        .file_name()
        .expect("a name")
        .to_string_lossy();
    let mapping = format!("  - src: packaging/linux/os-updates/{name}\n    dst: {path}\n");
    assert!(
        NFPM.contains(&mapping),
        "packaging/linux/nfpm.yaml no longer installs {name} at {path}"
    );
    dir(Path::new(path).parent().expect("a directory"), 0o755);
    file(Path::new(path), text.as_bytes(), 0o644);
}

pub fn run(_: &Programs) {
    for tool in TOOLS {
        assert!(
            Path::new(tool).is_file(),
            "{tool} is not in the VM's image: the os-updates case runs on an image with apt, \
             needrestart, unattended-upgrades and gpg"
        );
    }
    let base = Path::new(BASE);
    dir(base, 0o755);
    place(APT_FILE);
    place(NEEDRESTART_FILE);

    let mut repo = Repo::new(base, "hkosfix");
    repo.publish(LIB_PACKAGE, "1", &lib_files("1"));
    repo.publish(LIB_PACKAGE, "2", &lib_files("2"));
    let keyring = Path::new("/etc/apt/keyrings/hkosfix.gpg");
    dir(keyring.parent().expect("a directory"), 0o755);
    repo.export_keyring(keyring);
    let sources = repo.sources_text(keyring);
    file(
        Path::new("/etc/apt/sources.list.d/hkosfix.sources"),
        sources.as_bytes(),
        0o644,
    );
    apt_get(&["update"]);
    apt_get(&["install", "-y", &format!("{LIB_PACKAGE}=1")]);

    let unit = format!(
        "[Unit]\nDescription=hostkeeper service-manager contract: a service that maps {LIB}\n\n\
         [Service]\nEnvironment=LD_PRELOAD={LIB}\nExecStart=/usr/bin/sleep infinity\n"
    );
    file(
        &Path::new("/etc/systemd/system").join(UNIT),
        unit.as_bytes(),
        0o644,
    );
    run_ok(SYSTEMCTL, &["daemon-reload"]);
    run_ok(SYSTEMCTL, &["start", UNIT]);
    let mapping = mapped();
    assert!(!mapping.is_empty(), "the service maps {LIB}");
    let before = run_of_service();

    // An OS update by hand: apt, with needrestart's hook after dpkg.
    apt_get(&["install", "-y", &format!("{LIB_PACKAGE}=2")]);
    assert_eq!(
        dpkg_version(LIB_PACKAGE).as_deref(),
        Some("2"),
        "apt installed 2"
    );
    assert_eq!(
        run_of_service(),
        before,
        "the library update restarted the service"
    );
    assert!(
        mapped().iter().any(|line| line.ends_with("(deleted)")),
        "the service maps the replaced library: {:?}",
        mapped()
    );
    let listed = run_ok("/usr/sbin/needrestart", &["-b", "-r", "l"]);
    assert!(
        listed.contains(&format!("NEEDRESTART-SVC: {UNIT}")),
        "needrestart lists the service as one to restart: {listed}"
    );

    // An OS update by the daily timer's job, with a newer version waiting.
    repo.publish(LIB_PACKAGE, "3", &lib_files("3"));
    apt_get(&["update"]);
    let pattern = format!(
        "Unattended-Upgrade::Origins-Pattern {{ \"origin={ORIGIN},archive={SUITE}\"; }};\n"
    );
    file(
        Path::new("/etc/apt/apt.conf.d/52hkosfix-unattended"),
        pattern.as_bytes(),
        0o644,
    );
    let dry = Command::new("/usr/bin/unattended-upgrade")
        .args(["--dry-run", "--debug"])
        .output()
        .expect("run unattended-upgrade");
    let said = format!(
        "{}{}",
        String::from_utf8_lossy(&dry.stdout),
        String::from_utf8_lossy(&dry.stderr)
    );
    assert!(
        said.contains(LIB_PACKAGE),
        "unattended-upgrades would upgrade {LIB_PACKAGE}: {said}"
    );
    run_ok(SYSTEMCTL, &["start", "apt-daily-upgrade.service"]);
    assert_eq!(
        dpkg_version(LIB_PACKAGE).as_deref(),
        Some("2"),
        "the daily upgrade job installed nothing"
    );
    assert_eq!(
        run_of_service(),
        before,
        "the daily upgrade job restarted the service"
    );
}
