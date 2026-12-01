//! The forces the coordinator orders by itself (`docs/design/host-updates.md`, section 3.9): the
//! readiness restart, a force of the version the host runs ([`crate::readiness_restart`]), and the
//! repair update, a force of the desired version to a host that halted at an older one
//! ([`crate::halt_heal`]).
//!
//! Each is audited before it is queued, and is sent once, on the next reply of a transport that
//! carries typed orders to a daemon that announced [`crate::force::FEATURE`], after an `abort` and a
//! `clear_record` and before an operator's standing force ([`crate::orders::next`]). The
//! order id names the kind and the number of the audit entry: `readiness-restart-<n>` and
//! `repair-<n>`. The id is never `force-<generation>`, the id of an operator's force, so a daemon
//! that holds a pin tells the two apart.
//!
//! The verdict of such an order, the service's `last_update` under its order id, is taken out of
//! the heartbeat before any rule reads it ([`Coordinator::take_order_verdicts`]), so it never lifts
//! `failed_here` of a host that failed the desired version, never counts toward a rollback, never
//! raises a halt and never becomes the standing verdict. It is acknowledged as any order's. A
//! verdict that is not the outcome `succeeded` (a refusal among them) is audited, once for each
//! order, as `readiness_restart_failed` or `repair_force_failed`, with its reason.

use std::collections::BTreeMap;

use hostkeeper_wire::HostId;
use hostkeeper_wire::version::Version;
use hostkeeper_wire::wire::{Heartbeat, Outcome, UpdateResult};

use std::time::Duration;

use crate::fleet::{Fleet, Node};
use crate::group_scope::Basis;
use crate::halt::COORDINATOR;
use crate::identity::Identity;
use crate::ops::{AuditEntry, OpsError, Write};
use crate::orders::Order;
use crate::picks::Ordered;
use crate::service::Coordinator;
use crate::verdict_file::Heard;

/// The audit action of a repair force the host did not do.
pub const ACTION_REPAIR_FAILED: &str = "repair_force_failed";

/// The prefix of the order id of a readiness restart.
const RESTART_PREFIX: &str = "readiness-restart-";

/// The prefix of the order id of a repair force.
const REPAIR_PREFIX: &str = "repair-";

/// The heartbeat of a host as the rules that order a force by themselves read it: the basis it is
/// decided over, the host, what it said, how it is counted, whether its transport carries typed
/// orders, and the time.
#[derive(Clone, Copy)]
pub(crate) struct Beating<'a> {
    pub(crate) basis: &'a Basis<'a>,
    pub(crate) who: &'a Identity,
    pub(crate) beat: &'a Heartbeat,
    pub(crate) node: &'a Node,
    /// Whether the heartbeat is on a transport that carries typed orders.
    pub(crate) orders: bool,
    pub(crate) now: Duration,
}

impl<'a> Beating<'a> {
    /// The heartbeat `beat` of `who`, counted as `node`, at `now`; `orders` says whether it is on a
    /// transport that carries typed orders.
    pub(crate) const fn new(
        basis: &'a Basis<'a>,
        who: &'a Identity,
        beat: &'a Heartbeat,
        (node, orders): (&'a Node, bool),
        now: Duration,
    ) -> Self {
        Self {
            basis,
            who,
            beat,
            node,
            orders,
            now,
        }
    }
}

/// Which of the coordinator's own forces an order is.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Kind {
    /// A force of the version the host runs.
    Restart,
    /// A force of the desired version to a host that halted at an older one.
    Repair,
}

impl Kind {
    /// The prefix of the order ids of this kind.
    const fn prefix(self) -> &'static str {
        match self {
            Self::Restart => RESTART_PREFIX,
            Self::Repair => REPAIR_PREFIX,
        }
    }

    /// The audit action of a force of this kind the host did not do.
    const fn failed(self) -> &'static str {
        match self {
            Self::Restart => crate::readiness_restart::ACTION_FAILED,
            Self::Repair => ACTION_REPAIR_FAILED,
        }
    }

    /// The order id of the force of this kind audited as the entry `seq`.
    pub(crate) fn order_id(self, seq: u64) -> String {
        format!("{}{seq}", self.prefix())
    }

    /// The kind the order id `text` is of, when it is `<prefix><digits>`.
    fn of(text: &str) -> Option<Self> {
        [Self::Restart, Self::Repair].into_iter().find(|kind| {
            text.strip_prefix(kind.prefix())
                .is_some_and(|seq| !seq.is_empty() && seq.bytes().all(|b| b.is_ascii_digit()))
        })
    }
}

/// The kind of force `report` is the verdict of, if it is of one.
fn kind_of(report: &UpdateResult) -> Option<Kind> {
    report
        .order_id
        .as_ref()
        .and_then(|id| Kind::of(id.as_str()))
}

/// Whether `report` is the verdict of a force the coordinator ordered by itself.
#[must_use]
pub(crate) fn is_verdict(report: &UpdateResult) -> bool {
    kind_of(report).is_some()
}

/// A force queued for a host and a service.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Queued {
    /// The version forced.
    pub(crate) version: Version,
    /// What the pick found for the host at that version.
    pub(crate) ordered: Ordered,
    /// The halt generation the order carries.
    pub(crate) halt_generation: u64,
    /// The order id.
    pub(crate) order_id: String,
}

impl Queued {
    /// The order, of `service`, at the try `order_try`.
    pub(crate) fn into_order(self, service: String, order_try: u64) -> Order {
        Order::Force {
            service,
            version: self.version,
            digest: self.ordered.package.digest,
            index_digest: self.ordered.package.index_digest,
            halt_generation: self.halt_generation,
            order_id: self.order_id,
            order_try,
            target: Some(self.ordered.target),
        }
    }
}

/// The forces of the coordinator's own that wait to be sent, and the order id of the last verdict
/// audited as failed for each host and service. Kept in memory only.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Queue {
    queued: BTreeMap<(HostId, String), Queued>,
    audited: BTreeMap<(HostId, String), String>,
}

impl Queue {
    /// Whether a force waits for the host `id` and `service`.
    pub(crate) fn is_queued(&self, id: &HostId, service: &str) -> bool {
        self.queued.contains_key(&(id.clone(), service.to_owned()))
    }

    /// Queues `force` for the host `id` and `service`, in place of one that waits.
    pub(crate) fn push(&mut self, id: &HostId, service: &str, force: Queued) {
        self.queued.insert((id.clone(), service.to_owned()), force);
    }

    /// Drops every force queued for the host `id`: its last heartbeat cannot carry one.
    pub(crate) fn drop_queued(&mut self, id: &HostId) {
        self.queued.retain(|(host, _), _| host != id);
    }

    /// Takes the force queued for the host `id`, the first by service name: the service and the
    /// force. Taken, it is not sent again.
    pub(crate) fn take(&mut self, id: &HostId) -> Option<(String, Queued)> {
        let key = self.queued.keys().find(|(host, _)| host == id).cloned()?;
        self.queued
            .remove_entry(&key)
            .map(|((_, service), force)| (service, force))
    }

    /// Takes the verdict of a force of the coordinator's own out of each service entry of `beat`,
    /// so that no rule reads it, and answers each, with its service.
    fn take_verdicts(beat: &mut Heartbeat) -> Vec<(String, UpdateResult)> {
        beat.services
            .iter_mut()
            .flatten()
            .filter_map(|one| {
                let report = one.last_update.take_if(|report| is_verdict(report))?;
                Some((one.name.clone(), report))
            })
            .collect()
    }
}

impl Coordinator {
    /// Takes the verdicts of the orders an operator or the coordinator gave that say nothing of a
    /// release (a `clear_record`'s, a readiness restart's, a repair force's) out of `beat` of the
    /// host `id`, and answers them, each with its service, to be acknowledged. A force that was not
    /// done is audited, once.
    pub(crate) fn take_order_verdicts(
        &self,
        fleet: &mut Fleet,
        basis: &Basis<'_>,
        id: &HostId,
        legacy: Option<&str>,
        beat: &mut Heartbeat,
    ) -> Vec<Heard> {
        let mut taken = fleet.clear_records.take_verdicts(id, legacy, beat);
        for (service, report) in Queue::take_verdicts(beat) {
            let key = (id.clone(), service.clone());
            let ordered = report.order_id.as_ref().map(|id| id.as_str().to_owned());
            let kind = kind_of(&report);
            if let Some(kind) = kind
                && report.outcome != Outcome::Succeeded
                && fleet.autos.audited.get(&key) != ordered.as_ref()
            {
                let group = basis.services.get(&service).and_then(|def| def.group());
                let mut entry = AuditEntry::new(COORDINATOR, kind.failed());
                entry.service = Some(service.clone());
                entry.node_id = Some(id.to_string());
                entry.host_group = group.map(ToString::to_string);
                entry.reason = Some(report.reason.as_ref().map_or_else(
                    || "no_reason".to_owned(),
                    |reason| reason.as_str().to_owned(),
                ));
                match self
                    .ops
                    .try_change(Write::BeforeMemory, entry, |_| Ok::<_, OpsError>(()))
                {
                    Ok(_) => {
                        fleet.autos.audited.extend(ordered.map(|id| (key, id)));
                    }
                    Err(why) => tracing::error!(
                        service,
                        node_id = %id,
                        %why,
                        "a force the host did not do could not be audited; its verdict is acknowledged unaudited"
                    ),
                }
            }
            taken.push((service, Some(report)));
        }
        taken
    }
}

#[cfg(test)]
#[path = "auto_force_tests.rs"]
mod tests;
