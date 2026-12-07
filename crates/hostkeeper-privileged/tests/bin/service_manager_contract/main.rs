//! `hostkeeper-service-manager-contract`: the service-manager contract of the hostkeeper daemon,
//! run as root in a throwaway Linux VM whose service manager is systemd, one case per VM. A
//! program of the tests, not shipped.
//!
//! The contract: a forced or restarted rollout leaves exactly one instance of an a/b service
//! serving and a clean update record; a force without the hook's update steps never races the
//! service manager; a restart of hostkeeper never starts an idle instance; and an OS upgrade never
//! restarts a managed service.
//!
//! The component under test is the daemon, through its external interfaces alone: the orders it
//! is given and the heartbeats it sends (the files of the file-link daemon,
//! `hostkeeper-selfupdate-daemon`, which is the shipped daemon with the coordinator's link as two
//! files), the units it starts and stops under the VM's systemd, and the packages it installs with
//! the VM's apt. Every other component is a stand-in: the coordinator is this program, writing
//! orders and reading heartbeats; the service is `hostkeeper-slot-service`, shaped as tierstore
//! is (two instances of one template unit, `hkslot@a` and `hkslot@b`, of which one serves, a hook
//! that hands over between them, a drain held for as long as the case says, and the boot step
//! `restore`), packaged at run time in a signed apt repository on the VM's disk.
//!
//! ```text
//! hostkeeper-service-manager-contract --case <case>
//! ```
//!
//! A command line that names no case below exits 2 with the usage, which lists the cases.
//!
//! The cases (each says what it checks in [`cases`] and [`os_updates`]):
//!
//! - `hookless-force`: a force of the a/b service, with `@b` serving and its drain held, while
//!   the instances' states are sampled.
//! - `force-over-half-done`: a force over an update the daemon left in `prepare` when it was
//!   stopped, then a normal update.
//! - `restart-keeps-instance`: `systemctl restart` of the daemon with `@b` serving and `@a` idle.
//! - `os-updates`: a newer version of a library a running service maps, installed by apt with
//!   needrestart and unattended-upgrades as Ubuntu ships them and the two files of hostkeeper's
//!   `.deb` that set them (`packaging/linux/os-updates/`).
//!
//! It finds the two programs it runs, `hostkeeper-selfupdate-daemon` and
//! `hostkeeper-slot-service`, beside its own executable. It refuses (exit 3, the reason on
//! standard error), before it changes anything, a host where it is not root, systemd is not the
//! service manager or `systemd-detect-virt --vm` finds no VM, and a host that is not fresh
//! (the slot service's state directory or the case's directory is there already): it writes to
//! the host's dpkg database, its unit directories and `/etc/apt`, which only a throwaway VM may
//! have written. Every wait is a bounded number of looks at an explicit condition: a heartbeat
//! count, a verdict, a file the fixture writes; nothing is asserted about time. A failed check
//! panics with what it saw, so the program exits non-zero; it exits 0 when the case held.
//!
//! The Mac's case (a force of a service whose job drains on `SIGTERM`, under the real launchd)
//! is not here: hostkeeper drives launchd's system domain, which only root reaches, and a Mac VM
//! job's guest runs as a user that is not root.

use std::path::{Path, PathBuf};
use std::process::ExitCode;

mod apt;
mod cases;
mod os_updates;
mod rig;

/// The program's name, at the start of what it says on standard error.
const PROGRAM: &str = "hostkeeper-service-manager-contract";
/// The exit status of a command line this program refuses.
const EXIT_USAGE: u8 = 2;
/// The exit status of a host this program refuses to run a case on ([`rig::refusal`]).
const EXIT_REFUSED: u8 = 3;

/// A case: the name `--case` takes, and what runs it.
type Case = (&'static str, fn(&Programs));

/// The cases, by name.
const CASES: &[Case] = &[
    ("force-over-half-done", cases::force_over_half_done),
    ("hookless-force", cases::hookless_force),
    ("os-updates", os_updates::run),
    ("restart-keeps-instance", cases::restart_keeps_instance),
];

/// The programs of the tests this one runs, beside its own executable.
pub struct Programs {
    /// The file-link daemon.
    pub daemon: PathBuf,
    /// The a/b service and its hook.
    pub slot: PathBuf,
}

impl Programs {
    /// The programs beside `exe`.
    fn beside(exe: &Path) -> Programs {
        let dir = exe.parent().unwrap_or_else(|| Path::new("/"));
        let found = |name: &str| {
            let path = dir.join(name);
            assert!(
                path.is_file(),
                "{PROGRAM}: {} is not there: the contract runs with the programs of \
                 hostkeeper-privileged's tests beside it",
                path.display()
            );
            path
        };
        Programs {
            daemon: found("hostkeeper-selfupdate-daemon"),
            slot: found("hostkeeper-slot-service"),
        }
    }
}

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let case = match args.as_slice() {
        [flag, name] if flag == "--case" => CASES.iter().find(|(case, _)| *case == name.as_str()),
        _ => None,
    };
    let Some((name, run)) = case else {
        let names: Vec<&str> = CASES.iter().map(|(case, _)| *case).collect();
        eprintln!("usage: {PROGRAM} --case <{}>", names.join("|"));
        return ExitCode::from(EXIT_USAGE);
    };
    if let Some(why) = rig::refusal(name) {
        eprintln!("{PROGRAM}: {name}: refused: {why}");
        return ExitCode::from(EXIT_REFUSED);
    }
    let exe = std::env::current_exe().unwrap_or_else(|e| panic!("{PROGRAM}: its own path: {e}"));
    run(&Programs::beside(&exe));
    println!("{PROGRAM}: {name}: held");
    ExitCode::SUCCESS
}
