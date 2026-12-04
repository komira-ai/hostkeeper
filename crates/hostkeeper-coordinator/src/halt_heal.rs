//! Halts that heal (`docs/design/host-updates.md`, section 3.9): the repair update of a halted
//! host, and the halt that clears itself when its host serves the desired version.
//!
//! A host can hold a halt of a service in two places: the coordinator's, raised by its report
//! ([`crate::halt`]; `halt` and `halt_seen` of the service's marks, in a group the group's), and
//! its own (`ServiceBeat.local_halt`), which it lifts when the generation the coordinator tells it
//! is past the one it holds. Two rules clear them, as an operator's `clear_halt` does
//! ([`crate::operate::past_held`]), audited `clear_halt` by [`crate::halt::COORDINATOR`], written
//! before memory (a write that fails leaves the halt standing, logged), decided on the heartbeat
//! of the host, under the fleet's lock, before the reply's decision:
//!
//! 1. **Retried once.** The host's halt is of a target older than the version desired for its
//!    group. A halt of the coordinator is cleared when every report it holds (the one that raised
//!    it, and each kept with it) names an older target, and the host is one of them; a host that
//!    holds only its own halt is sent a generation past it when its `last_update` is a halt of an
//!    older target (none: no retry). "Once" is no mark: the next halt of the host is at the
//!    desired version, which is not older than itself.
//! 2. **Served.** The host reports, outside an update, the desired version running and healthy,
//!    and its `last_update` is a success with the desired version as its target (a later update
//!    or force reached it: a halt raised at the desired version after its cutover, with a failed
//!    report, stands): a halt of the coordinator all the reports of which are the host's is
//!    cleared, and a host that holds its own halt is sent a generation past it.
//!
//! Neither touches a halt an operator raised ([`HaltOrigin::Operator`]), the service of the
//! agent itself, a host that is updating the service, or what [`crate::self_heal::paused`] says is
//! paused; nothing is healed in the coordinator's quiet start ([`crate::fleet::Fleet::is_quiet`]),
//! before the halts the other hosts hold are heard. The services cleared are answered to the caller, which sets the host's failed report of
//! each aside ([`crate::fleet::Fleet::set_aside_all`]) so the host is ordered the desired version
//! in the same reply (a host that holds its own halt is ordered once it has lifted it).
//!
//! **The repair is a force.** When rule 1 fires for a host whose daemon announced
//! [`crate::force::FEATURE`] on a transport that carries typed orders, no standing force of an
//! operator orders the host and the pick finds an entry of the desired version, the coordinator
//! queues, after the clear, a `force` of the desired version to the host with the generation the
//! clear issued and the order id `repair-<n>`, `n` the number of the `clear_halt` entry
//! ([`crate::auto_force`]): the host is forced to the version in the same reply, past the halt it
//! holds, which the generation lifts. A host that cannot be so forced, a JSON heartbeat or a
//! version the pick finds no entry of, is ordered the hooked update by the plan, as above. The
//! verdict of the repair force is taken out of the heartbeat; a failure is audited
//! `repair_force_failed`, and the plan then orders the hooked update of the desired version, which
//! a halt of its own at that version stands against.
//!
//! A host's own halt is sent a generation only when the one it holds is not below the one issued:
//! below it, the host lifts at its next reply already, and a second heartbeat before it has done
//! so does not issue another.

use hostkeeper_wire::HostId;
use hostkeeper_wire::version::Version;
use hostkeeper_wire::wire::{Health, LocalHalt, Outcome, Phase, UpdateResult};

use crate::auto_force::{Beating, Kind, Queued};
use crate::fleet::Fleet;
use crate::force::FEATURE as FORCE_FEATURE;
use crate::halt::COORDINATOR;
use crate::host_groups::GroupName;
use crate::membership::{self, Standing};
use crate::operate::{Lifted, lifted_entry, past_held};
use crate::ops::{HaltOrigin, OpsError, ServiceOps, Write};
use crate::picks::Ordered;
use crate::self_heal::paused;
use crate::service::Coordinator;

/// What the heartbeat of a host says of one service.
struct Seen<'a> {
    /// The version the host runs.
    version: &'a Version,
    /// Its health.
    health: Health,
    /// The halt the host holds of its own.
    local_halt: Option<&'a LocalHalt>,
    /// The last update the host ran.
    last_update: Option<&'a UpdateResult>,
}

impl Seen<'_> {
    /// The target the host's own halt is of: the target of its last update when that is a failure
    /// in the `halt` phase. None when the host holds no halt of its own or reports no such update.
    fn local_target(&self) -> Option<&Version> {
        self.local_halt?;
        self.last_update
            .filter(|last| last.outcome == Outcome::Failed && last.phase == Some(Phase::Halt))
            .map(|last| &last.target)
    }
}

/// Why a heartbeat changed no halt.
enum Unchanged {
    /// No rule applies.
    Nothing,
    /// The ops file could not be written.
    Store(OpsError),
}

impl From<OpsError> for Unchanged {
    fn from(why: OpsError) -> Self {
        Self::Store(why)
    }
}

/// The highest generation a host the fleet keeps reports holding a halt of `service` under
/// (`ServiceBeat.local_halt`); none when no host does.
pub(crate) fn held_in(fleet: &Fleet, service: &str) -> Option<u64> {
    fleet
        .occupants_of(service)
        .filter_map(|(_, host)| host.beat.local_halt.as_ref())
        .map(|halt| halt.generation)
        .max()
}

/// The standing halt in `marks` and the reports kept with it, as (host, target) pairs.
fn reports(marks: &ServiceOps) -> Vec<(&str, &Version)> {
    marks
        .halt
        .iter()
        .map(|halt| (halt.node_id.as_str(), &halt.target))
        .chain(
            marks
                .halt_seen
                .iter()
                .map(|seen| (seen.node_id.as_str(), &seen.target)),
        )
        .collect()
}

/// Lifts the halt of the host `node` as `past_held` does when `standing` (a halt of the
/// coordinator that names it stands, and goes), else its own halt alone: the generation issued is
/// one past the one the host holds, unless that is below the one issued already.
fn lift(
    marks: &mut ServiceOps,
    standing: bool,
    own: Option<u64>,
    held: Option<u64>,
) -> Option<Lifted> {
    if standing {
        return past_held(marks, held);
    }
    let own = own.filter(|own| *own >= marks.halt_generation)?;
    marks.halt_generation = own.checked_add(1)?;
    Some(Lifted::Held)
}

/// What [`mend`] did.
struct Healed {
    /// What was lifted.
    lifted: Lifted,
    /// Why, as the audit says it.
    why: String,
    /// Whether rule 1 (retried once) did it.
    retried: bool,
    /// The halt generation issued by the clear.
    generation: u64,
}

/// Heals the halt of the host `node` in `marks` if a rule applies. `held` is the highest
/// generation any host of the fleet holds a halt of the service under; `forced` whether the retry
/// is a force of the desired version. Nothing changes when it answers none.
fn mend(
    marks: &mut ServiceOps,
    node: &str,
    seen: &Seen<'_>,
    wanted: &Version,
    held: Option<u64>,
    forced: bool,
) -> Option<Healed> {
    if marks
        .halt
        .as_ref()
        .is_some_and(|halt| halt.origin == HaltOrigin::Operator)
    {
        return None;
    }
    let own = seen.local_halt.map(|halt| halt.generation);
    let held = held.max(own);
    let kept = reports(marks);
    let theirs = kept
        .iter()
        .find(|(host, _)| *host == node)
        .map(|(_, at)| *at);
    let standing = theirs.is_some();
    let older = |at: &Version| !at.at_least(wanted);
    let retried = if standing {
        theirs.filter(|_| {
            kept.iter().all(|(_, at)| older(at)) && seen.local_target().is_none_or(older)
        })
    } else {
        seen.local_target().filter(|at| older(at))
    };
    let reached = seen
        .last_update
        .is_some_and(|last| last.outcome == Outcome::Succeeded && last.target == *wanted);
    let why = if let Some(at) = retried {
        let by = if forced { " by a force" } else { "" };
        format!("retried once{by}: {wanted} is desired, newer than {at}, at which the host halted")
    } else if seen.version == wanted && seen.health == Health::Healthy && reached {
        if standing && !kept.iter().all(|(host, _)| *host == node) {
            return None;
        }
        format!("the host serves the desired version {wanted}")
    } else {
        return None;
    };
    let retried = retried.is_some();
    lift(marks, standing, own, held).map(|lifted| Healed {
        lifted,
        why,
        retried,
        generation: marks.halt_generation,
    })
}

impl Coordinator {
    /// Heals the halts the heartbeat `beat` of the host `who` shows the host holds, for the
    /// `legacy` service (its top-level facts, when one is set) and for each service it lists, that
    /// `basis` counts it in ([`crate::halt_heal`]). Answers the services cleared, whose failed
    /// report the caller sets aside. A host retried once is queued a force of the desired version
    /// when `orders` and it can be sent one (the module's doc). Under the fleet's lock, before the
    /// heartbeat is decided.
    pub(crate) fn heal_halts(
        &self,
        fleet: &mut Fleet,
        legacy: Option<&str>,
        beating: &Beating<'_>,
    ) -> Vec<String> {
        let Beating {
            basis,
            who,
            beat,
            node,
            now,
            ..
        } = *beating;
        if fleet.is_quiet(now) || !now.is_zero() {
            return Vec::new();
        }
        let top = legacy.into_iter().map(|name| {
            let seen = Seen {
                version: &beat.version,
                health: beat.health,
                local_halt: None,
                last_update: beat.last_update.as_ref(),
            };
            (name, beat.updating.is_some(), seen)
        });
        let listed = beat.services.iter().flatten().map(|one| {
            let seen = Seen {
                version: &one.version,
                health: one.health,
                local_halt: one.local_halt.as_ref(),
                last_update: one.last_update.as_ref(),
            };
            (one.name.as_str(), one.updating.is_some(), seen)
        });
        let mut cleared = Vec::new();
        for (service, updating, seen) in top.chain(listed) {
            let own = beat
                .agent
                .as_ref()
                .is_some_and(|agent| agent.name.as_str() == service);
            let Some(def) = basis.services.get(service).filter(|_| !updating && !own) else {
                continue;
            };
            let group = def.group();
            let (counted, stands) = self.ops.read(|state| {
                let standing = membership::standing(def, &who.host_id, node, state, now);
                (
                    standing == Standing::Counted,
                    state.halt_in(group, service).is_some(),
                )
            });
            if !counted
                || !(stands || seen.local_halt.is_some())
                || paused(def, fleet, &who.host_id)
            {
                continue;
            }
            let Some(wanted) = self.desired_in(basis, service).map(|want| want.version) else {
                continue;
            };
            let held = held_in(fleet, service);
            let repair = self.repair_of(fleet, beating, service, &wanted);
            let Some(healed) = self.heal(
                group,
                service,
                &who.host_id,
                &seen,
                &wanted,
                (held, repair.is_some()),
            ) else {
                continue;
            };
            cleared.push(service.to_owned());
            if healed.retried
                && let Some(ordered) = repair
            {
                fleet.autos.push(
                    &who.host_id,
                    service,
                    Queued {
                        version: wanted,
                        ordered,
                        halt_generation: healed.generation,
                        order_id: Kind::Repair.order_id(healed.seq),
                    },
                );
            }
        }
        cleared
    }

    /// What a repair force of `service` at `wanted` to the host `who` would carry, when the host
    /// can be sent one: the heartbeat is on a transport that carries typed orders, its daemon
    /// announced [`crate::force::FEATURE`], no standing force of an operator orders it, and the
    /// pick finds an entry of the version for it.
    fn repair_of(
        &self,
        fleet: &Fleet,
        beating: &Beating<'_>,
        service: &str,
        wanted: &Version,
    ) -> Option<Ordered> {
        let Beating {
            basis,
            who,
            node,
            orders,
            ..
        } = *beating;
        let id = &who.host_id;
        let can = orders && node.features.iter().any(|name| name == FORCE_FEATURE);
        let operators = || {
            self.ops.read(|state| {
                crate::orders::force_orders(fleet, state, &basis.services, service, id)
            })
        };
        if !can || operators() {
            return None;
        }
        crate::picks::order_of(fleet, service, wanted, id)
    }

    /// Heals the halt of `service` in `group` the host `id` holds ([`mend`]), on the marks as they
    /// stand under the writers' lock; written first, so a write that fails leaves the halt
    /// standing. Answers what was cleared, none when nothing was. `held` is the highest generation
    /// a host holds the service under, and whether the retry is a force.
    fn heal(
        &self,
        group: Option<&GroupName>,
        service: &str,
        id: &HostId,
        seen: &Seen<'_>,
        wanted: &Version,
        (held, forced): (Option<u64>, bool),
    ) -> Option<Cleared> {
        let node = id.to_string();
        let mut done = None;
        let changed = self.ops.decide_change(Write::BeforeMemory, |state| {
            let healed = state.edit_marks_in(group, service, |marks| {
                mend(marks, &node, seen, wanted, held, forced)
            });
            let healed = healed.ok_or(Unchanged::Nothing)?;
            let mut entry = lifted_entry(COORDINATOR, service, group, &healed.lifted, &healed.why);
            entry.node_id = Some(node.clone());
            done = Some((healed.retried, healed.generation));
            Ok(entry)
        });
        match changed {
            Ok(entry) => done.map(|(retried, generation)| Cleared {
                retried,
                generation,
                seq: entry.seq,
            }),
            Err(Unchanged::Store(why)) => {
                tracing::error!(
                    service,
                    node_id = %node,
                    %why,
                    "a halt that should heal could not be cleared: it stands"
                );
                None
            }
            Err(Unchanged::Nothing) => None,
        }
    }
}

/// A halt [`Coordinator::heal`] cleared.
struct Cleared {
    /// Whether rule 1 cleared it.
    retried: bool,
    /// The halt generation the clear issued.
    generation: u64,
    /// The number of the `clear_halt` audit entry.
    seq: u64,
}
