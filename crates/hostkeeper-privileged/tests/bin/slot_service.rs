//! `hostkeeper-slot-service`, the a/b service of the service-manager contract
//! (`tests/bin/service_manager_contract/`): a program that is both the workload of the template
//! unit `hkslot@.service` and its own update hook, shaped as tierstore is: two instances, `@a` and
//! `@b`, of which exactly one serves, a hook that hands over from one to the other at `cutover`,
//! and a boot step, `restore`, that starts the instance that served.
//!
//! The contract's driver puts it into a real `.deb` it builds at run time (`/usr/bin/hkslot`, and
//! the hook at `/usr/lib/hkslot/hostkeeper-hook`); nothing of it is checked in as a binary. It
//! depends on std and on `hostkeeper_hook` (the params file and the step names) only.
//!
//! ```text
//! hostkeeper-slot-service serve <slot>
//! hostkeeper-slot-service drain <slot>
//! hostkeeper-slot-service [update-hook] restore [--params <file>]
//! hostkeeper-slot-service [update-hook] <step> [<staged release>] --params <file>
//! ```
//!
//! Its state is the directory [`STATE`], which the driver makes and reads:
//!
//! - `serving` holds the slot that serves, `a` or `b`; only the hook and the driver write it.
//! - `events` is the log every command appends one line to, a witness of what the service manager
//!   and the daemon ran, in order: `start <slot> <pid>` (`serve`), `drain-begin <slot>` and
//!   `drain-end <slot>` (`drain`), `restore <slot>` (the boot step) and `<step> <version>` (each
//!   step of the hook).
//! - `drain-gate`, when it holds `hold`, keeps a `drain` waiting (it writes `drain-waiting-<slot>`
//!   once): an instance whose drain takes as long as the driver says, as tierstore's does while
//!   it hands its clients over.
//! - `prepare-gate`, when it holds `hold`, keeps `prepare` waiting (it writes `prepare-waiting`
//!   once): an update the driver can leave half done.
//!
//! `serve` is the unit's `ExecStart`: it logs its start and blocks; systemd's `SIGTERM`, whose
//! default action ends the process, stops it. `drain` is the unit's `ExecStop`, run before that
//! signal. The hook's steps:
//!
//! - `prepare` waits on `prepare-gate`, then succeeds.
//! - `cutover` stops the serving instance and starts the other, then writes it to `serving`: the
//!   instances never run together.
//! - `verify` succeeds when the serving instance is active.
//! - `rollback` stops the serving instance and starts the one `cutover` stopped, and writes it.
//! - `cleanup`, `drain` and `resume` succeed; `uninstall` stops both instances.
//! - `restore` (the boot step, `hook.boot`) starts the serving instance, and no other.
//!
//! The exit code is `hostkeeper_hook`'s: 0 ok, 1 failure.

use std::error::Error;
use std::ffi::OsString;
use std::fs::{self, OpenOptions};
use std::io::{self, Write};
use std::path::Path;
use std::process::{Command, ExitCode};
use std::thread;
use std::time::Duration;

use hostkeeper_hook::{Invocation, Outcome, Params, Step};

type Fallible<T> = Result<T, Box<dyn Error>>;

/// The directory of the service's state (the module says what is in it). The contract runs in a
/// throwaway VM; its driver refuses a guest that has it already.
const STATE: &str = "/var/lib/hkslot";
/// The name of the boot step the entry declares (`hook.boot`).
const BOOT_STEP: &str = "restore";
/// Where `systemctl` is.
const SYSTEMCTL: &str = "/usr/bin/systemctl";
/// How long a wait on a gate sleeps between two looks: the pace of a poll, never a pass condition.
const POLL: Duration = Duration::from_millis(100);

fn main() -> ExitCode {
    let args: Vec<OsString> = std::env::args_os().skip(1).collect();
    let word = |i: usize| args.get(i).and_then(|a| a.to_str());
    let result = match (word(0), word(1)) {
        (Some("serve"), Some(slot)) if args.len() == 2 => serve(slot),
        (Some("drain"), Some(slot)) if args.len() == 2 => drain(slot).map(|()| Outcome::Success),
        _ => {
            // The daemon passes the program's own `hook_args` (`update-hook`) before the step.
            let rest = match word(0) {
                Some("update-hook") => &args[1..],
                _ => &args[..],
            };
            hook(rest)
        }
    };
    match result {
        Ok(outcome) => outcome.into(),
        Err(e) => {
            eprintln!("hostkeeper-slot-service: {e}");
            println!(r#"{{"class":"release","reason":"fixture_error"}}"#);
            Outcome::Failure.into()
        }
    }
}

/// The slot `text` names, `a` or `b`.
fn slot(text: &str) -> Fallible<&'static str> {
    match text.trim() {
        "a" => Ok("a"),
        "b" => Ok("b"),
        other => Err(format!("{other:?} is not a slot (a or b)").into()),
    }
}

/// The slot that is not `slot`.
fn other(slot: &str) -> &'static str {
    if slot == "a" { "b" } else { "a" }
}

/// The unit of `slot`.
fn unit(slot: &str) -> String {
    format!("hkslot@{slot}.service")
}

/// Appends `line` to the events log, whole (one `write` of an `O_APPEND` file).
fn event(line: &str) -> io::Result<()> {
    let mut log = OpenOptions::new()
        .create(true)
        .append(true)
        .open(Path::new(STATE).join("events"))?;
    log.write_all(format!("{line}\n").as_bytes())
}

/// The slot `serving` names.
fn serving() -> Fallible<&'static str> {
    slot(&fs::read_to_string(Path::new(STATE).join("serving"))?)
}

/// Writes `serving`, through a temporary file and a rename.
fn set_serving(slot: &str) -> io::Result<()> {
    let state = Path::new(STATE);
    fs::write(state.join(".serving.tmp"), slot)?;
    fs::rename(state.join(".serving.tmp"), state.join("serving"))
}

/// Waits while the gate file `name` holds `hold`, writing `waiting` once when it does.
fn wait_gate(name: &str, waiting: &str) -> Fallible<()> {
    let state = Path::new(STATE);
    let mut announced = false;
    loop {
        match fs::read_to_string(state.join(name)) {
            Ok(text) if text.trim() == "hold" => {
                if !announced {
                    fs::write(state.join(waiting), "waiting")?;
                    announced = true;
                }
                thread::sleep(POLL);
            }
            Ok(_) => return Ok(()),
            Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(()),
            Err(e) => return Err(e.into()),
        }
    }
}

/// `serve <slot>`: logs the start and blocks until systemd's `SIGTERM` ends the process.
fn serve(text: &str) -> Fallible<Outcome> {
    let slot = slot(text)?;
    event(&format!("start {slot} {}", std::process::id()))?;
    loop {
        thread::park();
    }
}

/// `drain <slot>`: the instance's drain, held by `drain-gate`.
fn drain(text: &str) -> Fallible<()> {
    let slot = slot(text)?;
    event(&format!("drain-begin {slot}"))?;
    wait_gate("drain-gate", &format!("drain-waiting-{slot}"))?;
    event(&format!("drain-end {slot}"))?;
    Ok(())
}

/// `systemctl --system <action> <unit>`, which must exit 0.
fn systemctl(action: &str, unit: &str) -> Fallible<()> {
    let status = Command::new(SYSTEMCTL)
        .args(["--system", action, unit])
        .status()?;
    if status.success() {
        Ok(())
    } else {
        Err(format!("systemctl {action} {unit} failed: {status}").into())
    }
}

/// Whether systemd reports `unit` active.
fn active(unit: &str) -> Fallible<bool> {
    let status = Command::new(SYSTEMCTL)
        .args(["--system", "--quiet", "is-active", unit])
        .status()?;
    Ok(status.success())
}

/// Runs one step of the hook, or the boot step.
fn hook(args: &[OsString]) -> Fallible<Outcome> {
    if args.first().and_then(|a| a.to_str()) == Some(BOOT_STEP) {
        let slot = serving()?;
        event(&format!("{BOOT_STEP} {slot}"))?;
        systemctl("start", &unit(slot))?;
        println!("{{}}");
        return Ok(Outcome::Success);
    }
    let invocation = Invocation::parse(args.iter().cloned())?;
    let params_file = invocation.params.ok_or("--params is required")?;
    let params = Params::read(&params_file)?;
    let version = params.target_version().unwrap_or("-").to_owned();
    let step = invocation.step;
    event(&format!("{} {version}", step.name()))?;
    let state = Path::new(STATE);
    match step {
        Step::Prepare => wait_gate("prepare-gate", "prepare-waiting")?,
        Step::Cutover => {
            let from = serving()?;
            let to = other(from);
            systemctl("stop", &unit(from))?;
            systemctl("start", &unit(to))?;
            fs::write(state.join("cutover-from"), from)?;
            set_serving(to)?;
            println!(r#"{{"reversible":true}}"#);
            return Ok(Outcome::Success);
        }
        Step::Verify => {
            if !active(&unit(serving()?))? {
                println!(r#"{{"class":"release","reason":"fixture_not_serving"}}"#);
                return Ok(Outcome::Failure);
            }
        }
        Step::Rollback => {
            let back = match fs::read_to_string(state.join("cutover-from")) {
                Ok(text) => slot(&text)?,
                Err(e) if e.kind() == io::ErrorKind::NotFound => serving()?,
                Err(e) => return Err(e.into()),
            };
            let now = serving()?;
            if now != back {
                systemctl("stop", &unit(now))?;
            }
            systemctl("start", &unit(back))?;
            set_serving(back)?;
        }
        Step::Uninstall => {
            for slot in ["a", "b"] {
                systemctl("stop", &unit(slot))?;
            }
        }
        Step::Cleanup | Step::Drain | Step::Resume => {}
    }
    println!("{{}}");
    Ok(Outcome::Success)
}
