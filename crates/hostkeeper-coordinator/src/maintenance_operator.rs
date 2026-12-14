//! The handlers of `Maintenance.RetryHost` and `Maintenance.PutBack` of `hostkeeper.operator.v1`
//! (docs/design/maintenance-updates.md, sections 5.4 and 5.7), each with the operator's
//! credential only: what an operator asks of a host whose turn halted.
//!
//! Neither call reaches the host. Each stores the act on the host's turn
//! ([`crate::maintenance_runs::RunHost::queue`]: the act and a new try of the order that took the
//! turn) and audits it, `maintenance_retry_host` or `maintenance_put_back`, with the host as the
//! entry's `node_id`, the turn's group as its `host_group` when it has one, and the caller's
//! reason followed by `run <id>`, in one change.
//! The host's next heartbeat is then sent the order ([`crate::decide_maintenance`]), at each
//! heartbeat until its daemon reports the turn at another step; the daemon acts at most once, since
//! it refuses an older try and a turn that is not halted. The answer is the host's turn as stored,
//! still halted.
//!
//! A `PutBack` of a repair turn that has not drained (the coordinator's cordon of a host for
//! repair, docs/design/host-health-alerts.md section 6: waiting, or staging, refused among it) has
//! no drained service for its daemon to resume: the turn ends at once, done with the reason `put
//! back before it drained` ([`crate::maintenance_runs::RunHost::put_back_undrained`]), and the
//! cordon with it; nothing is sent to the host. Audited, and written to the host's log, as every
//! put back; the answer is the turn ended.
//!
//! A call refuses, and changes nothing, `invalid_request` for a run id, a host id or a reason that
//! breaks its rule, `notes_required` for a `PutBack` with no reason (none, or only blank: the
//! reason is the put back's notes, required for every turn, docs/design/host-health-alerts.md
//! section 5.2), `unknown_run`, `repair_run` for a `RetryHost` of a repair run (the coordinator's
//! cordon of a host for repair, which ends only by a put back), `run_ended` for a `RetryHost` of a
//! run that has ended (cancelled, done or past its window: a `PutBack` of a host still halted in
//! such a run is taken), `not_in_run` for a host the run does not hold, and `not_halted` for a
//! host whose stored step is not halted (a host not back included), but for a `PutBack` of a
//! repair turn that has not drained. A call repeated while the host is still halted queues the act
//! again under a newer try, in place of the one queued.
//!
//! A `PutBack` taken writes its reason to the host's hardware event log too, after the change: a
//! `note` record by the operator (source `operator`, `raw` `put_back <run id>`, its message the
//! reason cut to the record's 120 bytes), so the log holds what was done when the host went back
//! into service. Its id is made from the host, the run, the second, the operator and the reason,
//! so the same call in one second writes one record. A note the log refuses is logged: the put
//! back stands, and its audit entry holds the reason.

use hostkeeper_proto::hostkeeper::operator::v1 as proto;
use hostkeeper_proto::hostkeeper::operator::v1::MaintenanceRefusal as Refusal;
use hostkeeper_wire::HostId;

use crate::audit_actions::{MAINTENANCE_PUT_BACK, MAINTENANCE_RETRY_HOST};
use crate::hardware_log::Record;
use crate::log_records::{CODE_NOTE, SOURCE_OPERATOR, digest_id};
use crate::maintenance_runs::{Act, Step};
use crate::maintenance_service::{host_proto, run_id};
use crate::operator::{Caller, entry_proto, valid_reason};
use crate::ops::{AuditEntry, Write};
use crate::service::Coordinator;

/// The note of `by`'s put back of `host` in the run `run_id` at `unix` with `reason`, read in the
/// boot `boot_id` (empty when unknown).
fn put_back_note(
    host: &HostId,
    run_id: &str,
    by: &str,
    reason: &str,
    unix: u64,
    boot_id: &str,
) -> Record {
    Record {
        host_id: host.as_str().to_owned(),
        event_id: digest_id(
            "note",
            &[
                host.as_str(),
                "put_back",
                run_id,
                &unix.to_string(),
                by,
                reason,
            ],
        ),
        time_unix: unix,
        boot_id: boot_id.to_owned(),
        component: "host".to_owned(),
        severity: "info".to_owned(),
        state: "event".to_owned(),
        source: SOURCE_OPERATOR.to_owned(),
        code: CODE_NOTE.to_owned(),
        message: reason.to_owned(),
        raw: format!("put_back {run_id}"),
        by: by.to_owned(),
        ..Record::default()
    }
}

impl Coordinator {
    /// `Maintenance.RetryHost` of `request`, by `caller`: the halted host's daemon is ordered the
    /// turn's failed step again, under a new try, at its next heartbeats.
    ///
    /// # Errors
    /// `unauthorized` and `forbidden`; `invalid_request`: not a run id, not a host id, or a reason
    /// that breaks its rule; `unknown_run`; `repair_run`; `run_ended`; `not_in_run`;
    /// `not_halted`; `store_failed`; `audit_unavailable`.
    pub(crate) fn maintenance_retry_host(
        &self,
        caller: &Caller,
        request: proto::RetryMaintenanceHostRequest,
    ) -> Result<proto::RetryMaintenanceHostResponse, Refusal> {
        let (host, entry) = self.queue_act(
            caller,
            [
                request.run_id.as_str(),
                request.host_id.as_str(),
                request.reason.as_str(),
            ],
            Act::Retry,
        )?;
        Ok(proto::RetryMaintenanceHostResponse {
            host,
            entry: Some(entry),
        })
    }

    /// `Maintenance.PutBack` of `request`, by `caller`: the halted host's daemon is ordered to run
    /// the drained services' `resume` and leave the update as far as it got, under a new try, at
    /// its next heartbeats. Taken in a run that has ended too, and for a host cordoned for repair,
    /// whose turn, when it has not drained (waiting, staging or refused), ends at once instead.
    /// The reason, the put back's notes, is written to the host's hardware event log as well.
    ///
    /// # Errors
    /// `unauthorized` and `forbidden`; `invalid_request`: not a run id, not a host id, or a reason
    /// over 256 bytes or with a control character; `notes_required`: no reason, or only blank;
    /// `unknown_run`; `not_in_run`; `not_halted`; `store_failed`; `audit_unavailable`.
    pub(crate) fn maintenance_put_back(
        &self,
        caller: &Caller,
        request: proto::PutBackMaintenanceHostRequest,
    ) -> Result<proto::PutBackMaintenanceHostResponse, Refusal> {
        let (host, entry) = self.queue_act(
            caller,
            [
                request.run_id.as_str(),
                request.host_id.as_str(),
                request.reason.as_str(),
            ],
            Act::PutBack,
        )?;
        Ok(proto::PutBackMaintenanceHostResponse {
            host,
            entry: Some(entry),
        })
    }

    /// Queues `act` on the halted host of the run, by `caller`, and audits it in the same change:
    /// `fields` are the run id, the host id and the reason of the request. Answers the host's
    /// turn as [`crate::maintenance_runs::Run::shown`] leaves it, and the entry.
    ///
    /// # Errors
    /// As [`Self::maintenance_retry_host`], but `run_ended` only for a `Retry`.
    fn queue_act(
        &self,
        caller: &Caller,
        fields: [&str; 3],
        act: Act,
    ) -> Result<(Option<proto::MaintenanceHost>, proto::AuditEntry), Refusal> {
        let by = caller.operator()?;
        let [run, host, reason] = fields;
        let id = run_id(run)?;
        let host: HostId = host.parse().map_err(|_| Refusal::InvalidRequest)?;
        if act == Act::PutBack && reason.trim().is_empty() {
            return Err(Refusal::NotesRequired);
        }
        let reason = valid_reason(reason).ok_or(Refusal::InvalidRequest)?;
        let action = match act {
            Act::Retry => MAINTENANCE_RETRY_HOST,
            Act::PutBack => MAINTENANCE_PUT_BACK,
        };
        let now = self.ops.unix_now();
        let mut entry = AuditEntry::new(by, action);
        entry.node_id = Some(host.as_str().to_owned());
        entry.reason = Some(format!("{reason} run {id}"));
        let mut answered = None;
        let done = self.ops.decide_change(Write::BeforeMemory, |state| {
            let run = state
                .maintenance_runs
                .iter_mut()
                .find(|run| run.id == id)
                .ok_or(Refusal::UnknownRun)?;
            if act == Act::Retry && run.is_repair() {
                return Err(Refusal::RepairRun);
            }
            if act == Act::Retry && run.ended_at(now) {
                return Err(Refusal::RunEnded);
            }
            let at = run
                .hosts
                .iter()
                .position(|held| held.host_id == host.as_str())
                .ok_or(Refusal::NotInRun)?;
            let repair = run.is_repair();
            let held = &mut run.hosts[at];
            match (act, held.step) {
                (_, Step::Halted) => held.queue(act),
                (Act::PutBack, Step::Waiting | Step::Staging) if repair => {
                    held.put_back_undrained(now);
                }
                _ => return Err(Refusal::NotHalted),
            }
            let held = &run.hosts[at];
            entry.host_group = Some(held.host_group.clone()).filter(|group| !group.is_empty());
            answered = Some(host_proto(&run.shown(held, now)));
            Ok(entry)
        })?;
        if act == Act::PutBack {
            let boot = self
                .health
                .reports
                .last(&host)
                .map(|health| health.boot_id)
                .unwrap_or_default();
            let note = put_back_note(&host, id, by.name(), &reason, now, &boot);
            if let Err(why) = self.write_own_records(&host, vec![note]) {
                tracing::error!(
                    %why,
                    host = %host,
                    run = %id,
                    "a put back's notes were not written to the host's log; its audit entry holds them"
                );
            }
        }
        Ok((answered, entry_proto(&done)))
    }
}

#[cfg(test)]
#[path = "maintenance_operator_tests.rs"]
mod tests;
