//! `Enrollment.List`, `Enrollment.Approve` and `Enrollment.Reject` of `hostkeeper.operator.v1`,
//! as plain functions over its messages, as the other operator calls are ([`crate::operator`]). A transport (the
//! gRPC services, or the JSON gateway) finds the caller from the bearer
//! ([`Coordinator::caller`]) before it reads the request, and hands the call here.
//!
//! They take the operator token only: a valid CI token is `forbidden`, and no token or any
//! other `unauthorized`, before the request is looked at; nothing is audited for them, since
//! no operator made the call. The work is [`Enrollment::list`], [`Enrollment::approve`], which
//! audits each approval and each refused one under the name of the operator's token, and
//! [`Enrollment::reject`], which audits the first rejection of a request. A coordinator without
//! `--enrollment-dir` has no pending request.
//!
//! An approval of a request that matches one record of the host inventory is made as that
//! record's host id, read from the ops file when the call is made: an empty host id is it, and
//! another host id is `record_mismatch` unless the approval replaces (a record removed or added
//! while the call runs is seen at the next call). A request that matches a record another
//! pending request matches is contested: the list names the others on it, and its approval is
//! `record_contested` until all but one are rejected (a request posted while the call runs is
//! seen at the next call).
//!
//! A request that matches an open inventory record exactly is not left to an operator: the
//! coordinator approves it itself, as the record's host id and role (or group), with no service, when it is
//! posted ([`Coordinator::enroll`]) and when the record is added or opened
//! ([`Coordinator::add_record`], [`Coordinator::open_record`]); the conditions are
//! [`Enrollment::approve_by_record`]'s. What waits for an operator is listed with the record's
//! state (`record_state`, `record_approve_until_unix`).
//!
//! From a coordinator that holds host groups, an approval puts its host in a group
//! (`docs/design/hostgroups.md` section 1.2, [`Enrollment::approve`]) and names no services:
//! the group decides what the host runs. The group named is checked and the approval written
//! under the fleet's lock, which `HostGroups.Remove` checks under, so no approval lands in a
//! group being removed; so is an approval by a record ([`Coordinator::enroll`],
//! [`Coordinator::add_record`], [`Coordinator::open_record`]). A coordinator that holds none
//! approves by role and services, as before groups, and refuses a `host_group`
//! (`unknown_host_group`), with enrollment or without.
//!
//! An approval by role assigns the services it names to the host it approves
//! ([`Coordinator::assign_host`], the one path by which `Services.Assign` of a host assigns
//! too), after the approval is recorded: each service is one audit entry `assign`. An
//! assignment that cannot be written is logged and leaves the approval standing; the operator
//! assigns the services with `Services.Assign`. A Mac's `Enroll` ([`Coordinator::enroll`]) carries no approval by a nonce
//! any more (the nonce is ignored), so it waits for an operator or a record. An approval by a
//! record assigns none, nor does one by group.

use std::collections::BTreeMap;

use hostkeeper_enrollment::names::KeyHash;
use hostkeeper_proto::hostkeeper::agent::v1::{EnrollRequest, EnrollResponse, EnrollState};
use hostkeeper_proto::hostkeeper::operator::v1 as proto;
use hostkeeper_proto::hostkeeper::operator::v1::EnrollmentRefusal;
use hostkeeper_wire::{HostId, RoleName};

use crate::enrollment::{ByRecord, Enrollment, RpcError};
use crate::host_groups::GroupName;
use crate::inventory::show_match;
use crate::layout::{Kind, Layout, LayoutError, Subject};
use crate::operator::{Caller, entry_proto};
use crate::operator_layout::placement_of;
use crate::ops::AuditBy;
use crate::ops::Write;
use crate::service::Coordinator;

impl Coordinator {
    /// `Enrollment.List`: the requests waiting for an operator ([`Enrollment::list`]), each
    /// with its match against the host inventory ([`crate::inventory::show_match`], with where
    /// the record's window stands at the time of the call) and, when it
    /// is contested, the other pending requests that match its record
    /// ([`Enrollment::contests`]).
    ///
    /// # Errors
    /// `unauthorized`, `forbidden`, `invalid_request` (a page token), `store_failed`.
    pub fn enrollment_list(
        &self,
        caller: &Caller,
        request: &proto::ListPendingRequest,
    ) -> Result<proto::ListPendingResponse, EnrollmentRefusal> {
        caller.operator()?;
        let Some(enrollment) = self.enrollment() else {
            return Ok(proto::ListPendingResponse::default());
        };
        let mut listed = enrollment.list(request)?;
        let now = self.ops.unix_now();
        let records = self.ops.read(|state| state.inventory.clone());
        let by_group = self.desired.in_group_mode();
        // An expired request is not pending, so no contest names it.
        let contested: BTreeMap<String, Vec<String>> = enrollment
            .contests(&records)?
            .into_iter()
            .map(|(id, others)| (id.to_hex(), others.iter().map(KeyHash::to_hex).collect()))
            .collect();
        for pending in &mut listed.requests {
            show_match(pending, &records, now, by_group);
            if let Some(others) = contested.get(&pending.request_id) {
                pending.contested_by.clone_from(others);
            }
        }
        Ok(listed)
    }

    /// `Enrollment.Approve`: approves a pending request as the role and services it names,
    /// which must be services this coordinator manages, or, from a coordinator that holds host
    /// groups, in the group it names, and as the host id it names or, for a request that
    /// matches one inventory record, that record's ([`Enrollment::approve`]), under the fleet's
    /// lock; writes the host's inventory record from its claims when none matches it
    /// ([`Coordinator::record_approved`]), and moves a place the layout gave the host to that
    /// record; and assigns the services to the host ([`Coordinator::assign_host`]). The answer
    /// names the host id approved. The host gets its certificate at its next `Poll`, never in
    /// this answer.
    ///
    /// # Errors
    /// `unauthorized`, `forbidden`, and the refusals of [`Enrollment::approve`]; without
    /// enrollment, `unknown_host_group` for a `host_group` the coordinator does not hold, else
    /// `unknown_request`.
    pub fn enrollment_approve(
        &self,
        caller: &Caller,
        request: proto::ApproveRequest,
    ) -> Result<proto::ApproveResponse, EnrollmentRefusal> {
        let by = caller.operator()?;
        let Some(enrollment) = self.enrollment() else {
            let held = request
                .host_group
                .parse::<GroupName>()
                .ok()
                .and_then(|name| self.desired.host_group(&name));
            return Err(if request.host_group.is_empty() || held.is_some() {
                EnrollmentRefusal::UnknownRequest
            } else {
                EnrollmentRefusal::UnknownHostGroup
            });
        };
        let known = |name: &str| self.services.get(name).is_some();
        let (role, services) = (request.role.clone(), request.services.clone());
        let records = self.ops.read(|state| state.inventory.clone());
        let approved = if request.rack.is_empty() && request.placement_sled.is_empty() {
            if request.placement_u != 0
                || request.placement_height_u != 0
                || request.placement_slot.is_some()
            {
                return Err(EnrollmentRefusal::PlacementInvalid);
            }
            let approved = {
                let _fleet = self.lock_fleet();
                let approved = enrollment.approve(by, request, &known, &records)?;
                self.record_approved(approved.host_id.as_str());
                approved
            };
            // Out of the fleet's lock: the layout's is taken before it. A host the approval left
            // without a record keeps its place.
            self.place_with_record(approved.host_id.as_str());
            approved
        } else {
            self.approve_placed(by, enrollment, request, &known, &records)?
        };
        // An approval by group names none.
        if !services.is_empty() {
            self.assign_approved(by, approved.host_id.as_str(), &role, &services);
        }
        Ok(proto::ApproveResponse {
            host_id: approved.host_id.to_string(),
            certificate_issued_at_poll: true,
            entry: approved.entry.as_ref().map(entry_proto),
        })
    }

    /// The approval of `request`, which names a rack, with the placement it asks for made in the
    /// same step: both are judged first (the placement against the layout as it is, under the
    /// layout's lock, which the approval runs inside, before the layout's edit is begun), so a
    /// placement that cannot be made refuses the approval and nothing changes. The placement is
    /// then made in the layout's edit, on the layout as the edit read it, of the inventory entry
    /// the approved host id names (the one the approval wrote from the host's claims, when none
    /// matched it: a place the host held as itself goes to it), else of the host; once it is
    /// written it is audited as `layout_place`. A placement the layout as read no longer allows,
    /// or that the store cannot write, leaves the approval standing, logged: place the host from
    /// the lab view.
    fn approve_placed(
        &self,
        by: &(impl AuditBy + ?Sized),
        enrollment: &Enrollment,
        request: proto::ApproveRequest,
        known: &dyn Fn(&str) -> bool,
        records: &[crate::inventory::InventoryRecord],
    ) -> Result<crate::enrollment::Approved, EnrollmentRefusal> {
        // The place: a slot of a sled (`placement_sled`, `placement_slot`), or a new one-slot
        // sled at a U of a rack (`rack`, `placement_u`, `placement_height_u`); never both.
        let (rack, u, height_u) = (
            request.rack.clone(),
            request.placement_u,
            request.placement_height_u,
        );
        let (sled, slot) = (request.placement_sled.clone(), request.placement_slot);
        let by_sled = !sled.is_empty();
        let whole = if by_sled {
            rack.is_empty() && u == 0 && height_u == 0
        } else {
            slot.is_none() && u != 0 && height_u != 0
        };
        if !whole {
            return Err(EnrollmentRefusal::PlacementInvalid);
        }
        let place = |held: &Layout, subject: Subject| {
            if by_sled {
                held.with_sled_placement(&subject, &sled, slot)
            } else {
                held.with_placement(placement_of(subject, &rack, u, height_u))
            }
        };
        // Only the place is judged ahead of the approval; the subject's own rules are the approval's.
        let probe = Subject {
            kind: Kind::Host,
            id: "probe".to_owned(),
        };
        let mut refused = None;
        let mut done = None;
        // The approval is made under the layout's lock, before the layout's edit is begun: it
        // waits for the fleet's lock and makes edits of its own (the enrollment's, the inventory
        // record's), each of which may queue for the rollout gate, which the layout's edit holds
        // from its beginning. Only the placement is made in the edit, on the layout as the edit
        // read it, and its audit line once it is written.
        let placed = self.layout().change_after(
            |held| {
                place(held, probe.clone())?;
                let approved = {
                    let _fleet = self.lock_fleet();
                    let approved = enrollment.approve(by, request.clone(), known, records);
                    if let Ok(approved) = &approved {
                        self.record_approved(approved.host_id.as_str());
                    }
                    approved
                };
                let approved = approved.map_err(|refusal| {
                    refused = Some(refusal);
                    LayoutError::Invalid(String::new())
                })?;
                let id = approved.host_id.to_string();
                done = Some(approved);
                Ok(id)
            },
            |held, id| {
                let recorded = self
                    .ops
                    .read(|state| state.inventory.iter().any(|record| record.host_id == id));
                let host = Subject {
                    kind: Kind::Host,
                    id: id.clone(),
                };
                let (kind, from) = if recorded {
                    // A host placed as itself before it had a record (one approved again with
                    // `replace`) leaves that place for the record's.
                    let record = Subject {
                        kind: Kind::Inventory,
                        id: id.clone(),
                    };
                    (Kind::Inventory, held.with_place_moved(&host, &record))
                } else {
                    (Kind::Host, Ok(None))
                };
                let subject = Subject { kind, id };
                let key = subject.key();
                let made = from.and_then(|from| place(from.as_ref().unwrap_or(held), subject))?;
                Ok((made.0, key))
            },
        );
        if let Some(refusal) = refused {
            return Err(refusal);
        }
        match (done, placed) {
            (Some(approved), Ok(key)) => {
                let entry = Self::place_entry(by, &key);
                if let Err(why) = self.ops.change(Write::BeforeMemory, entry, |_| {}) {
                    tracing::error!(%why, "the audit line of an approval's placement was not written");
                }
                Ok(approved)
            }
            (Some(approved), Err(why)) => {
                tracing::error!(%why, "an approval's placement was not written: place the host from the lab view");
                Ok(approved)
            }
            (None, placed) => Err(placed.err().map_or(EnrollmentRefusal::StoreFailed, |why| {
                placement_refusal(&why)
            })),
        }
    }

    /// `Enroll` of `hostkeeper.agent.v1.Coordinator` over `enrollment`, this coordinator's
    /// ([`Enrollment::enrolled`]): a request still pending (a new one or a
    /// repost) is tried against the host inventory ([`Enrollment::approve_by_record`]), under
    /// the fleet's lock; one it approves is answered as one already approved (`UNSPECIFIED`:
    /// poll it).
    ///
    /// # Errors
    /// As [`Enrollment::enrolled`].
    pub fn enroll(
        &self,
        enrollment: &Enrollment,
        request: EnrollRequest,
    ) -> Result<EnrollResponse, RpcError> {
        let mut enrolled = enrollment.enrolled(request)?;
        if enrolled.response.state == EnrollState::Pending as i32 {
            self.approve_posted(enrollment, &enrolled.request_id, &mut enrolled.response);
        }
        Ok(enrolled.response)
    }

    /// Tries the pending request `request_id` against the host inventory; when the record
    /// approves it the answer `response` becomes the one of a request already approved.
    fn approve_posted(
        &self,
        enrollment: &Enrollment,
        request_id: &KeyHash,
        response: &mut EnrollResponse,
    ) {
        let _fleet = self.lock_fleet();
        let records = self.ops.read(|state| state.inventory.clone());
        if let ByRecord::Approved { .. } = enrollment.approve_by_record(request_id, &records) {
            response.state = EnrollState::Unspecified as i32;
        }
    }

    /// Assigns `services` to `host_id` of `role`, just approved by `by`
    /// ([`Coordinator::assign_host`]). The approval checked the host id, the role and the
    /// services by the same rules; an assignment refused is logged and leaves the approval
    /// standing.
    fn assign_approved(
        &self,
        by: &(impl AuditBy + ?Sized),
        host_id: &str,
        role: &str,
        services: &[String],
    ) {
        let assigned = host_id
            .parse::<HostId>()
            .ok()
            .zip(role.parse::<RoleName>().ok())
            .map(|(host, role)| self.assign_host(by, &host, Some(&role), services));
        if let Some(Err(refusal)) = assigned {
            tracing::error!(
                host_id,
                refusal = refusal.as_str_name(),
                "the services of an approval were not assigned: assign them with Services.Assign"
            );
        }
    }

    /// `Enrollment.Reject`: rejects a pending request ([`Enrollment::reject`]); the answer
    /// carries the `enroll_reject` entry of the first rejection, none for a repeat.
    ///
    /// # Errors
    /// `unauthorized`, `forbidden`, and the refusals of [`Enrollment::reject`]; without
    /// enrollment, `unknown_request`.
    pub fn enrollment_reject(
        &self,
        caller: &Caller,
        request: &proto::RejectRequest,
    ) -> Result<proto::RejectResponse, EnrollmentRefusal> {
        let by = caller.operator()?;
        let enrollment = self.enrollment().ok_or(EnrollmentRefusal::UnknownRequest)?;
        let entry = enrollment.reject(by, request)?;
        Ok(proto::RejectResponse {
            entry: entry.as_ref().map(entry_proto),
        })
    }
}

/// The refusal of an approval whose placement `why` was refused.
pub(crate) fn placement_refusal(why: &LayoutError) -> EnrollmentRefusal {
    match why {
        LayoutError::UnknownRack(_) => EnrollmentRefusal::UnknownRack,
        LayoutError::Overlap { .. } | LayoutError::SlotTaken { .. } => {
            EnrollmentRefusal::PlacementOverlap
        }
        LayoutError::OutOfRack { .. } => EnrollmentRefusal::PlacementOutOfRack,
        _ => EnrollmentRefusal::PlacementInvalid,
    }
}
