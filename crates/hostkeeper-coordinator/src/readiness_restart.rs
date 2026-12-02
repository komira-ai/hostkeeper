//! The readiness restart (`docs/design/host-updates.md`, section 3.9): a service whose manifest
//! asks for it (`Manifest.readiness`) is restarted, by a force of the version it runs, on a host
//! where it runs and does not answer its health URL.
//!
//! The coordinator reads the heartbeats of the host, under the fleet's lock, before the decision
//! of the reply. A service is *unready* in a heartbeat when it is `unhealthy` for the reason
//! `status_non_2xx` or `unreachable` (its units are up and the URL answered no 2xx, or did not
//! answer), the host is not updating it, holds no halt of it of its own, and no halt of the
//! coordinator names the host (or an operator's halt stands), the host is counted for the
//! service, nothing of the host or its group pauses self-healing ([`crate::self_heal::paused`]),
//! no standing force of an operator orders the host, the service is not the agent's own, the
//! coordinator is past its quiet start ([`crate::fleet::Fleet::is_quiet`]), the
//! heartbeat is on a transport that carries typed orders from a daemon that announced
//! [`crate::force::FEATURE`], the pick finds an entry of the version the host reports running
//! ([`crate::picks::order_of`]), and the manifest of that entry has a `readiness`
//! ([`hostkeeper_release::readiness::readiness_of`]). Any heartbeat that is not so ends the
//! window the service has been unready for: [`Tracker`] starts it again at the next that is, and
//! so it does after a silence of the host of [`DOWN_AFTER`] or more between two heartbeats.
//! The platform the entry is picked by is the one the fleet noted of the host's last heartbeat, so
//! the first heartbeat the coordinator hears of a host starts no window.
//!
//! Once a service has been unready in every heartbeat for `restart_after_secs`, and fewer than
//! `max_restarts_per_hour` restarts of it were ordered on the host in the last hour, the
//! coordinator writes the audit line `readiness_restart` (by `coordinator`, the host, the
//! service, the group and why), and only then queues a `force` of the version the host runs, with
//! the entry picked for it, the halt generation this coordinator has issued for the service (a
//! restart never raises it, so a hold the daemon has is left as it is), and the order id
//! `readiness-restart-<n>`, `n` the number of the audit entry ([`crate::auto_force`]). The host's
//! next heartbeat on a transport that carries typed orders is answered with it
//! ([`crate::orders::next`]), once. The window starts again at the restart. With the restarts of
//! the hour used up, it writes `readiness_restart_capped` once, and orders none until an hour
//! after the oldest. A write that fails queues nothing and is tried again at the next heartbeat.
//! The counts are kept in memory: a restart of the coordinator forgets them.
//!
//! The verdict of the order is taken out of the heartbeat before any rule reads it, and a verdict
//! that is not a success is audited `readiness_restart_failed` with its reason
//! ([`crate::auto_force`]).

use std::collections::BTreeMap;
use std::time::Duration;

use hostkeeper_release::readiness::readiness_of;
use hostkeeper_wire::HostId;
use hostkeeper_wire::version::Version;
use hostkeeper_wire::wire::{Health, ServiceBeat};

use crate::auto_force::{Beating, Kind, Queued};
use crate::fleet::{DOWN_AFTER, Fleet};
use crate::force::FEATURE as FORCE_FEATURE;
use crate::halt::COORDINATOR;
use crate::membership::{self, Standing};
use crate::ops::{AuditEntry, HaltOrigin, OpsError, Write};
use crate::picks::Ordered;
use crate::self_heal::paused;
use crate::service::Coordinator;

/// The audit action of a restart the coordinator ordered.
pub const ACTION: &str = "readiness_restart";

/// The audit action of the restarts of an hour used up.
pub const ACTION_CAPPED: &str = "readiness_restart_capped";

/// The audit action of a restart the host did not do.
pub const ACTION_FAILED: &str = "readiness_restart_failed";

/// The health reasons a restart answers: the units are up, and the URL gave no 2xx or no answer.
const RESTARTABLE: [&str; 2] = ["status_non_2xx", "unreachable"];

/// The hour the restarts of a service on a host are counted over.
const HOUR: Duration = Duration::from_secs(3600);

/// What the tracker says of a service of a host at a heartbeat.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Due {
    /// Nothing yet: the window is not over, or the cap was said already.
    Wait,
    /// A restart is due: the seconds the service has been unready, and the number of this restart
    /// in the hour.
    Restart { secs: u64, nth: usize },
    /// The cap is reached and not yet said: the seconds the service has been unready.
    Capped { secs: u64 },
}

/// The window of one service on one host.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
struct Watch {
    /// When the coordinator first saw the service unready in the window that is open.
    since: Option<Duration>,
    /// When the service was last seen unready: a silence of the host past [`DOWN_AFTER`] since
    /// ends the window that is open.
    last: Option<Duration>,
    /// When restarts were ordered, oldest first, not older than an hour at the last look.
    restarts: Vec<Duration>,
    /// Whether the cap was said in this episode.
    capped: bool,
}

/// The readiness restarts of the fleet: per host and service, the window, the restarts of the
/// last hour and whether the cap was said. Kept in memory only.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Tracker {
    watched: BTreeMap<(HostId, String), Watch>,
}

impl Tracker {
    /// Ends the window of the host `id` and `service` at `now`: the service is not unready. The
    /// restarts of the last hour are kept, as the cap counts them.
    fn reset(&mut self, id: &HostId, service: &str, now: Duration) {
        let key = (id.clone(), service.to_owned());
        if let Some(watch) = self.watched.get_mut(&key) {
            watch.since = None;
            watch.capped = false;
            watch.restarts.retain(|at| now.saturating_sub(*at) < HOUR);
            if watch.restarts.is_empty() {
                self.watched.remove(&key);
            }
        }
    }

    /// Ends the window of every service of the host `id` that is not in `listed`.
    fn reset_unlisted(&mut self, id: &HostId, listed: &[&str], now: Duration) {
        let gone: Vec<String> = self
            .watched
            .keys()
            .filter(|(host, service)| host == id && !listed.contains(&service.as_str()))
            .map(|(_, service)| service.clone())
            .collect();
        for service in gone {
            self.reset(id, &service, now);
        }
    }

    /// Notes that the service of the host `id` is unready at `now`, for a policy of `after`
    /// seconds and at most `max` restarts an hour, and answers what is due. The window starts
    /// again when the host was silent for [`DOWN_AFTER`] or more since the last look.
    fn observe(&mut self, id: &HostId, service: &str, now: Duration, after: u64, max: u32) -> Due {
        let watch = self
            .watched
            .entry((id.clone(), service.to_owned()))
            .or_default();
        watch.restarts.retain(|at| now.saturating_sub(*at) < HOUR);
        if watch
            .last
            .is_some_and(|last| now.saturating_sub(last) >= DOWN_AFTER)
        {
            watch.since = None;
            watch.capped = false;
        }
        watch.last = Some(now);
        let since = *watch.since.get_or_insert(now);
        let secs = now.saturating_sub(since).as_secs();
        if secs < after {
            return Due::Wait;
        }
        let used = watch.restarts.len();
        if used < usize::try_from(max).unwrap_or(usize::MAX) {
            Due::Restart {
                secs,
                nth: used.saturating_add(1),
            }
        } else if watch.capped {
            Due::Wait
        } else {
            Due::Capped { secs }
        }
    }

    /// Notes that the restart of the service of the host `id` was audited at `now`: the window
    /// starts again.
    fn restarted(&mut self, id: &HostId, service: &str, now: Duration) {
        let key = (id.clone(), service.to_owned());
        let watch = self.watched.entry(key).or_default();
        watch.restarts.push(now);
        watch.since = Some(now);
        watch.capped = false;
    }

    /// Notes that the cap of the service of the host `id` was audited.
    fn said_capped(&mut self, id: &HostId, service: &str) {
        let key = (id.clone(), service.to_owned());
        self.watched.entry(key).or_default().capped = true;
    }
}

/// The reason a restart is audited with.
fn why(secs: u64, reason: &str, rest: &str) -> String {
    format!("not ready for {secs} s ({reason}): {rest}")
}

/// What a heartbeat's entry of a service says that a restart reads: the reason it is unready,
/// when it is.
fn unready(one: &ServiceBeat) -> Option<&str> {
    let reason = one.health_reason.as_deref()?;
    (one.health == Health::Unhealthy
        && one.updating.is_none()
        && one.local_halt.is_none()
        && RESTARTABLE.contains(&reason))
    .then_some(reason)
}

impl Coordinator {
    /// Decides the readiness restarts of the host `who` from its heartbeat `beat`: for each service
    /// it lists, notes whether it is unready ([`crate::readiness_restart`]), and orders a restart
    /// when the window and the cap allow. Under the fleet's lock, before the heartbeat is decided.
    pub(crate) fn readiness_restarts(&self, fleet: &mut Fleet, beating: &Beating<'_>) {
        let Beating {
            who,
            beat,
            node,
            orders,
            now,
            ..
        } = *beating;
        let listed: Vec<&ServiceBeat> = beat.services.iter().flatten().collect();
        let names: Vec<&str> = listed.iter().map(|one| one.name.as_str()).collect();
        fleet.readiness.reset_unlisted(&who.host_id, &names, now);
        let carries = orders && node.features.iter().any(|name| name == FORCE_FEATURE);
        if !carries {
            // A force queued for the host is not kept for a heartbeat that could carry it later.
            fleet.autos.drop_queued(&who.host_id);
        }
        for one in listed {
            let plan = unready(one)
                .filter(|_| carries && !fleet.is_quiet(now))
                .and_then(|reason| self.plan_of(fleet, beating, one).map(|plan| (reason, plan)));
            let Some((reason, plan)) = plan else {
                fleet.readiness.reset(&who.host_id, &one.name, now);
                continue;
            };
            let due = fleet
                .readiness
                .observe(&who.host_id, &one.name, now, plan.after, plan.max);
            self.act(fleet, beating, one, (plan, reason), due);
        }
    }

    /// What applies to the service of `one` on the host `who`, when nothing keeps it from being
    /// restarted: it is not the agent's own, the host is counted for it and no halt names it,
    /// nothing pauses it, no operator's force orders the host, no order of it is outstanding or
    /// waits, and the manifest of the entry picked of the version the host runs asks for a
    /// readiness policy.
    fn plan_of(&self, fleet: &Fleet, beating: &Beating<'_>, one: &ServiceBeat) -> Option<Plan> {
        let Beating {
            basis,
            who,
            beat,
            node,
            now,
            ..
        } = *beating;
        let service = one.name.as_str();
        let own = beat
            .agent
            .as_ref()
            .is_some_and(|agent| agent.name.as_str() == service);
        let id = &who.host_id;
        let def = basis.services.get(service).filter(|_| !own)?;
        let group = def.group();
        let (eligible, generation) = self.ops.read(|state| {
            let counted = membership::standing(def, id, node, state, now) == Standing::Counted;
            let named = state.halt_in(group, service).is_some_and(|halt| {
                halt.origin == HaltOrigin::Operator || halt.node_id == id.as_str()
            }) || state
                .halt_seen_in(group, service)
                .iter()
                .any(|seen| seen.node_id == id.as_str());
            let forced = crate::orders::force_orders(fleet, state, &basis.services, service, id);
            (
                counted && !named && !forced,
                state.halt_generation_in(group, service),
            )
        });
        if !eligible
            || paused(def, fleet, id)
            || fleet.is_ordered(service, id, now)
            || fleet.autos.is_queued(id, service)
        {
            return None;
        }
        let ordered = crate::picks::order_of(fleet, service, &one.version, id)?;
        let policy = readiness_of(ordered.target.target().manifest.as_ref()?)?;
        Some(Plan {
            group: group.map(ToString::to_string),
            after: policy.restart_after_secs.get(),
            max: policy.max_per_hour.get(),
            running: one.version.clone(),
            ordered,
            generation,
        })
    }

    /// Acts on what is due for the service of `one`: audits, and only then queues the force; or
    /// audits the cap once.
    fn act(
        &self,
        fleet: &mut Fleet,
        beating: &Beating<'_>,
        one: &ServiceBeat,
        (plan, reason): (Plan, &str),
        due: Due,
    ) {
        let (who, now) = (beating.who, beating.now);
        let max = plan.max;
        let (action, secs, rest) = match due {
            Due::Wait => return,
            Due::Restart { secs, nth } => (
                ACTION,
                secs,
                format!("restart {nth} of at most {max} in an hour"),
            ),
            Due::Capped { secs } => (
                ACTION_CAPPED,
                secs,
                format!(
                    "{max} restarts in the last hour already; no more until an hour after the oldest"
                ),
            ),
        };
        let id = &who.host_id;
        let written = self.ops.decide_change(Write::BeforeMemory, |_| {
            let mut entry = AuditEntry::new(COORDINATOR, action);
            entry.service = Some(one.name.clone());
            entry.node_id = Some(id.to_string());
            entry.host_group = plan.group;
            entry.reason = Some(why(secs, reason, &rest));
            Ok::<_, OpsError>(entry)
        });
        match written {
            Ok(entry) if action == ACTION => {
                fleet.readiness.restarted(id, &one.name, now);
                fleet.autos.push(
                    id,
                    &one.name,
                    Queued {
                        version: plan.running,
                        ordered: plan.ordered,
                        halt_generation: plan.generation,
                        order_id: Kind::Restart.order_id(entry.seq),
                    },
                );
            }
            Ok(_) => fleet.readiness.said_capped(id, &one.name),
            Err(why) => tracing::error!(
                service = %one.name,
                node_id = %id,
                action,
                %why,
                "a readiness restart could not be audited: nothing is ordered, and it is tried again at the next heartbeat"
            ),
        }
    }
}

/// What a restart of a service of a host is, as [`Coordinator::plan_of`] finds it.
struct Plan {
    /// The group the service is of, for the audit.
    group: Option<String>,
    /// Seconds unready before a restart.
    after: u64,
    /// Restarts in an hour at most.
    max: u32,
    /// The version the host runs: the one forced.
    running: Version,
    /// What the pick found for the host at that version.
    ordered: Ordered,
    /// The halt generation this coordinator has issued for the service.
    generation: u64,
}

#[cfg(test)]
#[path = "readiness_restart_tracker_tests.rs"]
mod tracker_tests;
