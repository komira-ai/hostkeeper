# =============================================================================
# fleet_alerts.mojo -- the words of the alerts the fleet and the placements answer as data: `silent_while_updating` and
# `host_refuses_jobs`.
# =============================================================================
#
# Ports `alert` of crates/hostkeeper-coordinator/src/silent.rs (with `silent_updates`' two sentences) and of placements.rs
# (with `refusing_hosts`): the Rust builds an `Alert` where the fleet's `silent_updates` and the groups' `refusing_hosts` answer the
# facts (`SilentUpdate`, `RefusingHost`), so the text of the two alerts is here.
# =============================================================================

from hostkeeper_decide.consts import SILENT_UPDATE_AFTER

from hostkeeper_coordinator_fleet.silent import SilentUpdate
from hostkeeper_coordinator_groups.placements import RefusingHost

from hostkeeper_coordinator_alerts.alerts import Alert, Said, Subject
from hostkeeper_coordinator_alerts.kind import Kind


def silent_while_updating(updates: List[SilentUpdate]) -> List[Alert]:
    """`silent_while_updating`: each host whose last word of a service is an update running (or its promotion pending) or whose
    order of one was never reported, and that has been silent for `SILENT_UPDATE_AFTER` or more: that word no longer holds its update
    slot or its service's rollout place."""
    var out = List[Alert]()
    for i in range(len(updates)):
        ref one = updates[i]
        var said: String
        if one.said == SilentUpdate.REPORTED:
            said = "its last word was an update of " + one.service + " to " + one.version
        else:
            said = "it was ordered an update of " + one.service + " to " + one.version + " and never reported it"
        out.append(
            Alert(
                Subject.of(Kind.SILENT_WHILE_UPDATING, service=one.service, host=one.node_id, version=one.version),
                (
                    one.node_id
                    + " has not heartbeated for "
                    + String(one.silent_secs)
                    + " s and "
                    + said
                    + ": after "
                    + String(SILENT_UPDATE_AFTER)
                    + " s of silence that word holds no update slot and no rollout place, so the other rollouts go on. The update may"
                    " still be running on the host: check the host before acting on it"
                ),
                Said(),
            )
        )
    return out^


def host_refuses_jobs(hosts: List[RefusingHost]) -> List[Alert]:
    """`host_refuses_jobs`: each heard host whose refusals of the jobs that wait for it grew, read after read of the job server's
    metrics, over `--alert-refuse-jobs-secs` with nothing booked on it, naming the refusal of the most counts; until its next
    placement."""
    var out = List[Alert]()
    for i in range(len(hosts)):
        ref one = hosts[i]
        var why: String
        var tag = String()
        if one.provider_down():
            tag = "provider-down, "
            if len(one.down) == 0:
                why = "because a mount provider its jobs name is down on the host"
            else:
                var names = ", ".join(one.down)
                if len(one.down) == 1:
                    why = "because the mount provider " + names + " is down on the host"
                else:
                    why = "because the mount providers " + names + " are down on the host"
        else:
            why = "for the reason " + one.reason
        var unit = String("minute") if one.minutes == 1 else String("minutes")
        var refusals = String("refusal") if one.count == 1 else String("refusals")
        var said = Said()
        said.reason = one.reason.copy()
        said.since_unix = one.since_unix
        out.append(
            Alert(
                Subject.of(Kind.HOST_REFUSES_JOBS, host=one.host),
                (
                    one.host
                    + " has taken no job for "
                    + String(one.minutes)
                    + " "
                    + unit
                    + " while jobs wait that it could run: the job server refuses it "
                    + why
                    + " ("
                    + tag
                    + String(one.count)
                    + " "
                    + refusals
                    + " in that time). It ends at the host's next placement"
                ),
                said^,
            )
        )
    return out^
