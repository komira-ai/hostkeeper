//! `restart` (docs/design/host-updates.md, section 3.9): bring back a service whose units are up
//! and do not answer, as a coordinator's order, the `restart` case of `hostkeeper.agent.v1`'s
//! `Order` ([`run`]). It restarts the release the service runs and changes nothing about which
//! release that is.
//!
//! Under the service's lock, never waited for (`busy` when held). It is refused, and nothing is
//! touched, for:
//!
//! - the service `hostkeeper`, whose unit runs this daemon (`self_service`);
//! - a service held by a halt, in its held-halt file or in the verdict of its step record
//!   (`halted`); a held-halt file that cannot be read is `halt_unreadable`;
//! - a service whose step record holds an update that has not finished (`busy`); a record that
//!   cannot be read is `record_unreadable`, `record_newer` or `store_failed`;
//! - a service with no release installed (`not_installed`);
//! - a release whose manifest cannot be read (`release_unreadable`);
//! - a release none of whose `run` units is up, as the service manager says it now
//!   (`nothing_running`): a service that is stopped is for an update, not for this order.
//!
//! Otherwise each `run` unit of the release `current` names that is up is stopped
//! ([`hostkeeper_placed::UnitControl::stop_unit`], which waits until it has stopped) and then
//! started, one unit after the other in the manifest's order; a unit that is not up is left as it
//! is. On macOS that is `launchctl bootout` and then `bootstrap` of the job's plist, on Linux
//! `systemctl stop` and `start`, on OpenRC `rc-service stop` and `start`: nothing is signalled by
//! process id. Each restarted unit is a line of the daemon's log saying which service, which unit
//! and that the coordinator ordered it. A stop or a start that fails ends the order at that unit
//! with the verdict `failed` and the reason `restart_failed`, whose detail names the unit and the
//! error; the units restarted before it stay restarted and the later ones are not touched.
//!
//! The order writes nothing: not the service's step record or its params file, not its halt, and
//! not a try, so the numbering of the next update of the service is as it was. Its verdict, like
//! a `clear_record`'s, says how the host answered the order and names the version the service
//! runs.

use std::fmt::Display;

use hostkeeper_config::manifest::Expected;
use hostkeeper_config::names::ServiceName;
use hostkeeper_hook::Verdict;
use hostkeeper_steps::record::{Loaded, RecordError, State};

use crate::executor::{Ctx, Refused, Reply};
use crate::installed::{self, CURRENT};
use crate::locks::Holder;
use crate::refusal::Refusal;
use crate::verbs::force::SELF_SERVICE;

/// The reason of the verdict of a `restart` order that restarted the units.
pub const REASON_RESTARTED: &str = "restarted";

/// The coordinator's `restart` order: `Finished{Succeeded, restarted}` once each unit that was up
/// is up again, a refusal otherwise (`restart_failed` when a unit would not stop or start).
pub fn run(ctx: &Ctx, service: &ServiceName) -> Reply {
    let restarted = |_| Reply::Finished {
        verdict: Verdict::Succeeded {
            promotion_pending: false,
        },
        reason: Some(REASON_RESTARTED.to_owned()),
        resent: false,
    };
    restart(ctx, service).map_or_else(Reply::from, restarted)
}

/// Restarts the run units of `service` that are up; the units it restarted, in order.
pub fn restart(ctx: &Ctx, service: &ServiceName) -> Result<Vec<String>, Refused> {
    if service.as_str() == SELF_SERVICE {
        return Err(Refused::new(
            Refusal::SelfService,
            format!("{service} runs this daemon: its package manager restarts it"),
        ));
    }
    let _guard = ctx
        .locks
        .take_for(service, Holder::Restart)
        .map_err(|held| {
            Refused::new(
                Refusal::Busy,
                format!("{service} is locked by {}", held.holder),
            )
        })?;
    refuse_a_halt_or_an_update(ctx, service)?;
    let up = units_up(ctx, service)?;
    for unit in &up {
        ctx.units
            .stop_unit(unit)
            .map_err(|e| failed(service, "stop", unit, &e))?;
        ctx.units
            .start_unit(unit)
            .map_err(|e| failed(service, "start", unit, &e))?;
        ctx.log(&format!(
            "level=warn restarted unit {unit} of {service}, as the coordinator ordered"
        ));
    }
    Ok(up)
}

/// The refusal of a call on `unit` that failed.
fn failed(service: &ServiceName, what: &str, unit: &str, error: &dyn Display) -> Refused {
    Refused::new(
        Refusal::RestartFailed,
        format!("{service}: the unit {unit} did not {what}: {error}"),
    )
}

/// Refuses a service that holds a halt or an update that has not finished.
fn refuse_a_halt_or_an_update(ctx: &Ctx, service: &ServiceName) -> Result<(), Refused> {
    let halted = || {
        Refused::new(
            Refusal::Halted,
            format!("{service} is held by a halt until `clear_halt`"),
        )
    };
    let held = ctx
        .halts
        .read(service)
        .map_err(|e| Refused::new(Refusal::HaltUnreadable, e))?;
    if held.is_some() {
        return Err(halted());
    }
    let record = match ctx.store(service).load() {
        Ok(Loaded::Absent) => return Ok(()),
        Ok(Loaded::Current(record)) => record,
        Ok(Loaded::Newer { schema }) => {
            return Err(Refused::new(
                Refusal::RecordNewer,
                format!("the step record of {service} has schema {schema}, newer than this daemon"),
            ));
        }
        Err(RecordError::Corrupt(why)) => {
            return Err(Refused::new(Refusal::RecordUnreadable, why));
        }
        Err(e) => return Err(Refused::new(Refusal::StoreFailed, e)),
    };
    match &record.state {
        State::Finished {
            verdict: Verdict::Halt,
            ..
        } => Err(halted()),
        State::Finished { .. } => Ok(()),
        _ => Err(Refused::new(
            Refusal::Busy,
            format!(
                "the step record of {service} holds an unfinished order to {}",
                record.target_version
            ),
        )),
    }
}

/// The `run` units of the release `current` names that the service manager says are up now.
fn units_up(ctx: &Ctx, service: &ServiceName) -> Result<Vec<String>, Refused> {
    let version =
        installed::linked_version(&ctx.dirs.packages, service, CURRENT).ok_or_else(|| {
            Refused::new(Refusal::NotInstalled, format!("{service} is not installed"))
        })?;
    let dir = ctx
        .dirs
        .packages
        .join(service.as_str())
        .join(version.as_str());
    let expected = Expected {
        name: service.clone(),
        version: version.clone(),
        platform: hostkeeper_config::platform::Platform::current(),
    };
    let manifest = crate::target::manifest(&dir, &expected, &ctx.own_version).map_err(|e| {
        Refused::new(
            Refusal::ReleaseUnreadable,
            format!("the manifest of {service} {version} cannot be read: {e}"),
        )
    })?;
    let mut up = Vec::new();
    for unit in manifest.run {
        match ctx.units.is_active(&unit) {
            Ok(true) => up.push(unit),
            Ok(false) => {}
            Err(e) => return Err(failed(service, "answer whether it is up", &unit, &e)),
        }
    }
    if up.is_empty() {
        return Err(Refused::new(
            Refusal::NothingRunning,
            format!("no run unit of {service} {version} is up"),
        ));
    }
    Ok(up)
}
